/// Errors raised by apns_kit.
///
/// A `Future` returned by `ApnsClient.sendNotification` completes with an error
/// only when the request did not complete. Failures known not to have been
/// processed are retried automatically; [StreamClosedBeforeReplyError] means
/// the request was submitted but no reply arrived — APNs may have processed it,
/// so resending may duplicate delivery. Notifications the gateway rejects
/// complete normally with `accepted: false`.
library;

/// Base class for errors raised by this library.
class ApnsError implements Exception {
  final String message;
  final Object? cause;

  ApnsError(this.message, {this.cause});

  @override
  String toString() => '$runtimeType: $message';
}

/// Raised when sending a notification through a client that has been closed.
class ClientClosedError extends ApnsError {
  ClientClosedError()
      : super('Client has been closed and can no longer send push notifications.');
}

/// Raised when the connection pool has been closed and no more connections may
/// be acquired.
class PoolClosedError extends ApnsError {
  PoolClosedError()
      : super('Connection pool has closed and no more connections may be acquired.');
}

/// Raised when a request is cancelled through a cancellation signal.
///
/// [deliveryUnknown] is true when the request may already have been submitted to
/// APNs before cancellation: it was not retracted and will not be retried, so
/// resending may duplicate delivery. It is false when cancellation happened
/// before submission (while queued or connecting), which is provably unprocessed.
class RequestCancelledError extends ApnsError {
  final bool deliveryUnknown;

  RequestCancelledError({this.deliveryUnknown = false})
      : super(deliveryUnknown
            ? 'The request was cancelled after it may have been submitted to APNs; '
                'delivery is unknown and it will not be retried.'
            : 'The request was cancelled before it was submitted to APNs.');
}

/// Raised when the acquisition queue is full (`maxQueuedRequests`). The request
/// was not submitted; back off and retry later (X1).
class OverloadError extends ApnsError {
  OverloadError()
      : super('Too many queued requests; the client is overloaded.');
}

/// Raised when an acquisition waits longer than `acquireTimeout` for a
/// connection (X1). The request was not submitted.
class AcquireTimeoutError extends ApnsError {
  AcquireTimeoutError(Duration timeout)
      : super('Timed out after ${timeout.inMilliseconds} ms waiting for a '
            'connection from the pool.');
}

/// Raised when a reply body exceeds `maxResponseBodySize` (X1).
class ResponseTooLargeError extends ApnsError {
  ResponseTooLargeError()
      : super('Response body exceeds the configured size limit.');
}

/// Raised when a connection could not be established within the configured
/// connection timeout.
class ConnectionTimeoutError extends ApnsError {
  ConnectionTimeoutError(Duration timeout)
      : super('Timed out after ${timeout.inMilliseconds} ms while connecting to '
            'the APNs server.');
}

/// Raised when an HTTP/2 stream (or its connection) closed after the request
/// was submitted but before the APNs server replied. The outcome is ambiguous:
/// APNs may have processed the request, so resending may duplicate delivery.
/// The client never retries these automatically.
class StreamClosedBeforeReplyError extends ApnsError {
  StreamClosedBeforeReplyError({super.cause})
      : super('Stream closed before a reply was received.');
}

/// Raised internally when the server refuses a stream (RST_STREAM
/// REFUSED_STREAM); the client retries these.
class RefusedStreamError extends ApnsError {
  RefusedStreamError()
      : super('The APNs server refused the stream before processing it.');
}

/// Raised when a connection can no longer accept new streams; nothing was sent,
/// so the client retries elsewhere.
class ConnectionNotUsableError extends ApnsError {
  ConnectionNotUsableError()
      : super('Connection is closing and can no longer send notifications.');
}

/// A healthy connection that is at its client-side concurrent-stream cap (B2).
/// Distinct from [ConnectionNotUsableError]: the pool should wait for capacity
/// or use another connection, not treat it as dead or replay the request.
class ConnectionSaturatedError extends ApnsError {
  ConnectionSaturatedError()
      : super('Connection is at its concurrent-stream capacity.');
}

/// Raised when APNs rejects a channel management request. Handling depends on
/// the status: 400/403/404/405/410/413 rejections are permanent for the
/// unchanged request (fix the request or credentials first); 429 means
/// throttling (back off, then retry); 500 and 503 are transient service
/// failures (retry later). Don't retry other rejections unchanged.
class ChannelManagementError extends ApnsError {
  final int statusCode;
  final String? reason;
  final String? apnsRequestId;

  ChannelManagementError(this.statusCode, this.reason, this.apnsRequestId)
      : super('APNs rejected the channel management request with status '
            '$statusCode${reason != null ? ' ($reason)' : ''}.');
}
