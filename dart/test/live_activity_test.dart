import 'dart:convert';

import 'package:apns_kit/apns_kit.dart';
import 'package:test/test.dart';

Map<String, Object?> apsOf(String payload) =>
    (jsonDecode(payload) as Map<String, Object?>)['aps'] as Map<String, Object?>;

LiveActivityPayloadBuilder startBuilder() => LiveActivityPayloadBuilder()
    .setEvent(LiveActivityEvent.start)
    .setAttributesType('MatchAttributes')
    .setAttributes({'homeTeam': 'Home', 'awayTeam': 'Away'})
    .setContentState({'homeScore': 0, 'awayScore': 0})
    .setAlert(title: const LiveActivityAlertText.literal('Kick-off'));

void main() {
  group('LiveActivityPayloadBuilder', () {
    test('requires an event', () {
      expect(() => LiveActivityPayloadBuilder().build(), throwsStateError);
    });

    test('start requires attributes, content-state and an alert', () {
      expect(
          () => LiveActivityPayloadBuilder()
              .setEvent(LiveActivityEvent.start)
              .build(),
          throwsStateError);
      expect(
          () => LiveActivityPayloadBuilder()
              .setEvent(LiveActivityEvent.start)
              .setAttributesType('MatchAttributes')
              .setAttributes({})
              .setContentState({})
              .build(),
          throwsStateError);
    });

    test('builds a valid start payload with a timestamp', () {
      final aps = apsOf(startBuilder().build());
      expect(aps['event'], 'start');
      expect(aps['attributes-type'], 'MatchAttributes');
      expect(aps['attributes'], {'homeTeam': 'Home', 'awayTeam': 'Away'});
      expect(aps['content-state'], {'homeScore': 0, 'awayScore': 0});
      expect(aps['timestamp'], isA<int>());
      expect((aps['alert'] as Map)['title'], 'Kick-off');
    });

    test('update requires content-state and forbids start-only keys', () {
      expect(
          () => LiveActivityPayloadBuilder()
              .setEvent(LiveActivityEvent.update)
              .build(),
          throwsStateError);
      expect(
          () => LiveActivityPayloadBuilder()
              .setEvent(LiveActivityEvent.update)
              .setContentState({})
              .setAttributesType('MatchAttributes')
              .build(),
          throwsStateError);
      expect(
          () => LiveActivityPayloadBuilder()
              .setEvent(LiveActivityEvent.update)
              .setContentState({})
              .setInputPushToken(true)
              .build(),
          throwsStateError);
    });

    test('dismissal-date is only allowed on end', () {
      expect(
          () => LiveActivityPayloadBuilder()
              .setEvent(LiveActivityEvent.update)
              .setContentState({})
              .setDismissalDate(DateTime.now())
              .build(),
          throwsStateError);
      final aps = apsOf(LiveActivityPayloadBuilder()
          .setEvent(LiveActivityEvent.end)
          .setContentState({'homeScore': 3})
          .setDismissalDate(DateTime.fromMillisecondsSinceEpoch(1700003600000))
          .build());
      expect(aps['event'], 'end');
      expect(aps['dismissal-date'], 1700003600);
    });

    test('input-push-token and input-push-channel are mutually exclusive', () {
      expect(
          () => startBuilder()
              .setInputPushToken(true)
              .setInputPushChannel('abc')
              .build(),
          throwsStateError);
      expect(apsOf(startBuilder().setInputPushToken(true).build())['input-push-token'], 1);
      expect(apsOf(startBuilder().setInputPushChannel('abc').build())['input-push-channel'],
          'abc');
    });

    test('localizes alert title and body as loc-key objects', () {
      final aps = apsOf(LiveActivityPayloadBuilder()
          .setEvent(LiveActivityEvent.update)
          .setContentState({'homeScore': 2})
          .setAlert(
            title: const LiveActivityAlertText.localized('GOAL_%@', ['Home']),
            body: const LiveActivityAlertText.literal('2 – 1'),
            sound: 'goal.caf',
          )
          .build());
      final alert = aps['alert'] as Map<String, Object?>;
      expect(alert['title'], {'loc-key': 'GOAL_%@', 'loc-args': ['Home']});
      expect(alert['body'], '2 – 1');
      expect(alert['sound'], 'goal.caf');
    });

    test('rejects non-finite relevance scores', () {
      expect(() => LiveActivityPayloadBuilder().setRelevanceScore(double.nan),
          throwsArgumentError);
    });
  });

  group('LiveActivityPushNotification', () {
    test('sets the liveactivity push type and topic suffix', () {
      final notification = LiveActivityPushNotification(
        token: 'a' * 64,
        bundleId: 'com.example.app',
        payload: '{}',
      );
      expect(notification.pushType, PushType.liveActivity);
      expect(notification.topic, 'com.example.app.push-type.liveactivity');
    });

    test('does not double the topic suffix', () {
      final notification = LiveActivityPushNotification(
        token: 'a' * 64,
        bundleId: 'com.example.app.push-type.liveactivity',
        payload: '{}',
      );
      expect(notification.topic, 'com.example.app.push-type.liveactivity');
    });

    test('only accepts priorities 5 and 10', () {
      expect(
          () => LiveActivityPushNotification(
                token: 'a' * 64,
                bundleId: 'com.example.app',
                payload: '{}',
                priority: DeliveryPriority.doNotAwaken,
              ),
          throwsArgumentError);
    });
  });

  group('broadcast headers', () {
    test('defaults expiration to 0 and priority to 10', () {
      final headers = buildBroadcastHeaders(ApnsBroadcastNotification(
        bundleId: 'com.example.app',
        channelId: 'abc123',
        payload: '{}',
      ));
      expect(headers[':path'], '/4/broadcasts/apps/com.example.app');
      expect(headers['apns-channel-id'], 'abc123');
      expect(headers['apns-push-type'], 'liveactivity');
      expect(headers['apns-expiration'], '0');
      expect(headers['apns-priority'], '10');
    });

    test('rejects invalid bundle IDs and empty channel IDs', () {
      expect(
          () => ApnsBroadcastNotification(
              bundleId: 'a/b', channelId: 'c', payload: '{}'),
          throwsArgumentError);
      expect(
          () => ApnsBroadcastNotification(
              bundleId: 'com.example.app', channelId: '', payload: '{}'),
          throwsArgumentError);
    });
  });
}
