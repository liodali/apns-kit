import 'dart:async';

import 'package:apns_kit/apns_kit.dart';
import 'package:apns_kit/src/connection.dart';
import 'package:apns_kit/src/pool.dart';
import 'package:test/test.dart';

void main() {
  // F1: closing while a reconnect is waiting out its backoff must not throw a
  // concurrent-modification error (close iterates a snapshot of pending delays).
  test('close during reconnect backoff does not throw', () async {
    final pool = ApnsConnectionPool(
      (abort) => Future<ApnsConnection>.error(ApnsError('dial failed')),
      1,
      const NoopMetricsListener(),
      const NoopLogger(),
      shutdownDeadline: const Duration(milliseconds: 100),
    );
    // First acquisition fails and arms the backoff.
    await expectLater(pool.acquire(), throwsA(isA<ApnsError>()));
    // Second acquisition enters the delayed reconnect.
    final second = pool.acquire();
    final secondResult = second.then<void>((_) {}, onError: (Object _) {});
    await Future<void>.delayed(const Duration(milliseconds: 50));
    // Close during the backoff: must complete without throwing.
    await pool.close();
    await secondResult;
  });

  // F2: cancelling a waiter that has been promoted into a replacement dial must
  // settle exactly once, with no duplicate completion or unhandled error.
  test('cancelling a promoted waiter settles exactly once', () async {
    var calls = 0;
    final gate = Completer<void>();
    final pool = ApnsConnectionPool(
      (abort) {
        final n = ++calls;
        if (n == 1) {
          return gate.future
              .then((_) => Future<ApnsConnection>.error(ApnsError('first')));
        }
        return Future<ApnsConnection>.error(ApnsError('replacement'));
      },
      1,
      const NoopMetricsListener(),
      const NoopLogger(),
      shutdownDeadline: const Duration(milliseconds: 100),
    );

    final first = pool.acquire();
    unawaited(first.then<void>((_) {}, onError: (Object _) {}));
    await Future<void>.delayed(const Duration(milliseconds: 20));

    final cancel = ApnsCancellation();
    final second = pool.acquire(cancellation: cancel); // queued
    await Future<void>.delayed(const Duration(milliseconds: 20));

    gate.complete(); // fail the creator -> promotes the waiter
    await Future<void>.delayed(const Duration(milliseconds: 20));

    cancel.cancel(); // cancel during replacement backoff
    await expectLater(second, throwsA(isA<RequestCancelledError>()));
    await pool.close();
    // A duplicate completion would surface as an unhandled async error here.
  });
}