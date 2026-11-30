import 'package:apns_kit/apns_kit.dart';
import 'package:test/test.dart';

void main() {
  group('typed expiration (M3)', () {
    test('explicit wire meanings', () {
      expect(const ApnsExpiration.omit().headerValue, isNull);
      expect(const ApnsExpiration.deliverOnce().headerValue, '0');
      final ts = DateTime.fromMillisecondsSinceEpoch(1700000000000);
      expect(ApnsExpiration.at(ts).headerValue, '1700000000');
    });

    test('flows through notification headers', () {
      final n = SimpleApnsPushNotification(
        token: 'a' * 64,
        topic: 'com.example.app',
        payload: '{}',
        expiration: const ApnsExpiration.deliverOnce(),
      );
      expect(buildNotificationHeaders(n)['apns-expiration'], '0');
    });

    test('legacy forms still work', () {
      expect(formatExpiration(0), '0');
      expect(formatExpiration(null), isNull);
      expect(
          formatExpiration(DateTime.fromMillisecondsSinceEpoch(1700000000000)),
          '1700000000');
      expect(ApnsExpiration.fromLegacy(0).headerValue, '0');
      expect(ApnsExpiration.fromLegacy(null).headerValue, isNull);
    });

    test('invalid legacy value is rejected', () {
      expect(() => ApnsExpiration.fromLegacy('soon'), throwsArgumentError);
    });
  });

  group('copyWith (M8)', () {
    final base = SimpleApnsPushNotification(
      token: 'a' * 64, topic: 'com.example.app', payload: '{}',
      collapseId: 'c1', apnsId: 'id1',
    );

    test('replaces provided fields and keeps the rest', () {
      final copy = base.copyWith(payload: '{"x":1}', collapseId: 'c2');
      expect(copy.payload, '{"x":1}');
      expect(copy.collapseId, 'c2');
      expect(copy.apnsId, 'id1');
      expect(copy.token, base.token);
    });

    test('null clears a nullable field explicitly', () {
      final copy = base.copyWith(collapseId: null, apnsId: null);
      expect(copy.collapseId, isNull);
      expect(copy.apnsId, isNull);
    });

    test('omitting a nullable field keeps it', () {
      final copy = base.copyWith(payload: '{}');
      expect(copy.collapseId, 'c1');
      expect(copy.apnsId, 'id1');
    });
  });

  group('shared options composition (M1)', () {
    test('withOptions composes NotificationOptions', () {
      const options = NotificationOptions(
        expiration: ApnsExpiration.deliverOnce(),
        priority: DeliveryPriority.conservePower,
        collapseId: 'c',
        apnsId: 'id',
      );
      final n = SimpleApnsPushNotification.withOptions(
        token: 'a' * 64, topic: 'com.example.app', payload: '{}',
        options: options,
      );
      expect(n.collapseId, 'c');
      expect(n.apnsId, 'id');
      expect(n.priority, DeliveryPriority.conservePower);
      expect(buildNotificationHeaders(n)['apns-expiration'], '0');
    });

    test('default options omit the expiration header', () {
      final n = SimpleApnsPushNotification.withOptions(
        token: 'a' * 64, topic: 'com.example.app', payload: '{}',
      );
      expect(buildNotificationHeaders(n).containsKey('apns-expiration'), isFalse);
    });
  });
}