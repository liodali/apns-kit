import 'package:apns_kit/src/connection.dart';
import 'package:test/test.dart';

void main() {
  // D3: ALPN acceptance is explicit and documented. An explicit non-h2 protocol
  // is always rejected; a missing (null) result is accepted only in compatibility
  // mode (the default, because some Dart runtimes do not report the protocol).
  group('isHttp2Alpn (D3)', () {
    test('accepts negotiated h2', () {
      expect(isHttp2Alpn('h2'), isTrue);
      expect(isHttp2Alpn('h2', allowMissing: true), isTrue);
    });

    test('always rejects an explicit non-h2 protocol', () {
      expect(isHttp2Alpn('http/1.1'), isFalse);
      expect(isHttp2Alpn('http/1.1', allowMissing: true), isFalse);
      expect(isHttp2Alpn('spdy/3'), isFalse);
    });

    test('missing protocol requires compatibility mode', () {
      expect(isHttp2Alpn(null), isFalse);
      expect(isHttp2Alpn(null, allowMissing: true), isTrue);
    });
  });
}