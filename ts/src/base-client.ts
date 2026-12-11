import type { OutgoingHttpHeaders } from "node:http2";
import type { ApnsSigningKey } from "./auth/signing-key";
import { AuthenticationTokenProvider } from "./auth/token-provider";
import {
  ApnsConnection,
  ConnectionNotUsableError,
  type ApnsConnectionOptions,
  type ApnsRawResponse,
  type ApnsTlsOptions,
  type ApnsTlsOverridesProvider,
  type SocketFactory,
} from "./connection";
import { DEFAULT_CLOSE_AFTER_IDLE_MS, DEFAULT_TOKEN_EXPIRATION_MS } from "./constants";
import { ClientClosedError, ConnectionSaturatedError, PoolClosedError, RefusedStreamError, RequestCancelledError } from "./errors";
import { noopLogger, type Logger } from "./logger";
import type { ApnsClientMetricsListener } from "./metrics";
import { ApnsConnectionPool } from "./pool";
import { httpConnectProxy, type HttpProxyOptions } from "./proxy";

/** TLS client credentials for certificate-based authentication: a PKCS#12 bundle, or a PEM certificate and key. */
export type ApnsClientCredentials =
  | { pfx: string | Uint8Array; passphrase?: string | undefined }
  | { cert: string | Uint8Array; key: string | Uint8Array; passphrase?: string | undefined };

/** Connection and authentication options shared by every client in this library. */
export interface ApnsHttp2ClientOptions {
  /** The server to connect to, e.g. `PRODUCTION_APNS_HOST` or `DEVELOPMENT_APNS_HOST`. */
  host: string;
  /** The server port. Each client documents its default. */
  port?: number | undefined;

  /** Signing key for token-based authentication. Provide either this or `clientCredentials`, never both. */
  signingKey?: ApnsSigningKey | undefined;
  /** Lifetime of authentication tokens in milliseconds. Defaults to 50 minutes; change it only if Apple does. */
  tokenExpirationMs?: number | undefined;

  /** Client certificate and key for TLS-based authentication. Provide either this or `signingKey`, never both. */
  clientCredentials?: ApnsClientCredentials | undefined;

  /**
   * Certificates to trust for the server, in PEM format. Defaults to the runtime's root store. Useful for certificate
   * pinning or for connecting to a mock server.
   */
  trustedServerCertificates?: string | Uint8Array | Array<string | Uint8Array> | undefined;
  /** Whether to check that the server certificate matches the host name. Defaults to `true`; leave it on. */
  hostnameVerification?: boolean | undefined;
  /**
   * Extra `tls.connect` options such as `ciphers`, `minVersion`, `secureContext` or `lookup` (custom DNS resolution).
   * Pass a function to compute them for each new connection, e.g. to pick up rotated certificates. They take
   * precedence over `clientCredentials` and `trustedServerCertificates`; certificate verification cannot be turned off.
   */
  tlsOptions?: ApnsTlsOverridesProvider | undefined;

  /** The maximum number of connections the client keeps to the server. Defaults to 1. */
  concurrentConnections?: number | undefined;
  /** How long to wait for a connection to be established before giving up, in milliseconds. No limit by default. */
  connectionTimeoutMs?: number | undefined;
  /** Close connections that have been idle this long, in milliseconds (they reopen on demand). 0 disables. */
  closeAfterIdleMs?: number | undefined;
  /** How long `close()` waits for in-flight requests before forcibly closing connections, in milliseconds. */
  gracefulShutdownTimeoutMs?: number | undefined;

  /** Maximum reply body size in bytes. Non-positive uses the default (1 MiB). */
  maxResponseBodySize?: number | undefined;
  /** Maximum queued acquisitions waiting for a connection (0 = unbounded). */
  maxQueuedRequests?: number | undefined;
  /** How long an acquisition may wait for a connection, in milliseconds (0 = no limit). */
  acquireTimeoutMs?: number | undefined;
  /** Client-side concurrent-stream cap per connection (0 = rely on the peer's limit only). */
  maxConcurrentStreams?: number | undefined;

  /** Tunnel connections through an HTTP proxy using `CONNECT`. */
  proxy?: HttpProxyOptions | undefined;
  /** Opens the raw socket to the server (e.g. through a SOCKS proxy). Takes precedence over `proxy`. */
  socketFactory?: SocketFactory | undefined;

  /** Receives metrics about the client's behavior and performance. */
  metricsListener?: ApnsClientMetricsListener | undefined;
  /** Receives log messages; `console` works. Silent by default. */
  logger?: Logger | undefined;
}

/** How often to retry a request the server refused before processing (RST_STREAM with REFUSED_STREAM). */
const MAX_RETRIES_FOR_UNPROCESSED_REQUESTS = 3;

/**
 * The connection machinery behind {@link ApnsClient} and {@link ApnsChannelManagementClient}: option validation,
 * authentication, the connection pool, retries for unprocessed requests, and graceful shutdown.
 */
export abstract class ApnsHttp2Client {
  protected readonly metricsListener: ApnsClientMetricsListener;
  protected readonly logger: Logger;
  private readonly pool: ApnsConnectionPool;
  private closed = false;
  private closePromise: Promise<void> | undefined;

  protected constructor(options: ApnsHttp2ClientOptions, defaultPort: number) {
    if (!options || typeof options.host !== "string" || options.host.length === 0) {
      throw new TypeError("No APNs server address specified.");
    }
    if (!options.signingKey && !options.clientCredentials) {
      throw new TypeError(
        "No client credentials specified; either TLS credentials (a certificate/private key) or an APNs signing key " +
          "must be provided before building a client.",
      );
    }
    if (options.signingKey && options.clientCredentials) {
      throw new TypeError("Clients may not have both a signing key and TLS credentials.");
    }

    const concurrentConnections = options.concurrentConnections ?? 1;
    if (!Number.isInteger(concurrentConnections) || concurrentConnections < 1) {
      throw new RangeError("concurrentConnections must be a positive integer.");
    }
    validateNumericOptions(options);

    this.logger = options.logger ?? noopLogger;
    this.metricsListener = options.metricsListener ?? {};

    const tlsOptions: ApnsTlsOptions = {};
    if (options.trustedServerCertificates !== undefined) {
      tlsOptions.ca = toTlsValue(options.trustedServerCertificates);
    }
    if (options.clientCredentials) {
      const credentials = options.clientCredentials;
      if ("pfx" in credentials) {
        tlsOptions.pfx = toTlsValue(credentials.pfx);
      } else {
        tlsOptions.cert = toTlsValue(credentials.cert);
        tlsOptions.key = toTlsValue(credentials.key);
      }
      if (credentials.passphrase !== undefined) tlsOptions.passphrase = credentials.passphrase;
    }

    const tokenProvider = options.signingKey
      ? new AuthenticationTokenProvider(options.signingKey, options.tokenExpirationMs ?? DEFAULT_TOKEN_EXPIRATION_MS)
      : undefined;

    const connectionOptions: ApnsConnectionOptions = {
      host: options.host,
      port: options.port ?? defaultPort,
      tls: tlsOptions,
      tlsOverrides: options.tlsOptions,
      hostnameVerification: options.hostnameVerification ?? true,
      connectionTimeoutMs: options.connectionTimeoutMs,
      closeAfterIdleMs: options.closeAfterIdleMs ?? DEFAULT_CLOSE_AFTER_IDLE_MS,
      gracefulShutdownTimeoutMs: options.gracefulShutdownTimeoutMs,
      maxResponseBodyBytes: options.maxResponseBodySize ?? 0,
      maxConcurrentStreams: options.maxConcurrentStreams ?? 0,
      tokenProvider,
      socketFactory: options.socketFactory ?? (options.proxy ? httpConnectProxy(options.proxy) : undefined),
      logger: this.logger,
    };

    this.pool = new ApnsConnectionPool(
      (signal) => ApnsConnection.connect({ ...connectionOptions, signal }),
      concurrentConnections,
      this.metricsListener,
      this.logger,
      options.maxQueuedRequests ?? 0,
      options.acquireTimeoutMs ?? 0,
    );
  }

  /**
   * Gracefully shuts down the client, closing all connections. Requests already sent to the server are allowed to
   * finish; requests still waiting for a connection fail. Clients cannot be reused once closed.
   */
  close(): Promise<void> {
    if (!this.closePromise) {
      this.logger.info("Shutting down APNs client.");
      this.closed = true;
      this.closePromise = this.pool.close();
    }
    return this.closePromise;
  }

  /** `true` once `close()` has been called. */
  get isClosed(): boolean {
    return this.closed;
  }

  /**
   * Sends a request on a pooled connection, retrying (on another connection if need be) when the server did not
   * process it. Rejects with {@link ClientClosedError} once the client is closed.
   */
  protected async request(
    headers: OutgoingHttpHeaders,
    body: string | undefined,
    onWritten?: () => void,
    signal?: AbortSignal,
  ): Promise<ApnsRawResponse> {
    if (this.closed) {
      throw new ClientClosedError();
    }
    if (signal?.aborted) {
      throw new RequestCancelledError(false);
    }

    try {
      for (let attempt = 0; ; attempt++) {
        const connection = await this.pool.acquire(signal);

        try {
          return await connection.request(headers, body, onWritten, signal);
        } catch (error) {
          if (error instanceof RequestCancelledError) {
            throw error;
          }
          if (error instanceof ConnectionSaturatedError) {
            // Healthy but full: re-acquire so the pool waits for capacity or uses another connection. No retry-budget
            // consumption, no replay; bounded by the caller's signal.
            if (signal?.aborted) throw new RequestCancelledError(false);
            attempt--;
            continue;
          }
          const unprocessed = error instanceof RefusedStreamError || error instanceof ConnectionNotUsableError;
          if (unprocessed && !this.closed && !signal?.aborted && attempt < MAX_RETRIES_FOR_UNPROCESSED_REQUESTS) {
            this.logger.debug("Request was not processed by the server; retrying.", error);
            continue;
          }
          throw error;
        }
      }
    } catch (error) {
      const closedUnderneath = error instanceof ConnectionNotUsableError || error instanceof PoolClosedError;
      throw this.closed && closedUnderneath ? new ClientClosedError() : error;
    }
  }
}

function toTlsValue(value: string | Uint8Array | Array<string | Uint8Array>): string | Buffer | Array<string | Buffer> {
  if (Array.isArray(value)) return value.map((item) => (typeof item === "string" ? item : Buffer.from(item)));
  return typeof value === "string" ? value : Buffer.from(value);
}

// Validates numeric client options (parity with the other ports). Undefined options use their defaults; provided
// values must be finite and in range.
function validateNumericOptions(options: ApnsHttp2ClientOptions): void {
  // Node clamps setTimeout delays above 2^31-1 ms to 1 ms; reject such values rather than silently firing immediately.
  const MAX_TIMER_MS = 2147483647;
  const timerDuration = (value: number | undefined, name: string) => {
    if (value === undefined) return;
    if (typeof value !== "number" || !Number.isFinite(value) || value < 0) {
      throw new RangeError(`${name} must be a non-negative finite number.`);
    }
    if (value > MAX_TIMER_MS) {
      throw new RangeError(`${name} must not exceed ${MAX_TIMER_MS} ms (Node's maximum timer delay).`);
    }
  };
  if (options.port !== undefined) {
    if (!Number.isInteger(options.port) || options.port < 1 || options.port > 65535) {
      throw new RangeError("port must be an integer in 1..65535.");
    }
  }
  if (options.maxQueuedRequests !== undefined) {
    if (!Number.isInteger(options.maxQueuedRequests) || options.maxQueuedRequests < 0) {
      throw new RangeError("maxQueuedRequests must be a non-negative integer.");
    }
  }
  if (options.maxConcurrentStreams !== undefined) {
    if (!Number.isInteger(options.maxConcurrentStreams) || options.maxConcurrentStreams < 0) {
      throw new RangeError("maxConcurrentStreams must be a non-negative integer.");
    }
  }
  timerDuration(options.acquireTimeoutMs, "acquireTimeoutMs");
  timerDuration(options.connectionTimeoutMs, "connectionTimeoutMs");
  timerDuration(options.closeAfterIdleMs, "closeAfterIdleMs");
  timerDuration(options.gracefulShutdownTimeoutMs, "gracefulShutdownTimeoutMs");
  if (
    options.maxResponseBodySize !== undefined &&
    (typeof options.maxResponseBodySize !== "number" || !Number.isFinite(options.maxResponseBodySize))
  ) {
    throw new RangeError("maxResponseBodySize must be a finite number.");
  }
  if (
    options.tokenExpirationMs !== undefined &&
    (typeof options.tokenExpirationMs !== "number" || !Number.isFinite(options.tokenExpirationMs) || options.tokenExpirationMs <= 0)
  ) {
    throw new RangeError("tokenExpirationMs must be a positive finite number.");
  }
}
