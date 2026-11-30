//! Errors returned by apns-kit.

use std::fmt;

/// Errors from the client. A send returns an error only when the request did
/// not complete; rejections resolve normally with `accepted == false`.
///
/// Retry safety differs by variant: [`Error::RefusedStream`],
/// [`Error::ConnectionNotUsable`] and [`Error::GoAwayUnprocessed`] mean the
/// request was known not to have been processed (the client retries them
/// automatically). [`Error::DeliveryUnknown`] means the request was submitted
/// but no reply arrived — APNs may have processed it, so resending may
/// duplicate delivery. [`Error::StreamClosed`] means response headers arrived
/// but the reply was truncated; the request was processed.
#[derive(Debug)]
pub enum Error {
    /// The client has been closed.
    ClientClosed,
    /// The connection pool has closed.
    PoolClosed,
    /// The connection is closing and can no longer send; nothing was submitted
    /// for this request, so it is safe to retry elsewhere.
    ConnectionNotUsable,
    /// The server refused the stream before processing it (retryable).
    RefusedStream,
    /// The server sent GOAWAY and this stream's ID is above the peer's
    /// last-stream-ID, so the request was not processed (retryable).
    GoAwayUnprocessed,
    /// The request was submitted but the connection failed before a reply.
    /// APNs may or may not have processed it; never retried automatically.
    /// Resending may duplicate a notification or create a second channel.
    DeliveryUnknown,
    /// The stream closed after response headers were received; the request was
    /// processed but the reply is incomplete.
    StreamClosed,
    /// A connection was not established within the timeout.
    ConnectionTimeout(u64),
    /// The acquisition queue is full (`max_queued_requests`); the request was
    /// not submitted. Back off and retry later (X1).
    Overload,
    /// An acquisition waited longer than `acquire_timeout` for a connection;
    /// the request was not submitted (X1).
    AcquireTimeout(u64),
    /// A reply body exceeded `max_response_body_size` (X1).
    ResponseTooLarge,
    /// A healthy connection is at its client-side concurrent-stream cap (B2).
    /// Distinct from [`Error::ConnectionNotUsable`]: the pool should wait for
    /// capacity or use another connection, not treat it as dead or replay.
    StreamSaturated,
    /// APNs rejected a channel management request. Handling depends on the
    /// status: 400/403/404/405/410/413 rejections are permanent for the
    /// unchanged request (fix the request or credentials first); 429 means
    /// throttling (back off, then retry); 500 and 503 are transient service
    /// failures (retry later). Do not retry other rejections unchanged.
    ChannelManagement {
        status_code: u16,
        reason: Option<String>,
        apns_request_id: Option<String>,
    },
    /// Invalid configuration or argument.
    InvalidArgument(String),
    /// A TLS error.
    Tls(String),
    /// An I/O error.
    Io(std::io::Error),
    /// An HTTP/2 error.
    Http2(String),
    /// A JSON error.
    Json(String),
}

impl fmt::Display for Error {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Error::ClientClosed => write!(f, "client has been closed"),
            Error::PoolClosed => write!(f, "connection pool has closed"),
            Error::ConnectionNotUsable => write!(f, "connection is closing and can no longer send"),
            Error::RefusedStream => write!(f, "server refused the stream before processing it"),
            Error::GoAwayUnprocessed => write!(f, "server sent GOAWAY; the stream was above its last-stream-ID and was not processed"),
            Error::DeliveryUnknown => write!(f, "request submitted but its outcome is unknown; it may have been processed"),
            Error::StreamClosed => write!(f, "stream closed after response headers; the reply is incomplete"),
            Error::ConnectionTimeout(ms) => write!(f, "timed out after {ms} ms connecting to APNs"),
            Error::Overload => write!(f, "too many queued requests; the client is overloaded"),
            Error::AcquireTimeout(ms) => write!(f, "timed out after {ms} ms waiting for a connection"),
            Error::ResponseTooLarge => write!(f, "response body exceeds the configured size limit"),
            Error::StreamSaturated => write!(f, "connection is at its concurrent-stream capacity"),
            Error::ChannelManagement { status_code, reason, .. } => {
                write!(f, "channel management rejected with status {status_code}")?;
                if let Some(r) = reason {
                    write!(f, " ({r})")?;
                }
                Ok(())
            }
            Error::InvalidArgument(s) => write!(f, "{s}"),
            Error::Tls(s) => write!(f, "TLS error: {s}"),
            Error::Io(e) => write!(f, "I/O error: {e}"),
            Error::Http2(s) => write!(f, "HTTP/2 error: {s}"),
            Error::Json(s) => write!(f, "JSON error: {s}"),
        }
    }
}

impl std::error::Error for Error {}

impl From<std::io::Error> for Error {
    fn from(e: std::io::Error) -> Self {
        Error::Io(e)
    }
}

impl From<serde_json::Error> for Error {
    fn from(e: serde_json::Error) -> Self {
        Error::Json(e.to_string())
    }
}

/// Result alias used throughout the crate.
pub type Result<T> = std::result::Result<T, Error>;

/// Returns the HTTP status Apple associates with a rejection reason, if known.
pub fn rejection_status(reason: &str) -> Option<u16> {
    Some(match reason {
        "BadChannelId" | "BadCollapseId" | "BadDeviceToken" | "BadExpirationDate"
        | "BadMessageId" | "BadPriority" | "BadRequestParams" | "BadRequestPayload"
        | "BadTopic" | "CannotCreateChannelConfig" | "ChannelNotRegistered"
        | "DeviceTokenNotForTopic" | "DuplicateHeaders" | "FeatureNotEnabled"
        | "IdleTimeout" | "InvalidPushType" | "MissingChannelId" | "MissingDeviceToken"
        | "MissingPushType" | "MissingTopic" | "PayloadEmpty" | "TopicDisallowed" => 400,
        "BadCertificate" | "BadCertificateEnvironment" | "ExpiredProviderToken"
        | "Forbidden" | "InvalidProviderToken" | "MissingProviderToken" | "TopicMismatch" => 403,
        "BadPath" => 404,
        "MethodNotAllowed" => 405,
        "ExpiredToken" | "Unregistered" => 410,
        "PayloadTooLarge" => 413,
        "TooManyProviderTokenUpdates" | "TooManyRequests" => 429,
        "InternalServerError" => 500,
        "ServiceUnavailable" | "Shutdown" => 503,
        _ => return None,
    })
}
