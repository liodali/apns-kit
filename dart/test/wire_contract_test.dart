import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:apns_kit/apns_kit.dart';
import 'package:http2/transport.dart';
import 'package:test/test.dart';

/// Asserts Dart's wire output against the shared cross-language contract
/// (spec/wire-contract.json), catching divergence from the other ports even when
/// Dart's own mock agrees with Dart (endpoint review recommendation 4).
void main() {
  // In the repository, spec/ exists and the fixture must be present and valid (a
  // missing/corrupt file fails). In a published package (no spec/ dir), these
  // repository-level conformance checks skip rather than fail.
  if (!Directory('../spec').existsSync()) {
    test('shared wire contract', () {},
        skip: 'repository spec/wire-contract.json fixture is not shipped in the published package');
    return;
  }
  final contract =
      jsonDecode(File('../spec/wire-contract.json').readAsStringSync())
          as Map<String, Object?>;
  final pushTypeValues = (contract['pushTypeValues'] as List).cast<String>().toSet();
  final priorityValues = (contract['priorityValues'] as List).cast<int>().toSet();
  final suffix = contract['liveActivityTopicSuffix'] as String;
  final deliverOnce = contract['expirationDeliverOnce'] as String;
  final facts = contract['payloadFacts'] as Map<String, Object?>;
  final errors = (contract['errorResponses'] as List).cast<Map<String, Object?>>();

  test('push-type header values match the shared contract', () {
    expect(PushType.values.map((e) => e.headerValue).toSet(), pushTypeValues);
  });

  test('priority header values match the shared contract', () {
    expect(DeliveryPriority.values.map((e) => e.headerValue).toSet(), priorityValues);
  });

  test('Live Activity topic suffix matches the shared contract', () {
    expect(liveActivityTopic('com.example.app'), 'com.example.app$suffix');
  });

  test('deliver-once expiration header matches the shared contract', () {
    expect(const ApnsExpiration.deliverOnce().headerValue, deliverOnce);
    final n = SimpleApnsPushNotification(
      token: 'a' * 64,
      topic: 'com.example.app',
      payload: '{}',
      expiration: const ApnsExpiration.deliverOnce(),
    );
    expect(buildNotificationHeaders(n)['apns-expiration'], deliverOnce);
  });

  test('payload facts match the shared contract', () {
    Map<String, Object?> aps(ApnsPayloadBuilder b) =>
        b.buildPayloadMap()['aps'] as Map<String, Object?>;
    expect(aps(ApnsPayloadBuilder().setBadgeNumber(facts['badge'] as int))['badge'],
        facts['badge']);
    expect(aps(ApnsPayloadBuilder().setSound(facts['sound'] as String))['sound'],
        facts['sound']);
    expect(aps(ApnsPayloadBuilder().setContentAvailable(true))['content-available'],
        facts['contentAvailable']);
    expect(aps(ApnsPayloadBuilder().setMutableContent(true))['mutable-content'],
        facts['mutableContent']);
    final custom = ApnsPayloadBuilder()
        .addCustomProperty(facts['customKey'] as String, facts['customValue']);
    expect(custom.buildPayloadMap()[facts['customKey']], facts['customValue']);
  });

  test('error-body reason parsing matches the shared contract', () {
    for (final e in errors) {
      final body = Uint8List.fromList(utf8.encode(jsonEncode({'reason': e['reason']})));
      expect(parseErrorBody(body).reason, e['reason']);
    }
  });

  group('shared endpoint contract', () {
    final e = contract['endpoints'] as Map<String, Object?>;
    const bundle = 'com.example.app';

    test('notification method and path', () {
      final n = SimpleApnsPushNotification(token: 'tok', topic: bundle, payload: '{}');
      final h = buildNotificationHeaders(n);
      final sn = e['sendNotification'] as Map<String, Object?>;
      expect(h[':method'], sn['method']);
      expect(h[':path'], '${sn['pathPrefix']}tok');
    });

    test('broadcast method, path, and routing headers', () {
      final h = buildBroadcastHeaders(
          ApnsBroadcastNotification(bundleId: bundle, channelId: 'chan', payload: '{}'));
      final b = e['broadcast'] as Map<String, Object?>;
      expect(h[':method'], b['method']);
      expect(h[':path'], '${b['pathPrefix']}$bundle');
      expect(h[b['channelHeader'] as String], 'chan');
      expect(h['apns-push-type'], b['pushType']);
    });

    test('channel operation methods, paths, and routing headers', () async {
      final caPem = File('test/certs/ca.pem').readAsStringSync();
      final serverCert = File('test/certs/server.pem').readAsStringSync();
      final serverKey = File('test/certs/server.key').readAsStringSync();
      final signingKey = ApnsSigningKey.loadFromPkcs8FileSync(
          'test/certs/AuthKey_TESTKEY123.p8', 'TEAMID1234', 'TESTKEY123');
      final der = base64Decode(serverCert
          .split('\n')
          .where((l) => !l.startsWith('-----') && l.isNotEmpty)
          .join());
      bool pin(X509Certificate c) {
        if (c.der.length != der.length) return false;
        for (var i = 0; i < der.length; i++) {
          if (c.der[i] != der[i]) return false;
        }
        return true;
      }

      final captured = <Map<String, String>>[];
      final server = MockApnsServer(
        serverCertificatePem: serverCert,
        serverPrivateKeyPem: serverKey,
        handlerFactory: ValidatingPushNotificationHandlerFactory(
          deviceTokensByTopic: const {},
          verificationKeys: [
            MockVerificationKey(
                ApnsVerificationKey.fromSigningKey(signingKey), [bundle]),
          ],
        ),
        rawResponder: (stream, headers, payload) {
          captured.add(headers);
          final method = headers[':method'];
          final path = headers[':path'] ?? '';
          if (method == 'POST') {
            stream.sendHeaders([
              Header.ascii(':status', '201'),
              Header.ascii('apns-channel-id', 'chan'),
            ], endStream: true);
          } else if (method == 'DELETE') {
            stream.sendHeaders([Header.ascii(':status', '204')], endStream: true);
          } else if (path.endsWith('/all-channels')) {
            stream.sendHeaders([Header.ascii(':status', '200')], endStream: false);
            stream.sendData(utf8.encode(jsonEncode({'channels': []})), endStream: true);
          } else {
            stream.sendHeaders([Header.ascii(':status', '200')], endStream: false);
            stream.sendData(
                utf8.encode(jsonEncode(
                    {'message-storage-policy': 0, 'push-type': 'liveactivity'})),
                endStream: true);
          }
        },
      );
      final port = await server.start();
      final client = ApnsChannelManagementClient(ApnsHttp2ClientOptions(
        host: 'localhost',
        port: port,
        signingKey: signingKey,
        trustedServerCertificates: [caPem],
        onBadCertificate: pin,
        closeAfterIdle: Duration.zero,
      ));
      await client.createChannel(bundle, MessageStoragePolicy.noMessageStored);
      await client.readChannel(bundle, 'chan');
      await client.deleteChannel(bundle, 'chan');
      await client.listChannels(bundle);
      await client.close();
      await server.stop();

      const ops = ['createChannel', 'readChannel', 'deleteChannel', 'listChannels'];
      expect(captured.length, ops.length);
      for (var i = 0; i < ops.length; i++) {
        final op = e[ops[i]] as Map<String, Object?>;
        final h = captured[i];
        expect(h[':method'], op['method'], reason: ops[i]);
        expect(h[':path'], '${e['appPathPrefix']}$bundle/${op['appResource']}',
            reason: ops[i]);
        if (op['channelHeader'] != null) {
          expect(h[op['channelHeader'] as String], 'chan', reason: ops[i]);
        }
      }
    });
  });

  group('shared response contract', () {
    final r = contract['responses'] as Map<String, Object?>;
    final n = SimpleApnsPushNotification(token: 't', topic: 'x', payload: '{}');

    test('accept classification and IDs', () {
      final a = r['accept'] as Map<String, Object?>;
      final resp = parseNotificationResponse(
          n,
          ApnsRawResponse(a['status'] as int, {
            'apns-id': a['apnsId'] as String,
            'apns-unique-id': a['apnsUniqueId'] as String,
          }, Uint8List(0)));
      expect(resp.accepted, isTrue);
      expect(resp.apnsId, a['apnsId']);
      expect(resp.apnsUniqueId, a['apnsUniqueId']);
    });

    test('unregistered reason and token-invalidation timestamp', () {
      final u = r['unregistered'] as Map<String, Object?>;
      final body = Uint8List.fromList(
          utf8.encode(jsonEncode({'reason': u['reason'], 'timestamp': u['timestampMs']})));
      final resp = parseNotificationResponse(n, ApnsRawResponse(u['status'] as int, {}, body));
      expect(resp.accepted, isFalse);
      expect(resp.rejectionReason, u['reason']);
      expect(resp.tokenInvalidationTimestamp!.millisecondsSinceEpoch, u['timestampMs']);
    });

    test('badDeviceToken reason without a timestamp', () {
      final b = r['badDeviceToken'] as Map<String, Object?>;
      final body = Uint8List.fromList(utf8.encode(jsonEncode({'reason': b['reason']})));
      final resp = parseNotificationResponse(n, ApnsRawResponse(b['status'] as int, {}, body));
      expect(resp.accepted, isFalse);
      expect(resp.rejectionReason, b['reason']);
      expect(resp.tokenInvalidationTimestamp, isNull);
    });
  });
}
