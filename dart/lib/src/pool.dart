/// A bounded pool of connections to the APNs gateway.
library;

import 'dart:async';
import 'dart:math';

import 'connection.dart';
import 'cancellation.dart';
import 'errors.dart';
import 'logger.dart';

const _minConnectDelay = Duration(seconds: 1);
const _maxConnectDelay = Duration(seconds: 60);

/// Bounded "equal jitter": the result is in [d/2, d], spreading synchronized
/// reconnect bursts (X2).
Duration jitterConnectDelay(Duration d) {
  if (d <= Duration.zero) return d;
  final half = d ~/ 2;
  final extraMs = Random().nextInt((d - half).inMilliseconds + 1);
  return half + Duration(milliseconds: extraMs);
}

/// A bounded pool of connections to the APNs gateway. While below capacity,
/// every acquisition opens a new connection; once full, acquisitions are spread
/// over the open connections (each of which multiplexes many notifications).
/// Failed connection attempts back off exponentially, from one second up to a
/// minute.
class ApnsConnectionPool {
  final Future<ApnsConnection> Function() _connectionFactory;
  final int _capacity;
  final ApnsClientMetricsListener _metricsListener;
  final ApnsLogger _logger;

  final List<ApnsConnection> _connections = [];
  final Set<Future<ApnsConnection>> _pendingCreations = {};
  final List<Completer<ApnsConnection>> _waiters = [];
  Duration _currentDelay = Duration.zero;
  final Set<void Function()> _pendingDelays = {};
  bool _closed = false;
  Future<void>? _closeFuture;
  final Duration _shutdownDeadline;
  final int _maxQueued;
  final Duration _acquireTimeout;

  ApnsConnectionPool(
      this._connectionFactory, this._capacity, this._metricsListener, this._logger,
      {Duration shutdownDeadline = const Duration(seconds: 30),
      int maxQueued = 0,
      Duration acquireTimeout = Duration.zero})
      : _shutdownDeadline = shutdownDeadline,
        _maxQueued = maxQueued,
        _acquireTimeout = acquireTimeout;

  Future<ApnsConnection> acquire({ApnsCancellation? cancellation}) {
    if (_closed) {
      return Future.error(PoolClosedError());
    }
    if (cancellation != null && cancellation.isCancelled) {
      return Future.error(RequestCancelledError());
    }

    if (_connections.length + _pendingCreations.length < _capacity) {
      final creation = _createConnection();
      if (cancellation == null) {
        return creation;
      }
      // Detach: the caller may stop waiting, but the dial stays pool-owned so
      // other acquisitions can still use the connection (D2 stage 2).
      final result = Completer<ApnsConnection>();
      creation.then(
        (connection) {
          if (!result.isCompleted) result.complete(connection);
        },
        onError: (Object error) {
          if (!result.isCompleted) result.completeError(error);
        },
      );
      cancellation.onCancel(() {
        if (!result.isCompleted) result.completeError(RequestCancelledError());
      });
      return result.future;
    }

    final connection = _pickUsableConnection();
    if (connection != null) {
      return Future.value(connection);
    }

    // Bound the acquisition queue so work cannot grow without limit (X1).
    if (_maxQueued > 0 && _waiters.length >= _maxQueued) {
      _metricsListener.handleAcquisitionOverload();
      return Future.error(OverloadError());
    }
    // Every slot is taken by a connection still being created (or one that is
    // closing); wait for a slot to free up.
    final waiter = Completer<ApnsConnection>();
    _waiters.add(waiter);
    if (cancellation != null) {
      cancellation.onCancel(() {
        if (!waiter.isCompleted) {
          _waiters.remove(waiter);
          waiter.completeError(RequestCancelledError());
        }
      });
    }
    var future = waiter.future;
    if (_acquireTimeout > Duration.zero) {
      future = future.timeout(_acquireTimeout, onTimeout: () {
        _waiters.remove(waiter);
        throw AcquireTimeoutError(_acquireTimeout);
      });
    }
    return future;
  }

  /// Closes every connection, waiting for in-flight notifications, and fails
  /// any pending acquisitions.
  Future<void> close() {
    if (_closeFuture == null) {
      _closed = true;
      for (final wake in _pendingDelays) {
        wake();
      }
      _closeFuture = () async {
        // Fail queued acquisitions promptly rather than after setup finishes (D4).
        for (final waiter in List.of(_waiters)) {
          if (!waiter.isCompleted) waiter.completeError(PoolClosedError());
        }
        _waiters.clear();
        // Close established connections, draining in-flight notifications.
        await Future.wait(_connections.map((connection) => connection.close()));
        // Give pending setups a bounded chance to finish. Late creations clean
        // themselves up via the _closed check in _createConnection; never block
        // shutdown indefinitely on a setup that has no connection timeout (D4).
        final pending = List.of(_pendingCreations);
        if (pending.isNotEmpty) {
          await Future.wait(pending.map(
                  (creation) => creation.then<void>((_) {}, onError: (Object _) {})))
              .timeout(_shutdownDeadline, onTimeout: () => <void>[]);
        }
      }();
    }
    return _closeFuture!;
  }

  Future<ApnsConnection> _createConnection() {
    final delay = _currentDelay;

    final creation = () async {
      if (delay > Duration.zero) {
        _logger.debug('Delaying connection attempt by ${delay.inSeconds} s.');
        await Future<void>(() async {
          final completer = Completer<void>();
          late final Timer timer;
          void wake() {
            timer.cancel();
            _pendingDelays.remove(wake);
            if (!completer.isCompleted) completer.complete();
          }

          timer = Timer(jitterConnectDelay(delay), wake);
          _pendingDelays.add(wake);
          return completer.future;
        });
      }
      if (_closed) throw PoolClosedError();
      return _connectionFactory();
    }();

    late final Future<ApnsConnection> tracked;
    tracked = creation.then(
      (connection) {
        _pendingCreations.remove(tracked);
        _currentDelay = Duration.zero;

        if (_closed) {
          unawaited(connection.close());
          throw PoolClosedError();
        }

        _connections.add(connection);
        connection.onClose(() => _removeConnection(connection));
        _metricsListener.handleConnectionAdded();
        _logger.debug('Created APNs connection.');
        _serveWaiters();
        return connection;
      },
      onError: (Object error) {
        _pendingCreations.remove(tracked);

        if (error is! PoolClosedError) {
          final doubled = delay * 2;
          _currentDelay = doubled < _minConnectDelay
              ? _minConnectDelay
              : (doubled > _maxConnectDelay ? _maxConnectDelay : doubled);
          _metricsListener.handleConnectionCreationFailed();
          _logger.warn('Failed to create APNs connection.', error);
        }

        // This acquisition is over, and its caller never got a connection to
        // use. Give the next waiter a turn.
        _serveNextWaiter();
        throw error;
      },
    );

    _pendingCreations.add(tracked);
    return tracked;
  }

  ApnsConnection? _pickUsableConnection() {
    ApnsConnection? best;
    for (final connection in _connections) {
      if (connection.isUsable &&
          (best == null || connection.inFlight < best.inFlight)) {
        best = connection;
      }
    }
    return best;
  }

  void _removeConnection(ApnsConnection connection) {
    if (!_connections.remove(connection)) return;
    _metricsListener.handleConnectionRemoved();
    _logger.debug('Removed APNs connection from pool.');
    _serveNextWaiter();
  }

  void _serveWaiters() {
    while (_waiters.isNotEmpty) {
      final connection = _pickUsableConnection();
      if (connection == null) return;
      _waiters.removeAt(0).complete(connection);
    }
  }

  void _serveNextWaiter() {
    if (_closed || _waiters.isEmpty) return;
    final waiter = _waiters.removeAt(0);
    acquire().then(waiter.complete, onError: waiter.completeError);
  }
}
