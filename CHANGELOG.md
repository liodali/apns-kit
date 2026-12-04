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
- **Bounded load + admission (Go/Dart/Rust).** Atomic per-connection stream admission; capacity-aware pool selection
  that distinguishes a healthy saturated connection from a dead one (`ErrStreamSaturated` /
  `ConnectionSaturatedError` / `Error::StreamSaturated`); bounded acquisition queues (`maxQueuedRequests` →
  overload) and acquisition deadlines (`acquireTimeout`) covering cold dials; configurable response-body size limit
  (default 1 MiB) and active-stream cap.
- **Dart cancellation.** `ApnsCancellation` (per-request signal + `.after` deadline) threaded through acquisition and
  the request; stream-only reset on cancellation; typed `ApnsExpiration` (omit / deliver-once / at) with legacy
  compatibility; `copyWith` with unambiguous nullable clearing (including priority).
- **Payload ownership + model invariants.** Specialized Live Activity builders snapshot caller collections (incl.
  nested); Go `cloneJSONValue` preserves nil-vs-empty for all JSON-compatible kinds; build maps are independent
  snapshots; send-boundary enforcement of Live Activity priority + topic suffix with checked conversions
  (`ToNotificationChecked` / `to_notification_checked`).
- **Shared cross-language wire contract.** `spec/wire-contract.json` plus per-port contract tests (Go, Dart, Rust,
  JS) asserting header constants, payload facts, expiration, error-reason parsing, and endpoint request
  method/path/routing headers (captured channel requests). This is serialization + endpoint-request consistency
  coverage, not full APNs conformance.
- **JavaScript hardening.** Response-body size limit (`maxResponseBodySize`, resets only the oversized stream);
  acquisition bounds (`maxQueuedRequests` → `OverloadError`, `acquireTimeoutMs` → `AcquireTimeoutError`); shutdown
  settlement that aborts owned setup and settles waiters promptly; abort-safe connection setup; awaited late
  connection cleanup; numeric-option validation (incl. Node timer-duration bounds). Caller-driven cancellation and a
  client-side stream cap are deferred (documented in `js/README.md`).
- **Root CI.** `.github/workflows/ci.yml` runs all four ports' suites + static checks (Go vet/race, Rust clippy,
  Dart analyze, Bun) and a Node 18/20/22/24 e2e matrix, plus a repeated concurrency lane.

### Security / repository hygiene
- Test fixtures and real credentials (`*.p8`, `*.p12`, `*.key`, `*.pem`, `.env*`) are gitignored; regenerate test
  fixtures with the script above instead of committing them.
- Tracked markdown is `README.md`, `CHANGELOG.md`, and `spec/*.md`; other internal notes and review docs stay local.
  Example scaffolding (`examples/`, per-port `examples/`) is gitignored and not part of the published packages.
