import http2 from "node:http2";
import { isIP } from "node:net";
import tls from "node:tls";
import { ApnsError, ConnectionSaturatedError, ConnectionTimeoutError, PoolClosedError, RefusedStreamError, RequestCancelledError, ResponseTooLargeError, StreamClosedBeforeReplyError } from "./errors.js";
/** Raised when a connection can no longer accept new streams; nothing was sent, so the client retries elsewhere. */
export class ConnectionNotUsableError extends ApnsError {
    constructor() {
        super("Connection is closing and can no longer send notifications.");
    }
}
const EXPIRED_PROVIDER_TOKEN_REASON = "ExpiredProviderToken";
const { NGHTTP2_REFUSED_STREAM } = http2.constants;
/** Reads a response header as a single string. */
export function headerValue(headers, name) {
    const value = headers[name];
    if (Array.isArray(value))
        return value[0] ?? null;
    return value ?? null;
}
/** Extracts `reason` and `timestamp` from an APNs error body; both are `null` if absent or unparseable. */
export function parseErrorBody(body) {
    if (body.length === 0)
        return { reason: null, timestamp: null, parsed: false };
    try {
        const error = JSON.parse(body.toString("utf8"));
        return {
            reason: typeof error.reason === "string" ? error.reason : null,
            timestamp: typeof error.timestamp === "number" ? new Date(error.timestamp) : null,
            parsed: true,
        };
    }
    catch {
        return { reason: null, timestamp: null, parsed: false };
    }
}
/**
 * A single HTTP/2 connection to the APNs gateway. Notifications are multiplexed over the connection as concurrent
 * streams; the server's `SETTINGS_MAX_CONCURRENT_STREAMS` limit is enforced by the HTTP/2 implementation, which queues
 * streams beyond the limit.
 */
export class ApnsConnection {
    session;
    options;
    closing = false;
    closed = false;
    inFlightCount = 0;
    idleTimer;
    closePromise;
    closedPromise;
    closeListeners = [];
    constructor(session, options) {
        this.session = session;
        this.options = options;
        const { logger } = options;
        this.closedPromise = new Promise((resolve) => {
            const onClose = () => {
                this.closed = true;
                this.clearIdleTimer();
                logger.debug("APNs connection closed.");
                for (const listener of this.closeListeners.splice(0))
                    listener();
                resolve();
            };
            if (session.closed && session.destroyed)
                onClose();
            else
                session.once("close", onClose);
        });
        session.on("error", (error) => logger.debug("APNs connection error.", error));
        session.on("remoteSettings", (settings) => logger.debug("Received settings from APNs gateway.", settings));
        session.on("goaway", (errorCode, lastStreamId, opaqueData) => {
            logger.info(`Received GOAWAY from APNs server (error code ${errorCode}, last stream ${lastStreamId}): ${opaqueData?.toString("utf8") ?? ""}`);
            void this.close();
        });
        this.armIdleTimer();
    }
    /** Opens a connection and resolves once the server's first SETTINGS frame has arrived. */
    static async connect(options) {
        const { host, port, connectionTimeoutMs } = options;
        const authority = `https://${isIP(host) === 6 ? `[${host}]` : host}:${port}`;
        const enforcedTlsOptions = {
            ...(isIP(host) === 0 ? { servername: host } : {}),
            rejectUnauthorized: true,
            ...(options.hostnameVerification ? {} : { checkServerIdentity: () => undefined }),
        };
        let session;
        let rawSocket;
        let tlsSocket;
        let abandoned = false;
        const attempt = (async () => {
            const overrides = typeof options.tlsOverrides === "function" ? await options.tlsOverrides() : (options.tlsOverrides ?? {});
            // Cancellation may have fired during the async overrides step; do not
            // proceed to open a socket/session after abort.
            if (abandoned) {
                throw new PoolClosedError();
            }
            const tlsOptions = { ...options.tls, ...overrides, ...enforcedTlsOptions };
            if (options.socketFactory) {
                rawSocket = await options.socketFactory(host, port);
                if (abandoned) {
                    rawSocket.destroy();
                    throw new PoolClosedError();
                }
            }
            if (abandoned) {
                throw new PoolClosedError();
            }
            // The connection owns its TLS socket rather than letting http2.connect create one: destroying a session that is
            // still handshaking does not reliably close the underlying socket (in Node or Bun), but destroying the socket
            // does.
            // autoSelectFamily ("Happy Eyeballs") is the default from Node 20; enabling it keeps dual-stack hosts reachable
            // on Node 18 when the first address family returned by DNS does not work.
            const socket = tls.connect({
                ...tlsOptions,
                ...(rawSocket ? { socket: rawSocket } : { host, port, autoSelectFamily: true }),
                ALPNProtocols: ["h2"],
            });
            tlsSocket = socket;
            // Errors surface through the session; this keeps a late socket error (after the session has detached its own
            // listeners) from becoming an uncaught exception.
            socket.on("error", () => { });
            rawSocket?.on("error", () => { });
            const connectedSession = http2.connect(authority, {
                settings: { enablePush: false },
                createConnection: () => socket,
            });
            session = connectedSession;
            let lastError;
            connectedSession.on("error", (error) => {
                lastError = error;
            });
            await new Promise((resolve, reject) => {
                const settle = (error) => {
                    connectedSession.off("remoteSettings", onSettings);
                    connectedSession.off("error", onError);
                    connectedSession.off("close", onClose);
                    if (error === undefined)
                        resolve();
                    else
                        reject(error);
                };
                const onSettings = () => settle();
                const onError = (error) => settle(error);
                const onClose = () => settle(lastError ?? new StreamClosedBeforeReplyError());
                connectedSession.once("remoteSettings", onSettings);
                connectedSession.once("error", onError);
                connectedSession.once("close", onClose);
            });
            if (abandoned) {
                connectedSession.destroy();
                throw new ConnectionTimeoutError(connectionTimeoutMs ?? 0);
            }
            return new ApnsConnection(connectedSession, options);
        })();
        const signal = options.signal;
        const hasTimeout = connectionTimeoutMs !== undefined && connectionTimeoutMs > 0;
        if (!hasTimeout && !signal) {
            return attempt;
        }
        const abandon = () => {
            abandoned = true;
            session?.destroy();
            tlsSocket?.destroy();
            rawSocket?.destroy();
        };
        let timer;
        let onAbort;
        const cancel = new Promise((_, reject) => {
            if (hasTimeout) {
                timer = setTimeout(() => {
                    abandon();
                    reject(new ConnectionTimeoutError(connectionTimeoutMs));
                }, connectionTimeoutMs);
            }
            if (signal) {
                onAbort = () => {
                    abandon();
                    reject(new PoolClosedError());
                };
                if (signal.aborted)
                    onAbort();
                else
                    signal.addEventListener("abort", onAbort, { once: true });
            }
        });
        attempt.catch(() => { });
        try {
            return await Promise.race([attempt, cancel]);
        }
        finally {
            clearTimeout(timer);
            if (signal && onAbort)
                signal.removeEventListener("abort", onAbort);
        }
    }
    /** `true` while the connection can accept new notifications. */
    get isUsable() {
        return !this.closing && !this.closed && !this.session.closed && !this.session.destroyed;
    }
    /** The number of notifications sent on this connection that are still waiting for a reply. */
    get inFlight() {
        return this.inFlightCount;
    }
    /** Whether the connection can admit another stream under the client-side cap (0 = peer-only). */
    get hasStreamCapacity() {
        const cap = this.options.maxConcurrentStreams;
        return !cap || cap <= 0 || this.inFlightCount < cap;
    }
    /** Registers a listener that is called once when the connection has closed. */
    onClose(listener) {
        if (this.closed)
            listener();
        else
            this.closeListeners.push(listener);
    }
    /**
     * Sends a request and resolves with the server's reply. Adds the provider token for token-based authentication.
     * Rejects if the stream closed before a reply arrived.
     *
     * @param body the request body, or `undefined` for requests without one
     * @param onWritten called once the request has been fully written to the connection
     */
    request(headers, body, onWritten, signal) {
        if (signal?.aborted) {
            return Promise.reject(new RequestCancelledError(false));
        }
        if (!this.isUsable) {
            return Promise.reject(new ConnectionNotUsableError());
        }
        if (!this.hasStreamCapacity) {
            return Promise.reject(new ConnectionSaturatedError());
        }
        const { logger, tokenProvider } = this.options;
        const authenticationToken = tokenProvider?.getToken();
        const requestHeaders = authenticationToken
            ? { ...headers, authorization: authenticationToken.authorizationHeader }
            : { ...headers };
        this.clearIdleTimer();
        this.inFlightCount++;
        return new Promise((resolve, reject) => {
            let settled = false;
            let onAbort;
            const settle = (complete) => {
                if (settled)
                    return;
                settled = true;
                if (signal && onAbort)
                    signal.removeEventListener("abort", onAbort);
                this.inFlightCount--;
                this.armIdleTimer();
                this.onCapacityReleased?.();
                complete();
            };
            let stream;
            try {
                stream = this.session.request(requestHeaders, { endStream: false });
            }
            catch (error) {
                settle(() => reject(this.isUsable ? error : new ConnectionNotUsableError()));
                return;
            }
            // The stream exists: the request may reach APNs. A later cancellation
            // resets only this stream and reports delivery as unknown.
            if (signal) {
                onAbort = () => {
                    stream.close(http2.constants.NGHTTP2_CANCEL);
                    settle(() => reject(new RequestCancelledError(true)));
                };
                if (signal.aborted)
                    onAbort();
                else
                    signal.addEventListener("abort", onAbort, { once: true });
            }
            let responseHeaders;
            let streamError;
            const chunks = [];
            const configuredLimit = this.options.maxResponseBodyBytes;
            const maxResponseBodyBytes = configuredLimit > 0 ? configuredLimit : (1 << 20);
            let responseBytes = 0;
            let overflow = false;
            stream.on("response", (receivedHeaders) => {
                responseHeaders = receivedHeaders;
            });
            stream.on("data", (chunk) => {
                if (overflow)
                    return;
                const buf = typeof chunk === "string" ? Buffer.from(chunk) : chunk;
                responseBytes += buf.length;
                if (responseBytes > maxResponseBodyBytes) {
                    // Bound response memory: reset only this stream and stop
                    // consuming; the shared connection stays usable.
                    overflow = true;
                    stream.close(http2.constants.NGHTTP2_CANCEL);
                    settle(() => reject(new ResponseTooLargeError()));
                    return;
                }
                chunks.push(buf);
            });
            stream.on("end", () => {
                if (overflow || !responseHeaders)
                    return;
                const response = {
                    statusCode: Number(responseHeaders[":status"]),
                    headers: responseHeaders,
                    body: Buffer.concat(chunks),
                };
                settle(() => resolve(response));
                if (authenticationToken &&
                    response.statusCode === 403 &&
                    parseErrorBody(response.body).reason === EXPIRED_PROVIDER_TOKEN_REASON) {
                    // Once APNs considers a connection's token expired, it "wedges" the connection; the only way forward is a
                    // new token on a new connection.
                    logger.warn("APNs server reports the authentication token has expired; closing connection.");
                    tokenProvider?.invalidate(authenticationToken);
                    void this.close();
                }
            });
            stream.on("error", (error) => {
                streamError = error;
            });
            stream.on("close", () => {
                if (settled)
                    return;
                if (stream.rstCode === NGHTTP2_REFUSED_STREAM && !responseHeaders) {
                    // The server reduced MAX_CONCURRENT_STREAMS while this stream was in flight; it was never processed.
                    settle(() => reject(new RefusedStreamError()));
                }
                else {
                    settle(() => reject(new StreamClosedBeforeReplyError({ cause: streamError })));
                }
            });
            if (body === undefined) {
                stream.end(() => onWritten?.());
            }
            else {
                stream.end(body, "utf8", () => onWritten?.());
            }
        });
    }
    /**
     * Closes the connection gracefully: no new notifications are accepted, and notifications already in flight are
     * allowed to finish (up to the graceful shutdown timeout, if one was configured).
     */
    close() {
        if (!this.closePromise) {
            this.closing = true;
            this.clearIdleTimer();
            if (!this.session.closed && !this.session.destroyed) {
                this.session.close();
                const { gracefulShutdownTimeoutMs } = this.options;
                if (gracefulShutdownTimeoutMs !== undefined && gracefulShutdownTimeoutMs >= 0) {
                    const timer = setTimeout(() => this.session.destroy(), gracefulShutdownTimeoutMs);
                    timer.unref?.();
                    void this.closedPromise.then(() => clearTimeout(timer));
                }
            }
            else if (!this.session.destroyed) {
                this.session.destroy();
            }
            this.closePromise = this.closedPromise;
        }
        return this.closePromise;
    }
    armIdleTimer() {
        const { closeAfterIdleMs, logger } = this.options;
        if (closeAfterIdleMs <= 0 || this.inFlightCount > 0 || this.closing || this.closed)
            return;
        this.clearIdleTimer();
        this.idleTimer = setTimeout(() => {
            logger.debug("Closing idle APNs connection.");
            void this.close();
        }, closeAfterIdleMs);
        this.idleTimer.unref?.();
    }
    clearIdleTimer() {
        if (this.idleTimer !== undefined) {
            clearTimeout(this.idleTimer);
            this.idleTimer = undefined;
        }
    }
}
