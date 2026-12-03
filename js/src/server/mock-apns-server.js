import { randomUUID } from "node:crypto";
import http2 from "node:http2";
import { RejectionReason } from "../rejection-reason.js";
import { AcceptAllPushNotificationHandlerFactory, RejectedNotificationError, UnregisteredDeviceTokenError, } from "./handlers.js";
const MAX_CONTENT_LENGTH = 5120;
const toBuffer = (value) => (typeof value === "string" ? value : Buffer.from(value));
/**
 * A mock APNs server for integration tests and benchmarks. It speaks the same HTTP/2 protocol as the real gateway
 * and, with a {@link ValidatingPushNotificationHandlerFactory}, validates notifications the way the gateway does.
 *
 * @example
 * ```ts
 * const server = new MockApnsServer({ serverCredentials: { cert, key } });
 * const port = await server.start(0);
 * // ...point an ApnsClient at localhost:port, trusting the server's CA...
 * await server.shutdown();
 * ```
 */
export class MockApnsServer {
    server;
    sessions = new Set();
    handlers = new WeakMap();
    handlerFactory;
    listener;
    generateApnsUniqueId;
    rawResponder;
    constructor(options) {
        this.handlerFactory = options.handlerFactory ?? new AcceptAllPushNotificationHandlerFactory();
        this.listener = options.listener ?? {};
        this.generateApnsUniqueId = options.generateApnsUniqueId ?? false;
        this.rawResponder = options.rawResponder;
        const credentials = options.serverCredentials;
        const trusted = options.trustedClientCertificates;
        this.server = http2.createSecureServer({
            ...("pfx" in credentials
                ? { pfx: toBuffer(credentials.pfx) }
                : { cert: toBuffer(credentials.cert), key: toBuffer(credentials.key) }),
            ...(credentials.passphrase !== undefined ? { passphrase: credentials.passphrase } : {}),
            ...(trusted !== undefined
                ? {
                    ca: Array.isArray(trusted) ? trusted.map(toBuffer) : toBuffer(trusted),
                    requestCert: true,
                    rejectUnauthorized: false,
                }
                : {}),
            settings: options.maxConcurrentStreams !== undefined ? { maxConcurrentStreams: options.maxConcurrentStreams } : {},
        });
        this.server.on("session", (session) => {
            this.sessions.add(session);
            session.once("close", () => this.sessions.delete(session));
            session.on("error", () => { });
        });
        this.server.on("stream", (stream, headers) => this.handleStream(stream, headers));
    }
    /**
     * Starts listening and resolves with the bound port. Pass `0` (the default) to pick a free port.
     */
    start(port = 0, host) {
        return new Promise((resolve, reject) => {
            this.server.once("error", reject);
            this.server.listen(port, host, () => {
                this.server.off("error", reject);
                resolve(this.server.address().port);
            });
        });
    }
    /** The port the server is listening on. */
    get port() {
        return this.server.address().port;
    }
    /** Stops accepting connections, closes open connections gracefully, and resolves once everything has closed. */
    shutdown() {
        return new Promise((resolve) => {
            if (!this.server.listening) {
                resolve();
                return;
            }
            this.server.close(() => resolve());
            for (const session of this.sessions) {
                session.close();
            }
        });
    }
    handlerFor(session) {
        let handler = this.handlers.get(session);
        if (!handler) {
            const socket = session.socket;
            const certificate = typeof socket.getPeerCertificate === "function" ? socket.getPeerCertificate() : null;
            const hasCertificate = certificate != null && Object.keys(certificate).length > 0;
            if (hasCertificate && !socket.authorized) {
                session.destroy(new Error(`Untrusted client certificate: ${String(socket.authorizationError)}`));
                throw new RejectedNotificationError(RejectionReason.BAD_CERTIFICATE);
            }
            handler = this.handlerFactory.buildHandler({ clientCertificate: hasCertificate ? certificate : null });
            this.handlers.set(session, handler);
        }
        return handler;
    }
    handleStream(stream, headers) {
        const chunks = [];
        let buffered = 0;
        stream.on("error", () => { });
        stream.on("data", (chunk) => {
            // Keep reading past the size limit (so the stream completes), but stop buffering once over it.
            if (buffered <= MAX_CONTENT_LENGTH) {
                chunks.push(chunk);
                buffered += chunk.length;
            }
        });
        stream.on("end", () => {
            const payload = Buffer.concat(chunks);
            if (this.rawResponder) {
                this.rawResponder(stream, headers, payload);
                return;
            }
            // Broadcasts are identified by apns-request-id (and always get an apns-unique-id); device pushes by apns-id.
            const isBroadcast = String(headers[":path"] ?? "").startsWith("/4/broadcasts/");
            const idHeader = isBroadcast ? "apns-request-id" : "apns-id";
            const requestId = headers[idHeader];
            const id = typeof requestId === "string" ? requestId : randomUUID();
            void (async () => {
                try {
                    await this.handlerFor(stream.session).handlePushNotification(headers, payload);
                    this.respond(stream, {
                        ":status": 200,
                        [idHeader]: id,
                        ...(isBroadcast ? { "apns-unique-id": randomUUID() } : {}),
                    });
                    this.listener.handlePushNotificationAccepted?.(headers, payload);
                }
                catch (error) {
                    const rejection = error instanceof RejectedNotificationError ? error.rejectionReason : RejectionReason.INTERNAL_SERVER_ERROR;
                    const expiration = error instanceof UnregisteredDeviceTokenError ? error.deviceTokenExpirationTimestamp : null;
                    this.respond(stream, { ":status": rejection.status, [idHeader]: id, "content-type": "application/json" }, JSON.stringify({
                        reason: rejection.reason,
                        ...(expiration ? { timestamp: expiration.getTime() } : {}),
                    }));
                    this.listener.handlePushNotificationRejected?.(headers, payload, rejection, expiration);
                }
            })();
        });
    }
    respond(stream, headers, body) {
        if (stream.destroyed || stream.closed)
            return;
        if (this.generateApnsUniqueId) {
            headers["apns-unique-id"] = randomUUID();
        }
        if (body === undefined) {
            stream.respond(headers, { endStream: true });
        }
        else {
            stream.respond(headers);
            stream.end(body);
        }
    }
}
