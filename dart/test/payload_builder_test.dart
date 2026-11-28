import 'dart:convert';

import 'package:apns_kit/apns_kit.dart';
import 'package:test/test.dart';

Map<String, Object?> apsOf(String payload) =>
    (jsonDecode(payload) as Map<String, Object?>)['aps'] as Map<String, Object?>;

void main() {
  group('ApnsPayloadBuilder', () {
    test('builds an empty aps dictionary by default', () {
      expect(jsonDecode(ApnsPayloadBuilder().build()), {'aps': <String, Object?>{}});
    });

    test('builds alert title, body, subtitle, badge and sound', () {
      final payload = ApnsPayloadBuilder()
          .setAlertTitle('Order shipped')
          .setAlertBody('Your order #1234 is on its way')
          .setAlertSubtitle('Delivery tomorrow')
          .setBadgeNumber(3)
          .setSound('default')
          .setCategoryName('orders')
          .setThreadId('order-1234')
          .build();
      final aps = apsOf(payload);
      expect(aps['alert'], {
        'body': 'Your order #1234 is on its way',
        'title': 'Order shipped',
        'subtitle': 'Delivery tomorrow',
      });
      expect(aps['badge'], 3);
      expect(aps['sound'], 'default');
      expect(aps['category'], 'orders');
      expect(aps['thread-id'], 'order-1234');
    });

    test('prefers a string alert when only a body is set', () {
      final payload = ApnsPayloadBuilder()
          .setPreferStringRepresentationForAlerts(true)
          .setAlertBody('Hello!')
          .build();
      expect(apsOf(payload)['alert'], 'Hello!');
    });

    test('writes localized alert keys for regular notifications', () {
      final payload = ApnsPayloadBuilder()
          .setLocalizedAlertMessage('GAME_INVITE', ['Alice'])
          .setLocalizedAlertTitle('INVITE_TITLE', ['Bob'])
          .setLocalizedAlertSubtitle('INVITE_SUBTITLE')
          .build();
      final alert = apsOf(payload)['alert'] as Map<String, Object?>;
      expect(alert['loc-key'], 'GAME_INVITE');
      expect(alert['loc-args'], ['Alice']);
      expect(alert['title-loc-key'], 'INVITE_TITLE');
      expect(alert['title-loc-args'], ['Bob']);
      expect(alert['subtitle-loc-key'], 'INVITE_SUBTITLE');
      expect(alert.containsKey('subtitle-loc-args'), isFalse);
    });

    test('writes a critical alert sound dictionary', () {
      final payload = ApnsPayloadBuilder()
          .setCriticalAlertSound('alarm.caf', true, 0.8)
          .build();
      expect(apsOf(payload)['sound'],
          {'critical': 1, 'name': 'alarm.caf', 'volume': 0.8});
    });

    test('rejects out-of-range critical alert volume', () {
      expect(() => ApnsPayloadBuilder().setCriticalAlertSound('a.caf', true, 1.5),
          throwsRangeError);
    });

    test('writes background, mutable-content and interruption level', () {
      final payload = ApnsPayloadBuilder()
          .setContentAvailable(true)
          .setMutableContent(true)
          .setInterruptionLevel(InterruptionLevel.timeSensitive)
          .setRelevanceScore(0.9)
          .setTargetContentId('window-1')
          .build();
      final aps = apsOf(payload);
      expect(aps['content-available'], 1);
      expect(aps['mutable-content'], 1);
      expect(aps['interruption-level'], 'time-sensitive');
      expect(aps['relevance-score'], 0.9);
      expect(aps['target-content-id'], 'window-1');
    });

    test('writes filter-criteria (Focus filtering)', () {
      final payload =
          ApnsPayloadBuilder().setFilterCriteria('work-related').build();
      expect(apsOf(payload)['filter-criteria'], 'work-related');
    });

    test('writes url-args for web push', () {
      final payload =
          ApnsPayloadBuilder().setUrlArguments(['a', 'b']).build();
      expect(apsOf(payload)['url-args'], ['a', 'b']);
    });

    test('hides the action button with a null action-loc-key', () {
      final payload = ApnsPayloadBuilder()
          .setAlertBody('Hi')
          .setShowActionButton(false)
          .build();
      final alert = apsOf(payload)['alert'] as Map<String, Object?>;
      expect(alert.containsKey('action-loc-key'), isTrue);
      expect(alert['action-loc-key'], isNull);
    });

    test('adds custom properties outside aps and rejects the aps key', () {
      final payload =
          ApnsPayloadBuilder().addCustomProperty('orderId', 1234).build();
      final decoded = jsonDecode(payload) as Map<String, Object?>;
      expect(decoded['orderId'], 1234);
      expect(() => ApnsPayloadBuilder().addCustomProperty('aps', 1),
          throwsArgumentError);
    });

    test('moves sound into the alert and localizes with objects for Live Activities', () {
      final payload = ApnsPayloadBuilder()
          .setEvent(LiveActivityEvent.update)
          .setContentState({'homeScore': 2})
          .setSound('goal.caf')
          .setLocalizedAlertTitle('GOAL_TITLE', ['Home'])
          .setLocalizedAlertMessage('GOAL_BODY', ['Mbappé'])
          .setTimestamp(DateTime.fromMillisecondsSinceEpoch(1700000000000))
          .build();
      final aps = apsOf(payload);
      expect(aps.containsKey('sound'), isFalse);
      expect(aps['event'], 'update');
      expect(aps['timestamp'], 1700000000);
      final alert = aps['alert'] as Map<String, Object?>;
      expect(alert['sound'], 'goal.caf');
      expect(alert['title'], {'loc-key': 'GOAL_TITLE', 'loc-args': ['Home']});
      expect(alert['body'], {'loc-key': 'GOAL_BODY', 'loc-args': ['Mbappé']});
    });

    test('builds an MDM payload', () {
      expect(jsonDecode(ApnsPayloadBuilder().buildMdmPayload('magic')),
          {'mdm': 'magic'});
    });
  });
}
