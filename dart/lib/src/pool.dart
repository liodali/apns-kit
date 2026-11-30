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

/// A pending acquisition with a single settlement path. It carries its own
/// cancellation and absolute acquisition deadline, preserved through waiter
/// promotion so a cancelled or timed-out caller settles exactly once and never
/// leaves a replacement dial racing a second completion (F2, F4, F6).
class _Waiter {
  _Waiter(this.cancellation, this.acquireTimeout);

  final ApnsCancellation? cancellation;
  final Duration acquireTimeout;
  final Completer<ApnsConnection> completer = Completer<ApnsConnection>();
  Timer? deadlineTimer;
  void Function()? unregisterCancel;
  bool _settled = false;

  bool get isSettled => _settled;

  void settle(ApnsConnection connection) {
    if (_settled) return;
    _settled = true;
    _cleanup();
    if (!completer.isCompleted) completer.complete(connection);
  }

  void fail(Object error) {
    if (_settled) return;
    _settled = true;
    _cleanup();
    if (!completer.isCompleted) completer.completeError(error);
  }

  void _cleanup() {
    // Cancel the pool's own acquire-timeout timer and unregister the pool's
    // cancellation callback. Do NOT release the signal's deadline timer here:
    // the same signal covers the whole request, and the request layer releases
    // it on settlement (F6).
    deadlineTimer?.cancel();
    unregisterCancel?.call();
  }
}

/// A bounded pool of connections to the APNs gateway. While below capacity,
/// every acquisition opens a new connection; once full, acquisitions are spread
/// over the open connections (each of which multiplexes many notifications).
/// Failed connection attempts back off exponentially, from one second up to a
/// minute.
class ApnsConnectionPool {
  final Future<ApnsConnection> Function(ApnsCancellation abort) _connectionFactory;
  final int _capacity;
  final ApnsClientMetricsListener _metricsListener;
  final ApnsLogger _logger;

  final List<ApnsConnection> _connections = [];
  final Set<Future<ApnsConnection>> _pendingCreations = {};
  final Set<ApnsCancellation> _pendingAborts = {};
  final List<_Waiter> _waiters = [];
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
      // The dial is pool-owned; detach the caller under its cancellation and
      // acquisition deadline so a cold dial is bounded too (F4).
      final waiter = _newWaiter(cancellation);
      _detachTo(waiter, _createConnection());
      return waiter.completer.future;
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
    final waiter = _newWaiter(cancellation);
    _waiters.add(waiter);
    return waiter.completer.future;
  }

  /// Creates a waiter and registers its cancellation and absolute acquisition
  /// deadline. The deadline runs whether the waiter is queued or being dialed.
  _Waiter _newWaiter(ApnsCancellation? cancellation) {
    final waiter = _Waiter(cancellation, _acquireTimeout);
    if (cancellation != null) {
      waiter.unregisterCancel = cancellation.onCancel(() {
        _waiters.remove(waiter);
        waiter.fail(RequestCancelledError());
      });
    }
    if (_acquireTimeout > Duration.zero) {
      waiter.deadlineTimer = Timer(_acquireTimeout, () {
        _waiters.remove(waiter);
        waiter.fail(AcquireTimeoutError(_acquireTimeout));
      });
    }
    return waiter;
  }

  /// Pipes a pool-owned creation onto a waiter's single settlement path. The
  /// creation continues pool-owned even if the caller cancels or times out.
  void _detachTo(_Waiter waiter, Future<ApnsConnection> creation) {
    creation.then(
      (connection) {
        if (!waiter.isSettled) waiter.settle(connection);
      },
      onError: (Object error) {
        if (!waiter.isSettled) waiter.fail(error);
      },
    );
  }

  /// Closes every connection, waiting for in-flight notifications, and fails
  /// any pending acquisitions.
  Future<void> close() {
    if (_closeFuture != null) {
      return _closeFuture!;
    }
    _closed = true;
    final done = Completer<void>();
    // Publish the shared completion before invoking callbacks so a reentrant
    // close cannot start a second shutdown (F1).
    _closeFuture = done.future;

    // Snapshot: each wake() removes itself from _pendingDelays (F1).
    for (final wake in List.of(_pendingDelays)) {
      wake();
    }

    () async {
      // Fail queued acquisitions promptly rather than after setup finishes (D4).
      for (final waiter in List.of(_waiters)) {
        waiter.fail(PoolClosedError());
      }
      _waiters.clear();
      // Abort pool-owned setup so a stalled socket is destroyed, not merely
      // abandoned (F7).
      for (final abort in List.of(_pendingAborts)) {
        abort.cancel();
      }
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
    }().then(
      (_) {
        if (!done.isCompleted) done.complete();
      },
      onError: (Object error) {
        if (!done.isCompleted) done.completeError(error);
      },
    );
    return _closeFuture!;
  }

  Future<ApnsConnection> _createConnection() {
    final delay = _currentDelay;
    final abort = ApnsCancellation();
    _pendingAborts.add(abort);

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
      return _connectionFactory(abort);
    }();

    late final Future<ApnsConnection> tracked;
    tracked = creation.then(
      (connection) {
        _pendingCreations.remove(tracked);
        _pendingAborts.remove(abort);
        _currentDelay = Duration.zero;

        if (_closed) {
          unawaited(connection.close());
          throw PoolClosedError();
        }

        _connections.add(connection);
        connection.onClose(() => _removeConnection(connection));
        connection.onCapacityReleased = _serveWaiters;
        _metricsListener.handleConnectionAdded();
        _logger.debug('Created APNs connection.');
        _serveWaiters();
        return connection;
      },
      onError: (Object error) {
        _pendingCreations.remove(tracked);
        _pendingAborts.remove(abort);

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
          connection.hasStreamCapacity &&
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
      _waiters.removeAt(0).settle(connection);
    }
  }

  void _serveNextWaiter() {
    if (_closed || _waiters.isEmpty) return;
    final waiter = _waiters.removeAt(0);
    if (waiter.isSettled) return;
    // Promote the SAME waiter, preserving its cancellation and deadline (F2, F4).
    if (_connections.length + _pendingCreations.length < _capacity) {
      _detachTo(waiter, _createConnection());
      return;
    }
    final connection = _pickUsableConnection();
    if (connection != null) {
      waiter.settle(connection);
      return;
    }
    // No slot yet: keep the waiter queued with its state intact.
    _waiters.insert(0, waiter);
  }
}