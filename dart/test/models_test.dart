import 'dart:convert';
import 'dart:io';

import 'package:apns_kit/apns_kit.dart';
import 'package:test/test.dart';
import 'cert_guard.dart';

void main() {
  // M5: payload builders snapshot caller-owned collections so later mutation
  // cannot change the payload.
  test('payload snapshots caller data', () {
    final custom = <String, Object?>{
      'nested': <String, Object?>{'x': 1},
    };
    final builder = ApnsPayloadBuilder().addCustomProperty('data', custom);
    (custom['nested'] as Map<String, Object?>)['x'] = 2; // mutate the original
    final map = builder.buildPayloadMap();
    expect(((map['data'] as Map)['nested'] as Map)['x'], 1);
  });

  test('content state is snapshotted', () {
    final state = <String, Object?>{'count': 1};
    final builder = ApnsPayloadBuilder()
        .setEvent(LiveActivityEvent.update)
        .setContentState(state);
    state['count'] = 2; // mutate the original
    final aps = builder.buildPayloadMap()['aps'] as Map;
    expect((aps['content-state'] as Map)['count'], 1);
  });

  // X1: a reply body exceeding maxResponseBodySize is rejected. This group needs
  // the TLS fixtures; pure model tests above/below still run in artifact checks.
  if (certsAvailable()) {
  group('response body limit', () {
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

    test('rejects an oversized reply body', () async {
      final server = MockApnsServer(
        serverCertificatePem: serverCert,
        serverPrivateKeyPem: serverKey,
        handlerFactory: ValidatingPushNotificationHandlerFactory(
          deviceTokensByTopic: {'com.example.app': ['a' * 64]},
          expirationTimestampsByDeviceToken: {
            'b' * 64: DateTime.fromMillisecondsSinceEpoch(1700000000000),
          },
          verificationKeys: [
            MockVerificationKey(
                ApnsVerificationKey.fromSigningKey(signingKey), ['com.example.app']),
          ],
        ),
      );
      final port = await server.start();
      final client = ApnsClient(ApnsHttp2ClientOptions(
        host: 'localhost',
        port: port,
        signingKey: signingKey,
        trustedServerCertificates: [caPem],
        onBadCertificate: pin,
        closeAfterIdle: Duration.zero,
        maxResponseBodySize: 5,
      ));
      await expectLater(
        client.sendNotification(SimpleApnsPushNotification(
          token: 'b' * 64, // unregistered -> rejection body larger than 5 bytes
          topic: 'com.example.app',
          payload: ApnsPayloadBuilder().setAlertBody('hi').build(),
        )),
        throwsA(isA<ResponseTooLargeError>()),
      );
      await client.close();
      await server.stop();
    });
  });
  } else {
    test('response body limit', () {},
        skip: 'test/certs/ fixtures are not shipped in the published package');
  }

  group('Live Activity builder ownership (B4)', () {
    test('snapshots content-state, attributes, custom, and localized args', () {
      final cs = {'score': 1};
      final attrs = {'team': 'A'};
      final custom = {'x': {'y': 1}};
      final args = ['arg1'];
      final b = LiveActivityPayloadBuilder()
        ..setEvent(LiveActivityEvent.start)
        ..setAttributesType('T')
        ..setAttributes(attrs)
        ..setContentState(cs)
        ..setAlertTitle(const LiveActivityAlertText.literal('title'))
        ..setAlertBody(LiveActivityAlertText.localized('key', args))
        ..addCustomProperty('custom', custom);
      cs['score'] = 999;
      attrs['team'] = 'B';
      (custom['x'] as Map)['y'] = 999;
      args[0] = 'changed';
      final m = b.buildPayloadMap();
      final aps = m['aps'] as Map;
      expect((aps['content-state'] as Map)['score'], 1);
      expect((aps['attributes'] as Map)['team'], 'A');
      expect(((m['custom'] as Map)['x'] as Map)['y'], 1);
      final body = (aps['alert'] as Map)['body'] as Map;
      expect((body['loc-args'] as List)[0], 'arg1');
    });

    test('build maps are independent snapshots', () {
      final b = LiveActivityPayloadBuilder()
        ..setEvent(LiveActivityEvent.update)
        ..setContentState({'score': 1});
      final m1 = b.buildPayloadMap();
      ((m1['aps'] as Map)['content-state'] as Map)['score'] = 999;
      final m2 = b.buildPayloadMap();
      expect(((m2['aps'] as Map)['content-state'] as Map)['score'], 1);
    });
  });
}