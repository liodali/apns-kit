/// A settle-once cancellation signal for a single APNs request.
library;

import 'dart:async';

/// Cancels one APNs request, at any stage of its lifecycle.
///
/// Pass an [ApnsCancellation] to a send method (`sendNotification`,
/// `sendBroadcastNotification`, channel management, …) to cancel that request
/// while it is queued for a connection, while a connection is being established,
/// or while it is active on a connection. Cancelling an active request resets
/// only that HTTP/2 stream (RST_STREAM with CANCEL), never the shared connection.
///
/// Cancelling after the request may have been submitted does not retract it and
/// does not retry it: the future completes with a `RequestCancelledError` whose
/// `deliveryUnknown` is true, so a caller never accidentally resends a push that
/// APNs may already have processed.
///
/// A signal is single-use and settle-once: [cancel] is idempotent, and the
/// request future settles exactly once whether it completes normally or is
/// cancelled.
class ApnsCancellation {
  final Completer<void> _completer = Completer<void>();
  Timer? _timer;

  /// Creates a signal that is cancelled only by an explicit [cancel] call.
  ApnsCancellation();

  /// Creates a signal that cancels itself after [delay] (a per-request deadline).
  factory ApnsCancellation.after(Duration delay) {
    final cancellation = ApnsCancellation();
    cancellation._timer = Timer(delay, cancellation.cancel);
    return cancellation;
  }

  /// Whether [cancel] has been called (or the deadline elapsed).
  bool get isCancelled => _completer.isCompleted;

  /// A future that completes when the signal is cancelled.
  Future<void> get whenCancelled => _completer.future;

  /// Cancels the request. Idempotent; safe to call from any callback.
  void cancel() {
    _timer?.cancel();
    _timer = null;
    if (!_completer.isCompleted) {
      _completer.complete();
    }
  }

  /// Registers [callback] to run once when cancelled — immediately if already
  /// cancelled. Used internally to wire the signal into acquisition and streams.
  void onCancel(void Function() callback) {
    if (isCancelled) {
      callback();
    } else {
      _completer.future.then((_) => callback());
    }
  }
}