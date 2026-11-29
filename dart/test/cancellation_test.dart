import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:apns_kit/apns_kit.dart';
import 'package:apns_kit/src/connection.dart';
import 'package:apns_kit/src/pool.dart';
import 'package:test/test.dart';

class _Metrics extends ApnsClientMetricsListener {
  int added = 0, removed = 0, sent = 0;
  @override
  void handleConnectionAdded() => added++;
  @override
  void handleConnectionRemoved() => removed++;
  @override
  void handleNotificationSent(String topic) => sent++;
}

void main() {
  final caPem = File('test/certs/ca.pem').readAsStringSync();
  final serverCert = File('test/certs/server.pem').readAsStringSync();
  final serverKey = File('test/certs/server.key').readAsStringSync();
  final signingKey = ApnsSigningKey.loadFromPkcs8FileSync(
      'test/certs/AuthKey_TESTKEY123.p8', 'TEAMID1234', 'TESTKEY123');

  const topic = 'com.example.app';
  final deviceToken = 'a' * 64;

  final serverCertDer = base64Decode(serverCert
      .split('\n')
      .where((l) => !l.startsWith('-----') && l.isNotEmpty)
      .join());
  bool pinServerCert(X509Certificate certificate) {
    final der = certificate.der;
    if (der.length != serverCertDer.length) return false;
    for (var i = 0; i < der.length; i++) {
      if (der[i] != serverCertDer[i]) return false;
    }
    return true;
  }

  late MockApnsServer server;
  late int port;

  Future<void> startServer({Duration responseDelay = Duration.zero}) async {
    server = MockApnsServer(
      serverCertificatePem: serverCert,
      serverPrivateKeyPem: serverKey,
      responseDelay: responseDelay,
      handlerFactory: ValidatingPushNotificationHandlerFactory(
        deviceTokensByTopic: {
          topic: [deviceToken],
        },
        verificationKeys: [
          MockVerificationKey(
              ApnsVerificationKey.fromSigningKey(signingKey), [topic]),
        ],
      ),
    );
    port = await server.start();
  }

  ApnsClient buildClient({_Metrics? metrics, int concurrentConnections = 1}) =>
      ApnsClient(ApnsHttp2ClientOptions(
        host: 'localhost',
        port: port,
        signingKey: signingKey,
        trustedServerCertificates: [caPem],
        onBadCertificate: pinServerCert,
        closeAfterIdle: Duration.zero,
        concurrentConnections: concurrentConnections,
        metricsListener: metrics,
      ));

  SimpleApnsPushNotification notification() => SimpleApnsPushNotification(
        token: deviceToken,
        topic: topic,
        payload: ApnsPayloadBuilder().setAlertBody('hi').build(),
      );

  tearDown(() async => server.stop());

  test('an already-cancelled signal fails before submission', () async {
    await startServer();
    final client = buildClient();
    final cancel = ApnsCancellation()..cancel();
    await expectLater(
      client.sendNotification(notification(), cancellation: cancel),
      throwsA(isA<RequestCancelledError>()
          .having((e) => e.deliveryUnknown, 'deliveryUnknown', isFalse)),
    );
    await client.close();
  });

  test('cancelling an active request resets the stream, keeps the connection, '
      'and never replays', () async {
    await startServer(responseDelay: const Duration(seconds: 5));
    final metrics = _Metrics();
    final client = buildClient(metrics: metrics);

    final cancel = ApnsCancellation();
    final future = client.sendNotification(notification(), cancellation: cancel);
    await Future<void>.delayed(const Duration(milliseconds: 200));
    cancel.cancel();
    await expectLater(
      future,
      throwsA(isA<RequestCancelledError>()
          .having((e) => e.deliveryUnknown, 'deliveryUnknown', isTrue)),
    );

    // A second request is still submitted on the SAME connection (it survives a
    // single-stream reset), and the cancelled request was not replayed.
    final cancel2 = ApnsCancellation();
    final future2 =
        client.sendNotification(notification(), cancellation: cancel2);
    await Future<void>.delayed(const Duration(milliseconds: 200));
    cancel2.cancel();
    await expectLater(future2, throwsA(isA<RequestCancelledError>()));

    expect(metrics.added, 1, reason: 'connection survived the stream reset');
    expect(metrics.removed, 0);
    expect(metrics.sent, 2, reason: 'each request written once; no replay');
    await client.close();
  });

  test('a deadline signal cancels an active request', () async {
    await startServer(responseDelay: const Duration(seconds: 5));
    final client = buildClient();
    await expectLater(
      client.sendNotification(notification(),
          cancellation: ApnsCancellation.after(const Duration(milliseconds: 200))),
      throwsA(isA<RequestCancelledError>()
          .having((e) => e.deliveryUnknown, 'deliveryUnknown', isTrue)),
    );
    await client.close();
  });

  test('cancelling a queued acquisition removes the waiter', () async {
    // A factory that never completes holds the only slot; the second acquisition
    // queues. Cancelling it must release the waiter without a connection.
    final pool = ApnsConnectionPool(
      (abort) => Completer<ApnsConnection>().future,
      1,
      const NoopMetricsListener(),
      const NoopLogger(),
      shutdownDeadline: const Duration(milliseconds: 100),
    );
    final first = pool.acquire(); // occupies the slot (pending creation)
    unawaited(first);
    final cancel = ApnsCancellation();
    final second = pool.acquire(cancellation: cancel); // queued
    await Future<void>.delayed(const Duration(milliseconds: 50));
    cancel.cancel();
    await expectLater(second, throwsA(isA<RequestCancelledError>()));
    expect(cancel.isCancelled, isTrue);
    await pool.close();
  });

  // F6: a setup/acquisition failure releases the request-owned deadline timer at
  // the outer request layer, so it cannot fire after the request has finished.
  test('setup failure releases the request deadline', () async {
    await startServer(); // initialize the shared server for tearDown
    final client = ApnsClient(ApnsHttp2ClientOptions(
      host: '127.0.0.1',
      port: 1, // nothing listening -> setup fails
      signingKey: signingKey,
      connectionTimeout: const Duration(milliseconds: 100),
    ));
    final cancel = ApnsCancellation.after(const Duration(milliseconds: 150));
    await expectLater(
      client.sendNotification(notification(), cancellation: cancel),
      throwsA(isA<Exception>()),
    );
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(cancel.isCancelled, isFalse,
        reason: 'the deadline timer must be released on setup failure (F6)');
    await client.close();
  });
}