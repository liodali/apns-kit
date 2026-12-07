import 'dart:convert';
import 'dart:io';

import 'package:apns_kit/apns_kit.dart';
import 'package:test/test.dart';
import 'cert_guard.dart';

void main() {
  if (!certsAvailable()) {
    test('fixture-dependent tests', () {},
        skip: 'test/certs/ fixtures are not shipped in the published package');
    return;
  }
  final caPem = File('test/certs/ca.pem').readAsStringSync();
  final serverCert = File('test/certs/server.pem').readAsStringSync();
  final serverKey = File('test/certs/server.key').readAsStringSync();
  final clientCert = File('test/certs/client.pem').readAsStringSync();
  final clientKey = File('test/certs/client.key').readAsStringSync();

  // Pin the exact server certificate. This is cryptographically sound (it is
  // the certificate the mock server presents) and works even on runtimes where
  // custom trust stores are not consulted during verification.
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

  const topic = 'com.example.app';
  final deviceToken = 'a' * 64;
  final unregisteredToken = 'b' * 64;

  late ApnsSigningKey signingKey;
  late MockApnsServer server;
  late int port;

  setUpAll(() {
    signingKey = ApnsSigningKey.loadFromPkcs8FileSync(
        'test/certs/AuthKey_TESTKEY123.p8', 'TEAMID1234', 'TESTKEY123');
  });

  Future<void> startServer({
    bool requestClientCertificate = false,
    List<MockBroadcastChannel> broadcastChannels = const [],
    Map<String, List<String>>? deviceTokensByTopic,
  }) async {
    server = MockApnsServer(
      serverCertificatePem: serverCert,
      serverPrivateKeyPem: serverKey,
      requestClientCertificate: requestClientCertificate,
      clientCaPem: requestClientCertificate ? [caPem] : const [],
      handlerFactory: ValidatingPushNotificationHandlerFactory(
        deviceTokensByTopic: deviceTokensByTopic ??
            {
              topic: [deviceToken],
            },
        expirationTimestampsByDeviceToken: {
          unregisteredToken: DateTime.fromMillisecondsSinceEpoch(1700000000000),
        },
        verificationKeys: [
          MockVerificationKey(
              ApnsVerificationKey.fromSigningKey(signingKey), [topic]),
        ],
        broadcastChannels: broadcastChannels,
      ),
    );
    port = await server.start();
  }

  ApnsClient buildClient({ApnsClientCredentials? credentials}) => ApnsClient(
        ApnsHttp2ClientOptions(
          host: 'localhost',
          port: port,
          signingKey: credentials == null ? signingKey : null,
          clientCredentials: credentials,
          trustedServerCertificates: [caPem],
          onBadCertificate: pinServerCert,
          closeAfterIdle: Duration.zero,
        ),
      );

  tearDown(() async {
    await server.stop();
  });

  group('token-based authentication', () {
    setUp(() => startServer());

    test('accepts a valid notification', () async {
      final client = buildClient();
      addTearDown(client.close);

      final response = await client.sendNotification(SimpleApnsPushNotification(
        token: deviceToken,
        topic: topic,
        pushType: PushType.alert,
        payload: ApnsPayloadBuilder().setAlertBody('Hello!').build(),
      ));

      expect(response.accepted, isTrue);
      expect(response.statusCode, 200);
      expect(response.apnsId, isNotNull);
      expect(response.rejectionReason, isNull);
    });

    test('echoes a caller-supplied apns-id', () async {
      final client = buildClient();
      addTearDown(client.close);

      const apnsId = '123e4567-e89b-12d3-a456-4266554400a0';
      final response = await client.sendNotification(SimpleApnsPushNotification(
        token: deviceToken,
        topic: topic,
        apnsId: apnsId,
        payload: '{}',
      ));
      expect(response.accepted, isTrue);
      expect(response.apnsId, apnsId);
    });

    test('rejects an unknown device token with DeviceTokenNotForTopic', () async {
      final client = buildClient();
      addTearDown(client.close);

      final response = await client.sendNotification(SimpleApnsPushNotification(
        token: 'c' * 64,
        topic: topic,
        payload: '{}',
      ));
      expect(response.accepted, isFalse);
      expect(response.statusCode, 400);
      expect(response.rejectionReason, 'DeviceTokenNotForTopic');
    });

    test('rejects a malformed device token with BadDeviceToken', () async {
      final client = buildClient();
      addTearDown(client.close);

      final response = await client.sendNotification(SimpleApnsPushNotification(
        token: 'not-a-token',
        topic: topic,
        payload: '{}',
      ));
      expect(response.accepted, isFalse);
      expect(response.rejectionReason, 'BadDeviceToken');
    });

    test('reports the token invalidation timestamp for Unregistered', () async {
      final client = buildClient();
      addTearDown(client.close);

      final response = await client.sendNotification(SimpleApnsPushNotification(
        token: unregisteredToken,
        topic: topic,
        payload: '{}',
      ));
      expect(response.accepted, isFalse);
      expect(response.statusCode, 410);
      expect(response.rejectionReason, 'Unregistered');
      expect(response.tokenInvalidationTimestamp,
          DateTime.fromMillisecondsSinceEpoch(1700000000000));
    });

    test('rejects oversized payloads with PayloadTooLarge', () async {
      final client = buildClient();
      addTearDown(client.close);

      final response = await client.sendNotification(SimpleApnsPushNotification(
        token: deviceToken,
        topic: topic,
        payload: ApnsPayloadBuilder()
            .addCustomProperty('blob', 'x' * 5000)
            .build(),
      ));
      expect(response.accepted, isFalse);
      expect(response.statusCode, 413);
      expect(response.rejectionReason, 'PayloadTooLarge');
    });

    test('accepts Live Activity notifications on the suffixed topic', () async {
      final client = buildClient();
      addTearDown(client.close);

      final response =
          await client.sendNotification(LiveActivityPushNotification(
        token: deviceToken,
        bundleId: topic,
        priority: DeliveryPriority.conservePower,
        payload: LiveActivityPayloadBuilder()
            .setEvent(LiveActivityEvent.update)
            .setContentState({'homeScore': 2})
            .build(),
      ));
      expect(response.accepted, isTrue);
    });

    test('sends many notifications over one multiplexed connection', () async {
      final client = buildClient();
      addTearDown(client.close);

      final responses = await Future.wait(List.generate(
          25,
          (_) => client.sendNotification(SimpleApnsPushNotification(
                token: deviceToken,
                topic: topic,
                payload: '{}',
              ))));
      expect(responses.every((r) => r.accepted), isTrue);
    });

    test('fails sends after close with ClientClosedError', () async {
      final client = buildClient();
      await client.close();
      expect(
          () => client.sendNotification(SimpleApnsPushNotification(
              token: deviceToken, topic: topic, payload: '{}')),
          throwsA(isA<ClientClosedError>()));
    });
  });

  group('certificate-based authentication', () {
    // Register the token for the other topic too, so the device-token check
    // passes and the certificate's topic restriction (BadTopic) is what
    // rejects the send.
    setUp(() => startServer(requestClientCertificate: true, deviceTokensByTopic: {
          topic: [deviceToken],
          'com.other.app': [deviceToken],
        }));

    test('accepts a notification with a client certificate', () async {
      final client = buildClient(
          credentials: ApnsClientCredentials(
              certificatePem: clientCert, privateKeyPem: clientKey));
      addTearDown(client.close);

      final response = await client.sendNotification(SimpleApnsPushNotification(
        token: deviceToken,
        topic: topic,
        payload: '{}',
      ));
      expect(response.accepted, isTrue);
    });

    test('rejects topics the certificate does not cover', () async {
      final client = buildClient(
          credentials: ApnsClientCredentials(
              certificatePem: clientCert, privateKeyPem: clientKey));
      addTearDown(client.close);

      final response = await client.sendNotification(SimpleApnsPushNotification(
        token: deviceToken,
        topic: 'com.other.app',
        payload: '{}',
      ));
      expect(response.accepted, isFalse);
      expect(response.rejectionReason, 'BadTopic');
    });
  });

  group('broadcast push', () {
    const channelId = 'YWJjZGVmZ2hpamtsbW5vcA==';

    setUp(() => startServer(broadcastChannels: [
          MockBroadcastChannel(
              topic, channelId, MessageStoragePolicy.noMessageStored),
        ]));

    test('accepts a broadcast to a registered channel', () async {
      final client = buildClient();
      addTearDown(client.close);

      final response =
          await client.sendBroadcastNotification(ApnsBroadcastNotification(
        bundleId: topic,
        channelId: channelId,
        payload: LiveActivityPayloadBuilder()
            .setEvent(LiveActivityEvent.update)
            .setContentState({'homeScore': 2})
            .build(),
      ));
      expect(response.accepted, isTrue);
      expect(response.apnsUniqueId, isNotNull);
    });

    test('rejects unknown channels with ChannelNotRegistered', () async {
      final client = buildClient();
      addTearDown(client.close);

      final response =
          await client.sendBroadcastNotification(ApnsBroadcastNotification(
        bundleId: topic,
        channelId: 'dW5rbm93bg==',
        payload: '{}',
      ));
      expect(response.accepted, isFalse);
      expect(response.rejectionReason, 'ChannelNotRegistered');
    });

    test('rejects nonzero expiration on no-storage channels', () async {
      final client = buildClient();
      addTearDown(client.close);

      final response =
          await client.sendBroadcastNotification(ApnsBroadcastNotification(
        bundleId: topic,
        channelId: channelId,
        payload: '{}',
        expiration: DateTime.now().add(const Duration(hours: 1)),
      ));
      expect(response.accepted, isFalse);
      expect(response.rejectionReason, 'BadExpirationDate');
    });
  });

  group('channel management', () {
    setUp(() => startServer());

    test('creates, reads, lists and deletes channels', () async {
      final channels = ApnsChannelManagementClient(ApnsHttp2ClientOptions(
        host: 'localhost',
        port: port,
        signingKey: signingKey,
        trustedServerCertificates: [caPem],
        onBadCertificate: pinServerCert,
        closeAfterIdle: Duration.zero,
      ));
      addTearDown(channels.close);

      final created = await channels.createChannel(
          topic, MessageStoragePolicy.noMessageStored);
      expect(created.channelId, isNotEmpty);

      final read = await channels.readChannel(topic, created.channelId);
      expect(read.messageStoragePolicy, MessageStoragePolicy.noMessageStored);
      expect(read.pushType, 'LiveActivity');

      final listed = await channels.listChannels(topic);
      expect(listed.channels, contains(created.channelId));

      await channels.deleteChannel(topic, created.channelId);
      final afterDelete = await channels.listChannels(topic);
      expect(afterDelete.channels, isNot(contains(created.channelId)));
    });

    test('reading an unknown channel throws ChannelManagementError', () async {
      final channels = ApnsChannelManagementClient(ApnsHttp2ClientOptions(
        host: 'localhost',
        port: port,
        signingKey: signingKey,
        trustedServerCertificates: [caPem],
        onBadCertificate: pinServerCert,
        closeAfterIdle: Duration.zero,
      ));
      addTearDown(channels.close);

      expect(
          () => channels.readChannel(topic, 'dW5rbm93bg=='),
          throwsA(isA<ChannelManagementError>()
              .having((e) => e.reason, 'reason', 'ChannelNotRegistered')));
    });
  });
}
