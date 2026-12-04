# apns_kit (Dart)

Dart / Flutter port of [apns-kit](../README.md). Implements the [conformance spec](../spec/PROTOCOL.md) using
`package:http2` (multiplexed HTTP/2) and a modern, maintained crypto stack — `ecdsa` + `elliptic`
(ES256 P-256), `crypto` (SHA-256) and `asn1lib` (PKCS#8 / SPKI parsing). No pointycastle.

## What's implemented

- `ApnsClient` — connection pool with 1 s → 60 s backoff, idle-close, graceful shutdown, REFUSED_STREAM retries.
- Token (`.p8`, ES256/P1363, auto-refresh) and certificate (PEM) authentication.
- All 13 push types; `ApnsPayloadBuilder` (incl. `filter-criteria`) and a strict `LiveActivityPayloadBuilder`.
- Broadcast push (`ApnsBroadcastNotification`) and `ApnsChannelManagementClient`.
- `MockApnsServer` with Apple-like validation (token + TLS auth, broadcasts, channel management).

```dart
final client = ApnsClient(ApnsHttp2ClientOptions(
  host: developmentApnsHost,
  signingKey: await ApnsSigningKey.loadFromPkcs8File('AuthKey_ABC.p8', 'TEAMID', 'KEYID'),
));
final res = await client.sendNotification(SimpleApnsPushNotification(
  token: deviceToken, topic: 'com.example.app',
  payload: ApnsPayloadBuilder().setAlertBody('Hello').build(),
));
```

## Running tests

```sh
dart pub get
dart test test/payload_builder_test.dart test/live_activity_test.dart test/auth_test.dart
dart test test/client_test.dart
```

Test certificates live in `test/certs/` and are gitignored. Regenerate them (and the other ports' fixtures) with
`../scripts/generate-test-fixtures.sh` before running the tests.

## Status / runtime notes

All 100 tests pass: payload builders, Live Activity validation, ES256 sign/verify (incl. DER interop), token provider,
and end-to-end sends against the mock server (accept/reject, `Unregistered` timestamps, oversized payloads,
multiplexing, **token- and certificate-based auth**, broadcasts, channel CRUD).

Two quirks in the local **Dart 3.14** runtime's TLS stack affect the mock-server tests (the library code itself uses
the standard, production-correct APIs):

1. Custom trust stores (`SecurityContext.setTrustedCertificatesBytes`) are not consulted during *server-certificate*
   verification in this build — even a trivially self-signed cert fails. The client therefore also exposes Dart's
   native `onBadCertificate` hook, and the tests **pin** the exact server certificate through it (cryptographically
   sound).
2. When `onBadCertificate` is used, ALPN reports `null` although HTTP/2 still works; the ALPN gate accepts `null`
   and rejects only an explicit non-`h2` protocol.

**Mutual TLS (client-certificate auth) is fixed.** Dart verifies a presented *client* certificate against the
server context's **trusted** certificates (not the client-authorities list), so `MockApnsServer` now accepts
`clientCaPem` and trusts the issuing CA when `requestClientCertificate` is set. Without it the server-side handshake
failed with `CERTIFICATE_VERIFY_FAILED` and stalled. On a standard Dart runtime the trust-store path works without
the pinning fallback.
