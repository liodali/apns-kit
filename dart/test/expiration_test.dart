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
}