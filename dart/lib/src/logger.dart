/// Logging and metrics hooks.
library;

/// Receives log messages from a client. Implement to bridge to `logging`,
/// `logger`, `print`, or anything else. Silent by default.
abstract interface class ApnsLogger {
  void debug(String message, [Object? error]);
  void info(String message, [Object? error]);
  void warn(String message, [Object? error]);
  void error(String message, [Object? error]);
}

/// A logger that discards everything.
class NoopLogger implements ApnsLogger {
  const NoopLogger();

  @override
  void debug(String message, [Object? error]) {}
  @override
  void info(String message, [Object? error]) {}
  @override
  void warn(String message, [Object? error]) {}
  @override
  void error(String message, [Object? error]) {}
}

/// A logger that prints to stdout/stderr.
class PrintLogger implements ApnsLogger {
  const PrintLogger();

  @override
  void debug(String message, [Object? error]) => _log('DEBUG', message, error);
  @override
  void info(String message, [Object? error]) => _log('INFO', message, error);
  @override
  void warn(String message, [Object? error]) => _log('WARN', message, error);
  @override
  void error(String message, [Object? error]) => _log('ERROR', message, error);

  void _log(String level, String message, Object? error) {
    // ignore: avoid_print
    print('[$level] $message${error != null ? ' ($error)' : ''}');
  }
}

/// Receives metrics about a client's behavior and performance. All methods have
/// no-op defaults; override only what you need.
abstract class ApnsClientMetricsListener {
  const ApnsClientMetricsListener();

  /// A notification was written to a connection.
  void handleNotificationSent(String topic) {}

  /// The gateway accepted or rejected a notification; [latency] is the time
  /// from send to reply.
  void handleNotificationAcknowledged(Object response, Duration latency) {}

  /// The gateway accepted or rejected a broadcast notification.
  void handleBroadcastNotificationAcknowledged(Object response, Duration latency) {}

  /// A notification could not be sent at all.
  void handleWriteFailure(String topic) {}

  /// A connection was added to the pool.
  void handleConnectionAdded() {}

  /// A connection was removed from the pool.
  void handleConnectionRemoved() {}

  /// A connection attempt failed.
  void handleConnectionCreationFailed() {}

  /// The gateway rejected a notification (status and APNs reason, if any).
  void handleNotificationRejected(int status, String? reason) {}

  /// A request was cancelled; [deliveryUnknown] is true when it may already have
  /// been submitted to APNs.
  void handleRequestCancelled(bool deliveryUnknown) {}

  /// An acquisition was rejected because the waiting queue was full (X1).
  void handleAcquisitionOverload() {}
}

/// A metrics listener that discards everything.
class NoopMetricsListener extends ApnsClientMetricsListener {
  const NoopMetricsListener();
}
