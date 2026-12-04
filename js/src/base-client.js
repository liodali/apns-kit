import { AuthenticationTokenProvider } from "./auth/token-provider.js";
import { ApnsConnection, ConnectionNotUsableError, } from "./connection.js";
import { DEFAULT_CLOSE_AFTER_IDLE_MS, DEFAULT_TOKEN_EXPIRATION_MS } from "./constants.js";
import { ClientClosedError, ConnectionSaturatedError, PoolClosedError, RefusedStreamError, RequestCancelledError } from "./errors.js";
import { noopLogger } from "./logger.js";
import { ApnsConnectionPool } from "./pool.js";
import { httpConnectProxy } from "./proxy.js";
/** How often to retry a request the server refused before processing (RST_STREAM with REFUSED_STREAM). */
const MAX_RETRIES_FOR_UNPROCESSED_REQUESTS = 3;
/**
 * The connection machinery behind {@link ApnsClient} and {@link ApnsChannelManagementClient}: option validation,
 * authentication, the connection pool, retries for unprocessed requests, and graceful shutdown.
 */
export class ApnsHttp2Client {
    metricsListener;
    logger;
    pool;
    closed = false;
    closePromise;
    constructor(options, defaultPort) {
        if (!options || typeof options.host !== "string" || options.host.length === 0) {
            throw new TypeError("No APNs server address specified.");
        }
        if (!options.signingKey && !options.clientCredentials) {
            throw new TypeError("No client credentials specified; either TLS credentials (a certificate/private key) or an APNs signing key " +
                "must be provided before building a client.");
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
        const tlsOptions = {};
        if (options.trustedServerCertificates !== undefined) {
            tlsOptions.ca = toTlsValue(options.trustedServerCertificates);
        }
        if (options.clientCredentials) {
            const credentials = options.clientCredentials;
            if ("pfx" in credentials) {
                tlsOptions.pfx = toTlsValue(credentials.pfx);
            }
            else {
                tlsOptions.cert = toTlsValue(credentials.cert);
                tlsOptions.key = toTlsValue(credentials.key);
            }
            if (credentials.passphrase !== undefined)
                tlsOptions.passphrase = credentials.passphrase;
        }
        const tokenProvider = options.signingKey
            ? new AuthenticationTokenProvider(options.signingKey, options.tokenExpirationMs ?? DEFAULT_TOKEN_EXPIRATION_MS)
            : undefined;
        const connectionOptions = {
            host: options.host,
            port: options.port ?? defaultPort,
            tls: tlsOptions,
            tlsOverrides: options.tlsOptions,
            hostnameVerification: options.hostnameVerification ?? true,
            connectionTimeoutMs: options.connectionTimeoutMs,
            closeAfterIdleMs: options.closeAfterIdleMs ?? DEFAULT_CLOSE_AFTER_IDLE_MS,
            gracefulShutdownTimeoutMs: options.gracefulShutdownTimeoutMs,
            maxResponseBodyBytes: options.maxResponseBodySize,
            maxConcurrentStreams: options.maxConcurrentStreams,
            tokenProvider,
            socketFactory: options.socketFactory ?? (options.proxy ? httpConnectProxy(options.proxy) : undefined),
            logger: this.logger,
        };
        this.pool = new ApnsConnectionPool((signal) => ApnsConnection.connect({ ...connectionOptions, signal }), concurrentConnections, this.metricsListener, this.logger, options.maxQueuedRequests ?? 0, options.acquireTimeoutMs ?? 0);
    }
    /**
     * Gracefully shuts down the client, closing all connections. Requests already sent to the server are allowed to
     * finish; requests still waiting for a connection fail. Clients cannot be reused once closed.
     */
    close() {
        if (!this.closePromise) {
            this.logger.info("Shutting down APNs client.");
            this.closed = true;
            this.closePromise = this.pool.close();
        }
        return this.closePromise;
    }
    /** `true` once `close()` has been called. */
    get isClosed() {
        return this.closed;
    }
    /**
     * Sends a request on a pooled connection, retrying (on another connection if need be) when the server did not
     * process it. Rejects with {@link ClientClosedError} once the client is closed.
     */
    async request(headers, body, onWritten, signal) {
        if (this.closed) {
            throw new ClientClosedError();
        }
        if (signal?.aborted) {
            throw new RequestCancelledError(false);
        }
        try {
            for (let attempt = 0;; attempt++) {
                const connection = await this.pool.acquire(signal);
                try {
                    return await connection.request(headers, body, onWritten, signal);
                }
                catch (error) {
                    if (error instanceof RequestCancelledError) {
                        throw error;
                    }
                    if (error instanceof ConnectionSaturatedError) {
                        // Healthy but full: re-acquire so the pool waits for capacity
                        // or uses another connection. No retry-budget consumption, no
                        // replay; bounded by the caller's signal.
                        if (signal?.aborted)
                            throw new RequestCancelledError(false);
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
        }
        catch (error) {
            const closedUnderneath = error instanceof ConnectionNotUsableError || error instanceof PoolClosedError;
            throw this.closed && closedUnderneath ? new ClientClosedError() : error;
        }
    }
}
function toTlsValue(value) {
    if (Array.isArray(value))
        return value.map((item) => (typeof item === "string" ? item : Buffer.from(item)));
    return typeof value === "string" ? value : Buffer.from(value);
}
// Validates numeric client options (parity with the other ports). Undefined
// options use their defaults; provided values must be finite and in range.
function validateNumericOptions(options) {
    // Node clamps setTimeout delays above 2^31-1 ms to 1 ms; reject such values
    // rather than silently firing almost immediately.
    const MAX_TIMER_MS = 2147483647;
    const timerDuration = (value, name) => {
        if (value === undefined)
            return;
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
    // A non-positive size falls back to the default, but it must still be a finite number.
    if (options.maxResponseBodySize !== undefined &&
        (typeof options.maxResponseBodySize !== "number" || !Number.isFinite(options.maxResponseBodySize))) {
        throw new RangeError("maxResponseBodySize must be a finite number.");
    }
    if (options.tokenExpirationMs !== undefined &&
        (typeof options.tokenExpirationMs !== "number" || !Number.isFinite(options.tokenExpirationMs) || options.tokenExpirationMs <= 0)) {
        throw new RangeError("tokenExpirationMs must be a positive finite number.");
    }
}
