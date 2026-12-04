/**
 * Base class for errors raised by this library. A promise returned by `ApnsClient.sendNotification` rejects only when
 * the request did not complete. Failures known not to have been processed are retried automatically;
 * `StreamClosedBeforeReplyError` means the request was submitted but no reply arrived — APNs may have processed it,
 * so resending may duplicate delivery. Notifications the gateway rejects resolve normally with `accepted: false`.
 */
export class ApnsError extends Error {
    constructor(message, options) {
        super(message, options);
        this.name = new.target.name;
    }
}
/** Raised when sending a notification through a client that has been closed. */
export class ClientClosedError extends ApnsError {
    constructor() {
        super("Client has been closed and can no longer send push notifications.");
    }
}
/** Raised when the connection pool has been closed and no more connections may be acquired. */
export class PoolClosedError extends ApnsError {
    constructor() {
        super("Connection pool has closed and no more connections may be acquired.");
    }
}
/** Raised when a connection could not be established within the configured connection timeout. */
export class ConnectionTimeoutError extends ApnsError {
    constructor(timeoutMs) {
        super(`Timed out after ${timeoutMs} ms while connecting to the APNs server.`);
    }
}
/**
 * Raised when an HTTP/2 stream (or its connection) closed after the request was submitted but before the APNs server
 * replied. The outcome is ambiguous: APNs may have processed the request, so resending may duplicate delivery. The
 * client never retries these automatically.
 */
export class StreamClosedBeforeReplyError extends ApnsError {
    constructor(options) {
        super("Stream closed before a reply was received.", options);
    }
}
/** Raised internally when the server refuses a stream (RST_STREAM REFUSED_STREAM); the client retries these. */
export class RefusedStreamError extends ApnsError {
    constructor() {
        super("The APNs server refused the stream before processing it.");
    }
}
/** Raised when a reply body exceeds the configured size limit; only that stream is reset. */
export class ResponseTooLargeError extends ApnsError {
    constructor() {
        super("Response body exceeds the configured size limit.");
    }
}
/** Raised when the acquisition queue is full (maxQueuedRequests); the client is overloaded. */
export class OverloadError extends ApnsError {
    constructor() {
        super("Too many queued requests; the client is overloaded.");
    }
}
/** Raised when an acquisition waits longer than acquireTimeoutMs for a connection. */
export class AcquireTimeoutError extends ApnsError {
    constructor(timeoutMs) {
        super(`Timed out after ${timeoutMs} ms waiting for a connection.`);
    }
}
/** Raised when a caller aborts a request via its AbortSignal. `deliveryUnknown` is true if the request may have
 * reached APNs before cancellation (submitted), so resending may duplicate delivery. */
export class RequestCancelledError extends ApnsError {
    deliveryUnknown;
    constructor(deliveryUnknown = false) {
        super("The request was cancelled by the caller.");
        this.deliveryUnknown = deliveryUnknown;
    }
}
/** Raised when a healthy connection is at its client-side stream cap; the pool uses another connection. */
export class ConnectionSaturatedError extends ApnsError {
    constructor() {
        super("Connection is at its concurrent-stream capacity.");
    }
}
