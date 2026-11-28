/// Token-based ("p8") authentication: signing keys, ES256 JSON Web Tokens and
/// the token provider that refreshes them.
///
/// Crypto uses the `ecdsa` + `elliptic` packages (P-256 / ES256), `crypto`
/// (SHA-256) and `asn1lib` (PKCS#8 / SPKI parsing) — no pointycastle.
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:asn1lib/asn1lib.dart';
import 'package:crypto/crypto.dart' as crypto;
import 'package:ecdsa/ecdsa.dart';
import 'package:elliptic/elliptic.dart';

/// The P-256 (prime256v1 / secp256r1) curve used by APNs.
final Curve _p256 = getP256();

/// OID 1.2.840.10045.3.1.7 (prime256v1).
const String _p256Oid = '1.2.840.10045.3.1.7';

Uint8List _derFromInput(Object input) {
  if (input is Uint8List) return input;
  if (input is List<int>) return Uint8List.fromList(input);
  if (input is! String) {
    throw ArgumentError.value(input, 'input', 'Expected PEM text or DER bytes');
  }
  var text = input.replaceAll(r'\n', '\n').trim();
  if (text.contains('-----BEGIN')) {
    final body = text
        .split('\n')
        .where((l) => !l.startsWith('-----') && l.trim().isNotEmpty)
        .join();
    return Uint8List.fromList(base64Decode(body));
  }
  // The bare base64 body of a PEM file (common in environment variables).
  return Uint8List.fromList(base64Decode(text.replaceAll(RegExp(r'\s+'), '')));
}

void _assertP256(Curve curve) {
  if (curve != _p256) {
    throw ArgumentError(
        'APNs keys must use the P-256 curve, but got ${curve.name}.');
  }
}

bool _isP256Oid(ASN1ObjectIdentifier oid) => oid.identifier == _p256Oid;

/// A private key used to sign authentication tokens for token-based ("p8")
/// APNs authentication. Keys are issued by Apple and identified by a
/// ten-character key ID; they belong to the team with the given ten-character
/// team ID.
class ApnsSigningKey {
  final String keyId;
  final String teamId;
  final PrivateKey privateKey;

  ApnsSigningKey(this.keyId, this.teamId, this.privateKey) {
    _assertP256(privateKey.curve);
  }

  /// Loads a signing key from a PKCS#8 file such as the `AuthKey_XXXXXXXXXX.p8`
  /// file downloaded from Apple's developer portal.
  static Future<ApnsSigningKey> loadFromPkcs8File(
      String path, String teamId, String keyId) async {
    return loadFromPkcs8(await File(path).readAsString(), teamId, keyId);
  }

  /// Synchronous variant of [loadFromPkcs8File].
  static ApnsSigningKey loadFromPkcs8FileSync(
      String path, String teamId, String keyId) {
    return loadFromPkcs8(File(path).readAsStringSync(), teamId, keyId);
  }

  /// Loads a signing key from the contents of a `.p8` file. Accepts a PEM
  /// string, a PEM string with escaped `\n` newlines (as often found in
  /// environment variables), the bare base64 body of the PEM, or DER bytes.
  static ApnsSigningKey loadFromPkcs8(
      Object pkcs8, String teamId, String keyId) {
    final der = _derFromInput(pkcs8);
    final top = ASN1Parser(der).nextObject() as ASN1Sequence;
    // PKCS#8: SEQUENCE { version, AlgorithmIdentifier, OCTET STRING privateKey }
    final algorithm = top.elements[1] as ASN1Sequence;
    final curveOid = algorithm.elements[1] as ASN1ObjectIdentifier;
    if (!_isP256Oid(curveOid)) {
      throw ArgumentError('APNs keys must use the P-256 curve.');
    }
    final privateKeyOctet = top.elements[2] as ASN1OctetString;
    // Inner SEC1 ECPrivateKey: SEQUENCE { INTEGER 1, OCTET STRING d, [0] curve,
    // [1] publicKey }. asn1lib parses the context-specific elements too; we only
    // need the second element (the private scalar d).
    final ecPrivateKey =
        ASN1Parser(privateKeyOctet.valueBytes()).nextObject() as ASN1Sequence;
    final d = (ecPrivateKey.elements[1] as ASN1OctetString).valueBytes();
    return ApnsSigningKey(keyId, teamId, PrivateKey.fromBytes(_p256, d));
  }
}

/// A public key used to verify authentication tokens, e.g. in a mock APNs
/// server.
class ApnsVerificationKey {
  final String keyId;
  final String teamId;
  final PublicKey publicKey;

  ApnsVerificationKey(this.keyId, this.teamId, this.publicKey) {
    _assertP256(publicKey.curve);
  }

  /// Derives the verification key that matches a signing key.
  factory ApnsVerificationKey.fromSigningKey(ApnsSigningKey key) {
    return ApnsVerificationKey(key.keyId, key.teamId, key.privateKey.publicKey);
  }

  /// Loads a verification key from a PEM `PUBLIC KEY` (SPKI) string or DER
  /// bytes.
  static ApnsVerificationKey loadFromSpki(
      Object spki, String teamId, String keyId) {
    final sequence =
        ASN1Parser(_derFromInput(spki)).nextObject() as ASN1Sequence;
    final algorithm = sequence.elements[0] as ASN1Sequence;
    final curveOid = algorithm.elements[1] as ASN1ObjectIdentifier;
    if (!_isP256Oid(curveOid)) {
      throw ArgumentError('APNs keys must use the P-256 curve.');
    }
    final point = (sequence.elements[1] as ASN1BitString).contentBytes();
    final hex = point.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
    return ApnsVerificationKey(keyId, teamId, PublicKey.fromHex(_p256, hex));
  }
}

String _base64UrlEncode(List<int> bytes) =>
    base64Url.encode(bytes).replaceAll('=', '');

Uint8List _base64UrlDecode(String segment) {
  if (!RegExp(r'^[A-Za-z0-9_-]*$').hasMatch(segment)) {
    throw ArgumentError('Token segment is not base64url-encoded.');
  }
  try {
    return base64Url.decode(base64Url.normalize(segment));
  } on FormatException {
    throw ArgumentError('Token segment is not base64url-encoded.');
  }
}

Map<String, Object?> _parseJsonObject(String segment, String what) {
  final text = utf8.decode(_base64UrlDecode(segment));
  Object? decoded;
  try {
    decoded = jsonDecode(text);
  } catch (_) {
    throw ArgumentError('Could not parse $what as a JSON object: $text');
  }
  if (decoded is! Map<String, Object?>) {
    throw ArgumentError('Could not parse $what as a JSON object: $text');
  }
  return decoded;
}

/// A JSON Web Token (ES256) that authenticates a provider to the APNs gateway
/// when using token-based authentication.
///
/// Tokens are signed with standard JWS (IEEE P1363, `r || s`) signatures using
/// deterministic ECDSA (RFC 6979). When verifying, DER-encoded signatures, as
/// produced by Java's `SHA256withECDSA` (and therefore by Pushy), are accepted
/// too.
class AuthenticationToken {
  final String keyId;
  final String teamId;
  final DateTime issuedAt;

  /// The compact, base64url-encoded token.
  final String encoded;

  final Uint8List _signature;

  AuthenticationToken._(
      this.keyId, this.teamId, this.issuedAt, this.encoded, this._signature);

  /// Creates and signs a new token.
  factory AuthenticationToken.create(ApnsSigningKey signingKey,
      [DateTime? issuedAt]) {
    final issuedAtSeconds =
        (issuedAt ?? DateTime.now()).millisecondsSinceEpoch ~/ 1000;
    final header = _base64UrlEncode(utf8.encode(
        jsonEncode({'alg': 'ES256', 'typ': 'JWT', 'kid': signingKey.keyId})));
    final claims = _base64UrlEncode(utf8.encode(
        jsonEncode({'iss': signingKey.teamId, 'iat': issuedAtSeconds})));
    final signingInput = '$header.$claims';

    // Deterministic ECDSA (RFC 6979): no secure random source needed.
    final hash = crypto.sha256.convert(ascii.encode(signingInput)).bytes;
    final signature = deterministicSign(signingKey.privateKey, hash);
    final raw = Uint8List.fromList(signature.toCompact());

    return AuthenticationToken._(
      signingKey.keyId,
      signingKey.teamId,
      DateTime.fromMillisecondsSinceEpoch(issuedAtSeconds * 1000),
      '$signingInput.${_base64UrlEncode(raw)}',
      raw,
    );
  }

  /// Parses an encoded token without verifying its signature.
  ///
  /// Throws [ArgumentError] if the token is malformed.
  factory AuthenticationToken.parse(String encoded) {
    final segments = encoded.split('.');
    if (segments.length != 3) {
      throw ArgumentError(
          'Authentication tokens must have exactly three segments.');
    }

    final header = _parseJsonObject(segments[0], 'header');
    final claims = _parseJsonObject(segments[1], 'claims');

    final kid = header['kid'];
    final iss = claims['iss'];
    final iat = claims['iat'];
    if (kid is! String) {
      throw ArgumentError('Header must map a string value to the "kid" key.');
    }
    if (iss is! String) {
      throw ArgumentError('Claims must map a string value to the "iss" key.');
    }
    if (iat is! int) {
      throw ArgumentError('Claims must map an integer value to the "iat" key.');
    }

    return AuthenticationToken._(
        kid,
        iss,
        DateTime.fromMillisecondsSinceEpoch(iat * 1000),
        encoded,
        _base64UrlDecode(segments[2]));
  }

  /// The value of the `authorization` header carrying this token.
  String get authorizationHeader => 'bearer $encoded';

  /// Checks that the token was issued for the verification key's key and team
  /// and that its signature is valid. Accepts both P1363 and DER signatures.
  bool verifySignature(ApnsVerificationKey verificationKey) {
    if (keyId != verificationKey.keyId || teamId != verificationKey.teamId) {
      return false;
    }

    final Signature signature;
    try {
      signature = _signature.length == 64
          ? Signature.fromCompact(_signature)
          : Signature.fromDER(_signature);
    } catch (_) {
      return false;
    }

    final signingInput = encoded.substring(0, encoded.lastIndexOf('.'));
    final hash = crypto.sha256.convert(utf8.encode(signingInput)).bytes;
    try {
      return verify(verificationKey.publicKey, hash, signature);
    } catch (_) {
      return false;
    }
  }

  @override
  String toString() => encoded;
}

/// Hands out the current authentication token, minting a new one when the
/// current token is older than the configured lifetime or has been rejected by
/// the server as expired.
///
/// Pushy keeps one token per connection. This port shares a single token across
/// all of a client's connections, which keeps the client well clear of APNs's
/// `TooManyProviderTokenUpdates` limit when it holds several connections.
class AuthenticationTokenProvider {
  final ApnsSigningKey _signingKey;
  final Duration _tokenExpiration;
  final DateTime Function() _now;

  AuthenticationToken? _current;
  DateTime _mintedAt = DateTime.fromMillisecondsSinceEpoch(0);

  AuthenticationTokenProvider(this._signingKey, this._tokenExpiration,
      {DateTime Function()? now})
      : _now = now ?? DateTime.now;

  AuthenticationToken getToken() {
    final now = _now();
    final current = _current;
    if (current == null || now.difference(_mintedAt) >= _tokenExpiration) {
      _current = AuthenticationToken.create(_signingKey, now);
      _mintedAt = now;
    }
    return _current!;
  }

  /// Discards [token] if it is still the current token, so the next call to
  /// [getToken] mints a fresh one.
  void invalidate(AuthenticationToken token) {
    if (identical(_current, token)) {
      _current = null;
    }
  }
}
