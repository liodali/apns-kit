import 'package:apns_kit/apns_kit.dart';
import 'package:apns_kit/src/pool.dart';
import 'package:test/test.dart';

void main() {
  final signingKey = ApnsSigningKey.loadFromPkcs8FileSync(
      'test/certs/AuthKey_TESTKEY123.p8', 'TEAMID1234', 'TESTKEY123');

  group('configuration validation (X6)', () {
    test('rejects invalid ports', () {
      for (final port in [0, -1, 70000]) {
        expect(
          () => ApnsClient(ApnsHttp2ClientOptions(
              host: 'localhost', port: port, signingKey: signingKey)),
          throwsA(isA<ArgumentError>()),
        );
      }
    });
  });

  group('reconnect jitter (X2)', () {
    test('stays within [d/2, d]', () {
      const d = Duration(seconds: 1);
      for (var i = 0; i < 1000; i++) {
        final j = jitterConnectDelay(d);
        expect(j >= d ~/ 2 && j <= d, isTrue, reason: 'jitter $j out of bounds');
      }
      expect(jitterConnectDelay(Duration.zero), Duration.zero);
    });
  });
}