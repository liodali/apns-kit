import 'dart:async';

import 'package:apns_kit/apns_kit.dart';
import 'package:apns_kit/src/connection.dart';
import 'package:apns_kit/src/pool.dart';
import 'package:test/test.dart';
import 'cert_guard.dart';

void main() {
  // The configuration-validation group needs the signing-key fixture; the jitter
  // and admission-bounds groups below are fixture-independent and always run.
  if (certsAvailable()) {
    final signingKey = ApnsSigningKey.loadFromPkcs8FileSync(
        'test/certs/AuthKey_TESTKEY123.p8', 'TEAMID1234', 'TESTKEY123');
    group('configuration validation (X6)', () {
      test('rejects invalid ports', () {
        for (final port in [0, -1, 70000]) {
          expect(
            () => ApnsClient(ApnsHttp2ClientOptions(
                host: 'localhost', port: port, signingKey: signingKey)),
            throwsA(isA<ArgumentError>()),
          );
        }
      });
    });
  } else {
    test('configuration validation (X6)', () {},
        skip: 'test/certs/ fixtures are not shipped in the published package');
  }

  group('reconnect jitter (X2)', () {
    test('stays within [d/2, d]', () {
      const d = Duration(seconds: 1);
      for (var i = 0; i < 1000; i++) {
        final j = jitterConnectDelay(d);
        expect(j >= d ~/ 2 && j <= d, isTrue, reason: 'jitter $j out of bounds');
      }
      expect(jitterConnectDelay(Duration.zero), Duration.zero);
    });
  });

  group('admission bounds (X1)', () {
    ApnsConnectionPool boundedPool({int maxQueued = 0, Duration acquireTimeout = Duration.zero}) =>
        ApnsConnectionPool(
          (abort) => Completer<ApnsConnection>().future,
          1,
          const NoopMetricsListener(),
          const NoopLogger(),
          shutdownDeadline: const Duration(milliseconds: 100),
          maxQueued: maxQueued,
          acquireTimeout: acquireTimeout,
        );

    test('a full queue throws OverloadError', () async {
      final pool = boundedPool(maxQueued: 1);
      unawaited(pool.acquire()); // creator holds the slot
      final second = pool.acquire(); // waiter fills the queue
      await Future<void>.delayed(const Duration(milliseconds: 50));
      await expectLater(pool.acquire(), throwsA(isA<OverloadError>()));
      final closed = pool.close();
      // The queued waiter is failed by close; observe it.
      await expectLater(second, throwsA(isA<PoolClosedError>()));
      await closed;
    });

    test('a cold dial past its deadline throws AcquireTimeoutError', () async {
      final pool = boundedPool(acquireTimeout: const Duration(milliseconds: 100));
      // F4: the deadline covers the cold dial, not just queue time.
      await expectLater(pool.acquire(), throwsA(isA<AcquireTimeoutError>()));
      await pool.close();
    });
  });
}