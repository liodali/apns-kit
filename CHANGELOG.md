# Changelog

## Unreleased

### Fixed
- **Go / Rust transport replay safety.** Requests whose delivery outcome is unknown (I/O failure after submission,
  GOAWAY covering the stream) are no longer retried automatically. Only failures proven unprocessed are replayed:
  `REFUSED_STREAM`, GOAWAY above the peer's last-stream-ID, and a connection closing before submission. New ambiguous
  outcome errors: Go `ErrDeliveryUnknown`, Rust `Error::DeliveryUnknown` / `Error::GoAwayUnprocessed`.
- **Go request cancellation.** The caller's `context` is now attached to the request, so cancellation/deadlines abort
  the round trip and body read promptly and surface unchanged (no reclassification as a retryable connection error).
- **Dart mutual-TLS mock server.** `MockApnsServer` now trusts the client CA (`clientCaPem`) when
  `requestClientCertificate` is set; previously the server-side handshake failed with `CERTIFICATE_VERIFY_FAILED`
  and the certificate-auth tests hung.

### Changed
- Rejection/retry documentation across all ports now distinguishes permanent request errors (400/404/405/410/413),
  authentication recovery (403), throttling (429), transient failures (500/503), and ambiguous transport outcomes.

### Added
- Runnable examples for every port (`send-notification`, `live-activity`, `channel-management`); see
  [`examples/README.md`](examples/README.md).
- `scripts/generate-test-fixtures.sh` regenerates the synthetic TLS/signing-key test fixtures for all four ports.
- Rust `socket_factory` option (parity with Go/Dart/JS): open the raw pre-TLS socket through a proxy or a custom DNS
  resolver for restricted networks (the Pushy #1121 use case).

### Security / repository hygiene
- Test fixtures and real credentials (`*.p8`, `*.p12`, `*.key`, `*.pem`, `.env*`) are gitignored; regenerate test
  fixtures with the script above instead of committing them.
- Only `README.md` and `CHANGELOG.md` markdown files are tracked; internal notes/specs stay local.
