import { AuthenticationTokenProvider } from "./auth/token-provider.js";
import { ApnsConnection, ConnectionNotUsableError, } from "./connection.js";
import { DEFAULT_CLOSE_AFTER_IDLE_MS, DEFAULT_TOKEN_EXPIRATION_MS } from "./constants.js";
import { ClientClosedError, PoolClosedError, RefusedStreamError } from "./errors.js";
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
    async request(headers, body, onWritten) {
        if (this.closed) {
            throw new ClientClosedError();
        }
        try {
            for (let attempt = 0;; attempt++) {
                const connection = await this.pool.acquire();
                try {
                    return await connection.request(headers, body, onWritten);
                }
                catch (error) {
                    const unprocessed = error instanceof RefusedStreamError || error instanceof ConnectionNotUsableError;
                    if (unprocessed && !this.closed && attempt < MAX_RETRIES_FOR_UNPROCESSED_REQUESTS) {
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
