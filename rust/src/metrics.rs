//! Client observability (X4): a small shared metrics vocabulary.
//!
//! Implementations must be cheap and non-blocking; methods are called inline on
//! the request path. Do not log provider JWTs, private keys, full device tokens,
//! or arbitrary payloads from these callbacks.

use std::time::Duration;

/// Receives metrics about a client's behavior. All methods have no-op defaults,
/// so an implementation only overrides what it cares about.
pub trait Metrics: Send + Sync {
    /// A notification was written to a connection.
    fn notification_sent(&self, _topic: &str) {}
    /// The gateway replied; `status` is the HTTP status and `latency` the round
    /// trip time.
    fn notification_acknowledged(&self, _status: u16, _latency: Duration) {}
    /// The gateway rejected a notification (status and APNs reason, if any).
    fn notification_rejected(&self, _status: u16, _reason: Option<&str>) {}
    /// A notification could not be sent at all.
    fn write_failure(&self, _topic: &str) {}
    /// A request was cancelled; `delivery_unknown` is true when it may already
    /// have been submitted to APNs.
    fn request_cancelled(&self, _delivery_unknown: bool) {}
    /// A connection was added to the pool.
    fn connection_added(&self) {}
    /// A connection was removed from the pool.
    fn connection_removed(&self) {}
    /// A connection attempt failed.
    fn connection_creation_failed(&self) {}
    /// An acquisition was rejected because the waiting queue was full (X1).
    fn acquisition_overload(&self) {}
}

/// A metrics receiver that discards everything.
pub struct NoopMetrics;

impl Metrics for NoopMetrics {}