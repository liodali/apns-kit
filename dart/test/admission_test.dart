import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:apns_kit/apns_kit.dart';
import 'package:http2/transport.dart';
import 'package:test/test.dart';

/// B1/B2/B3: stream admission, capacity-aware pooling, and oversized-stream
/// cleanup. Uses the mock server's rawResponder hook to control exactly when
/// replies are sent and how many streams are active at once.
void main() {
  final caPem = File('test/certs/ca.pem').readAsStringSync();
  final serverCert = File('test/certs/server.pem').readAsStringSync();
  final serverKey = File('test/certs/server.key').readAsStringSync();
  final signingKey = ApnsSigningKey.loadFromPkcs8FileSync(
      'test/certs/AuthKey_TESTKEY123.p8', 'TEAMID1234', 'TESTKEY123');

  final serverCertDer = base64Decode(serverCert
      .split('\n')
      .where((l) => !l.startsWith('-----') && l.isNotEmpty)
      .join());
  bool pin(X509Certificate c) {
    final der = c.der;
    if (der.length != serverCertDer.length) return false;
    for (var i = 0; i < der.length; i++) {
      if (der[i] != serverCertDer[i]) return false;
    }
    return true;
  }

  final validHandler = ValidatingPushNotificationHandlerFactory(
    deviceTokensByTopic: {'com.example.app': ['a' * 64]},
    verificationKeys: [
      MockVerificationKey(
          ApnsVerificationKey.fromSigningKey(signingKey), ['com.example.app']),
    ],
  );

  SimpleApnsPushNotification notif() => SimpleApnsPushNotification(
        token: 'a' * 64,
        topic: 'com.example.app',
        payload: '{}',
      );

  ApnsHttp2ClientOptions opts(int port,
          {int connections = 1,
          int streams = 0,
          int maxQueued = 0,
          int bodyLimit = 1 << 20}) =>
      ApnsHttp2ClientOptions(
        host: 'localhost',
        port: port,
        signingKey: signingKey,
        trustedServerCertificates: [caPem],
        onBadCertificate: pin,
        closeAfterIdle: Duration.zero,
        concurrentConnections: connections,
        maxConcurrentStreams: streams,
        maxQueuedRequests: maxQueued,
        maxResponseBodySize: bodyLimit,
      );

  group('stream admission and capacity (B1/B2)', () {
    test('admission never exceeds the per-connection cap (B1)', () async {
      final release = Completer<void>();
      var active = 0, peak = 0, received = 0;
      final server = MockApnsServer(
        serverCertificatePem: serverCert,
        serverPrivateKeyPem: serverKey,
        handlerFactory: validHandler,
        rawResponder: (stream, headers, payload) async {
          received++;
          active++;
          if (active > peak) peak = active;
          await release.future;
          active--;
          stream.sendHeaders([
            Header.ascii(':status', '200'),
            Header.ascii('apns-id', headers['apns-id'] ?? 'id'),
          ], endStream: true);
        },
      );
      final port = await server.start();
      final client = ApnsClient(opts(port, connections: 1, streams: 2));
      final futures = [for (var i = 0; i < 6; i++) client.sendNotification(notif())];
      // Observe errors early so a failure cannot become an unhandled async error.
      for (final f in futures) {
        f.then((_) {}, onError: (Object _) {});
      }
      while (received < 2) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      expect(peak, lessThanOrEqualTo(2));
      release.complete();
      await Future.wait(futures);
      expect(peak, lessThanOrEqualTo(2));
      await client.close();
      await server.stop();
    });

    test('a saturated connection makes the next request wait, then succeed (B2)',
        () async {
      final release = Completer<void>();
      final server = MockApnsServer(
        serverCertificatePem: serverCert,
        serverPrivateKeyPem: serverKey,
        handlerFactory: validHandler,
        rawResponder: (stream, headers, payload) async {
          await release.future;
          stream.sendHeaders([
            Header.ascii(':status', '200'),
            Header.ascii('apns-id', headers['apns-id'] ?? 'id'),
          ], endStream: true);
        },
      );
      final port = await server.start();
      final client = ApnsClient(opts(port, connections: 1, streams: 1));
      final first = client.sendNotification(notif());
      first.then((_) {}, onError: (Object _) {});
      // Let the first request occupy the only stream slot.
      await Future<void>.delayed(const Duration(milliseconds: 50));
      var secondSettled = false;
      final second = client.sendNotification(notif());
      second.then((_) => secondSettled = true, onError: (Object _) {});
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(secondSettled, isFalse,
          reason: 'second request must wait for capacity, not fail');
      release.complete();
      expect((await first).accepted, isTrue);
      expect((await second).accepted, isTrue);
      await client.close();
      await server.stop();
    });

    test('spare capacity on a second connection is used (B2)', () async {
      final release = Completer<void>();
      var received = 0;
      final server = MockApnsServer(
        serverCertificatePem: serverCert,
        serverPrivateKeyPem: serverKey,
        handlerFactory: validHandler,
        rawResponder: (stream, headers, payload) async {
          received++;
          await release.future;
          stream.sendHeaders([
            Header.ascii(':status', '200'),
            Header.ascii('apns-id', headers['apns-id'] ?? 'id'),
          ], endStream: true);
        },
      );
      final port = await server.start();
      final client = ApnsClient(opts(port, connections: 2, streams: 1));
      final futures = [for (var i = 0; i < 3; i++) client.sendNotification(notif())];
      for (final f in futures) {
        f.then((_) {}, onError: (Object _) {});
      }
      while (received < 2) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      // Third request waits: both connections full, at connection capacity.
      await Future<void>.delayed(const Duration(milliseconds: 80));
      release.complete();
      final responses = await Future.wait(futures);
      expect(responses.every((r) => r.accepted), isTrue);
      await client.close();
      await server.stop();
    });

    test('an all-full bounded pool returns an explicit overload (B2)', () async {
      final release = Completer<void>();
      final server = MockApnsServer(
        serverCertificatePem: serverCert,
        serverPrivateKeyPem: serverKey,
        handlerFactory: validHandler,
        rawResponder: (stream, headers, payload) async {
          await release.future;
          stream.sendHeaders([
            Header.ascii(':status', '200'),
            Header.ascii('apns-id', headers['apns-id'] ?? 'id'),
          ], endStream: true);
        },
      );
      final port = await server.start();
      final client =
          ApnsClient(opts(port, connections: 1, streams: 1, maxQueued: 1));
      final first = client.sendNotification(notif());
      first.then((_) {}, onError: (Object _) {});
      await Future<void>.delayed(const Duration(milliseconds: 50));
      // Two more race for the single queue slot: one waits, one is overloaded.
      final a = client
          .sendNotification(notif())
          .then<Object?>((r) => r, onError: (Object e) => e);
      final b = client
          .sendNotification(notif())
          .then<Object?>((r) => r, onError: (Object e) => e);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      release.complete();
      final settled = await Future.wait([a, b]);
      expect(settled.where((e) => e is OverloadError).length, 1,
          reason: 'exactly one acquisition must be overloaded');
      expect(settled.where((e) => e is PushNotificationResponse).length, 1,
          reason: 'the queued acquisition must succeed after release');
      await first;
      await client.close();
      await server.stop();
    });

    test('cancelling a waiting acquisition settles it promptly (B2)', () async {
      final release = Completer<void>();
      final server = MockApnsServer(
        serverCertificatePem: serverCert,
        serverPrivateKeyPem: serverKey,
        handlerFactory: validHandler,
        rawResponder: (stream, headers, payload) async {
          await release.future;
          stream.sendHeaders([
            Header.ascii(':status', '200'),
            Header.ascii('apns-id', headers['apns-id'] ?? 'id'),
          ], endStream: true);
        },
      );
      final port = await server.start();
      final client = ApnsClient(opts(port, connections: 1, streams: 1));
      final first = client.sendNotification(notif());
      first.then((_) {}, onError: (Object _) {});
      await Future<void>.delayed(const Duration(milliseconds: 50));
      final cancellation = ApnsCancellation();
      final second = client.sendNotification(notif(), cancellation: cancellation);
      second.then((_) {}, onError: (Object _) {});
      await Future<void>.delayed(const Duration(milliseconds: 50));
      cancellation.cancel();
      await expectLater(second, throwsA(isA<RequestCancelledError>()));
      release.complete();
      await first;
      await client.close();
      await server.stop();
    });
  });

  group('oversized response stream cleanup (B3)', () {
    test('resets only the oversized stream and reuses the connection', () async {
      final reset = Completer<int?>();
      var streamCount = 0;
      Timer? keepSending;
      final server = MockApnsServer(
        serverCertificatePem: serverCert,
        serverPrivateKeyPem: serverKey,
        handlerFactory: validHandler,
        rawResponder: (stream, headers, payload) {
          streamCount++;
          if (streamCount == 1) {
            stream.onTerminated = (code) {
              if (!reset.isCompleted) reset.complete(code);
            };
            // Exceed the limit and keep streaming WITHOUT END_STREAM.
            stream.sendHeaders([Header.ascii(':status', '200')],
                endStream: false);
            stream.sendData(Uint8List(64), endStream: false);
            keepSending = Timer.periodic(const Duration(milliseconds: 20), (t) {
              try {
                stream.sendData(Uint8List(64), endStream: false);
              } catch (_) {
                t.cancel();
              }
            });
          } else {
            stream.sendHeaders([
              Header.ascii(':status', '200'),
              Header.ascii('apns-id', headers['apns-id'] ?? 'id'),
            ], endStream: true);
          }
        },
      );
      final port = await server.start();
      final client = ApnsClient(opts(port, connections: 1, streams: 1, bodyLimit: 5));

      await expectLater(client.sendNotification(notif()),
          throwsA(isA<ResponseTooLargeError>()));
      // The oversized stream must be reset promptly (RST_STREAM), not left open.
      final code = await reset.future.timeout(const Duration(seconds: 2));
      expect(code, isNotNull);
      keepSending?.cancel();
      // The shared connection survives and serves another request.
      final response = await client.sendNotification(notif());
      expect(response.accepted, isTrue);
      await client.close();
      await server.stop();
    });
  });
}
