import 'dart:convert';
import 'dart:io';

import 'package:apns_kit/apns_kit.dart';
import 'package:crypto/crypto.dart';
import 'package:ecdsa/ecdsa.dart';
import 'package:elliptic/elliptic.dart';
import 'package:test/test.dart';
import 'cert_guard.dart';

void main() {
  if (!certsAvailable()) {
    test('fixture-dependent tests', () {},
        skip: 'test/certs/ fixtures are not shipped in the published package');
    return;
  }
  final keyPath = 'test/certs/AuthKey_TESTKEY123.p8';
  late ApnsSigningKey signingKey;
  late ApnsVerificationKey verificationKey;

  setUpAll(() {
    signingKey = ApnsSigningKey.loadFromPkcs8FileSync(
        keyPath, 'TEAMID1234', 'TESTKEY123');
    verificationKey = ApnsVerificationKey.fromSigningKey(signingKey);
  });

  group('ApnsSigningKey', () {
    test('loads a .p8 file', () {
      expect(signingKey.keyId, 'TESTKEY123');
      expect(signingKey.teamId, 'TEAMID1234');
      expect(signingKey.privateKey.curve, getP256());
    });

    test('loads from PEM text, escaped newlines and bare base64', () {
      final pem = File(keyPath).readAsStringSync();
      expect(ApnsSigningKey.loadFromPkcs8(pem, 'T', 'K').privateKey.D,
          signingKey.privateKey.D);
      expect(
          ApnsSigningKey.loadFromPkcs8(pem.replaceAll('\n', r'\n'), 'T', 'K')
              .privateKey
              .D,
          signingKey.privateKey.D);
      final bare = pem
          .split('\n')
          .where((l) => !l.startsWith('-----') && l.isNotEmpty)
          .join();
      expect(ApnsSigningKey.loadFromPkcs8(bare, 'T', 'K').privateKey.D,
          signingKey.privateKey.D);
    });

    test('rejects garbage', () {
      expect(() => ApnsSigningKey.loadFromPkcs8('not a key', 'T', 'K'),
          throwsA(anything));
    });
  });

  group('AuthenticationToken', () {
    test('creates a three-segment ES256 JWT with the right claims', () {
      final token = AuthenticationToken.create(signingKey);
      final segments = token.encoded.split('.');
      expect(segments.length, 3);

      final header = jsonDecode(utf8.decode(base64Url.decode(base64Url.normalize(segments[0]))));
      final claims = jsonDecode(utf8.decode(base64Url.decode(base64Url.normalize(segments[1]))));
      expect(header, {'alg': 'ES256', 'typ': 'JWT', 'kid': 'TESTKEY123'});
      expect(claims['iss'], 'TEAMID1234');
      expect(claims['iat'], isA<int>());
      expect(token.authorizationHeader, 'bearer ${token.encoded}');
    });

    test('round-trips through parse and verifies with the matching key', () {
      final token = AuthenticationToken.create(signingKey);
      final parsed = AuthenticationToken.parse(token.encoded);
      expect(parsed.keyId, 'TESTKEY123');
      expect(parsed.teamId, 'TEAMID1234');
      expect(parsed.verifySignature(verificationKey), isTrue);
    });

    test('rejects a tampered token', () {
      final token = AuthenticationToken.create(signingKey);
      final segments = token.encoded.split('.');
      final tamperedClaims = base64Url
          .encode(utf8.encode(jsonEncode({'iss': 'EVILTEAM', 'iat': 1700000000})))
          .replaceAll('=', '');
      final tampered = AuthenticationToken.parse(
          '${segments[0]}.$tamperedClaims.${segments[2]}');
      expect(tampered.verifySignature(verificationKey), isFalse);
    });

    test('rejects a token for a different key or team', () {
      final otherKey = ApnsVerificationKey(
          'OTHERKEY', 'TEAMID1234', verificationKey.publicKey);
      final token = AuthenticationToken.create(signingKey);
      expect(token.verifySignature(otherKey), isFalse);
    });

    test('accepts DER-encoded signatures (as Java Pushy produces)', () {
      // Sign the same input with DER output, like Java's SHA256withECDSA.
      final token = AuthenticationToken.create(signingKey);
      final signingInput = token.encoded.substring(0, token.encoded.lastIndexOf('.'));
      final hash = sha256.convert(ascii.encode(signingInput)).bytes;
      final sig = deterministicSign(signingKey.privateKey, hash);
      final der = sig.toDER();
      final derEncoded =
          '$signingInput.${base64Url.encode(der).replaceAll('=', '')}';
      final parsed = AuthenticationToken.parse(derEncoded);
      expect(parsed.verifySignature(verificationKey), isTrue);
    });

    test('parse rejects malformed tokens', () {
      expect(() => AuthenticationToken.parse('a.b'), throwsArgumentError);
      expect(() => AuthenticationToken.parse('a.b.c'), throwsArgumentError);
    });
  });

  group('AuthenticationTokenProvider', () {
    test('caches the token until it expires, then mints a new one', () {
      var now = DateTime(2026, 1, 1);
      final provider = AuthenticationTokenProvider(
          signingKey, const Duration(minutes: 50),
          now: () => now);

      final first = provider.getToken();
      expect(identical(provider.getToken(), first), isTrue);

      now = now.add(const Duration(minutes: 51));
      final second = provider.getToken();
      expect(identical(second, first), isFalse);
    });

    test('invalidate forces a fresh token', () {
      final provider =
          AuthenticationTokenProvider(signingKey, const Duration(minutes: 50));
      final first = provider.getToken();
      provider.invalidate(first);
      expect(identical(provider.getToken(), first), isFalse);
    });
  });
}
