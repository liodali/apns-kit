import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:apns_kit/apns_kit.dart';
import 'package:test/test.dart';

/// Asserts Dart's wire output against the shared cross-language contract
/// (spec/wire-contract.json), catching divergence from the other ports even when
/// Dart's own mock agrees with Dart (endpoint review recommendation 4).
void main() {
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
}
