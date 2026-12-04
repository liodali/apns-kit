# apns-kit

A multi-language toolkit for the **Apple Push Notification service (APNs)**. Send **standard push notifications**
to devices (alert, background, VoIP and every other push type), plus first-class **Live Activities**, **broadcast
push** to channels (iOS 18+), and **channel management**.

apns-kit is an independent, from-scratch implementation. Its design is inspired by
[Pushy](https://github.com/jchambers/pushy) — the well-established Java APNs library — which we use as a reference
and guide, but apns-kit is **not a fork or a port of Pushy**. Each language lives in its own subfolder as an
idiomatic package; they all implement the same wire protocol and feature set, so you can pick the one that fits your
stack and expect identical behavior.

> **Java isn't supported.** apns-kit covers JavaScript, Dart, Go and Rust. If you need a Java APNs client, use
> [Pushy](https://github.com/jchambers/pushy) itself.

| Port | Folder | Package | Status |
| --- | --- | --- | --- |
| JavaScript (Bun / Node.js) | [`js/`](js/) | `apns-kit` | ✅ Reference port — 85 Bun tests + Node 18–24 e2e |
| Dart / Flutter | [`dart/`](dart/) | `apns_kit` | ✅ 100 tests (token + certificate auth) |
| Go | [`go/`](go/) | `apnskit` | ✅ 71 tests, race-clean |
| Rust | [`rust/`](rust/) | `apns-kit` | ✅ 73 tests, clippy-clean |

All four ports share the core feature set below and a common wire contract
(`spec/wire-contract.json`). Hardening is not yet identical across ports: JS has
response-memory and acquisition bounds but defers caller-driven cancellation and a
client-side stream cap (see [`js/README.md`](js/README.md#hardening-parity-with-the-other-ports)).

## What every port implements

- **Standard push notifications** — send alert, background, VoIP, location, MDM and every other push type to a device
  token (`POST /3/device/{token}`), with accept/reject results and token-invalidation timestamps.
- **HTTP/2 provider client** — long-lived, multiplexed connections; a bounded connection pool with exponential
  backoff (1 s → 60 s); idle-close and graceful shutdown; retries for streams the server refused before processing.
- **Authentication** — token-based (`.p8`, ES256 JWT, auto-refreshed every 50 min) and certificate-based (PEM / PKCS#12).
- **Customizable transport** — per-connection TLS config (rotate certificates, choose cipher suites) and a socket
  factory for proxies / custom DNS in restricted networks, in every port.
- **All 12 `apns-push-type` values** — including the newest `accessory`, `controls` and `widgets`.
- **Live Activities** — start / update / end payloads validated against Apple's rules, push-to-start,
  `input-push-token` / `input-push-channel`.
- **Broadcast push** — `POST /4/broadcasts/apps/{bundleId}` with `apns-channel-id`.
- **Channel management** — create / read / list / delete on the dedicated management hosts.
- **Payload builders** — the full `aps` dictionary, critical-alert sounds, interruption levels, and the
  `filter-criteria` Focus key.
- **A mock APNs server** — validates notifications the way Apple does, for tests.

## What apns-kit adds beyond Pushy

Pushy is our design reference; these are the features apns-kit adds on top of its feature set (carried into every
port):

- Broadcast push + channel management (Pushy issue [#1081](https://github.com/jchambers/pushy/issues/1081)).
- A strict `LiveActivityPayloadBuilder` that enforces Apple's start/update/end rules.
- Localized alert `title`/`body` as `{loc-key, loc-args}` objects (Pushy issue
  [#1112](https://github.com/jchambers/pushy/issues/1112)).
- The `filter-criteria` `aps` key for Focus filtering (current Apple payload spec).
- One shared auth token per client (avoids `TooManyProviderTokenUpdates`), standard JWS (P1363) signatures, and
  customizable TLS / certificate rotation (Pushy issue [#951](https://github.com/jchambers/pushy/issues/951)).

See [`spec/PROTOCOL.md`](spec/PROTOCOL.md) for the language-agnostic wire behavior every port must match.
(A deeper Pushy analysis note is kept locally under `js/docs/`, which is gitignored.)

## Repository layout

```
apns-kit/
├── spec/      # language-agnostic protocol spec + conformance notes
├── examples/  # cross-port example guide (see examples/README.md)
├── scripts/   # generate-test-fixtures.sh (regenerate the gitignored test certs/keys)
├── js/        # JavaScript reference port (Bun / Node.js, zero runtime deps)
├── dart/      # Dart / Flutter port
├── go/        # Go port (net/http + x/net/http2)
└── rust/      # Rust port (tokio + h2 + rustls)
```

## Examples

Runnable example scaffolding (a plain alert push, a Live Activity update/broadcast, and channel management) is kept
**locally** under each port's `examples/` folder and the top-level `examples/` guide; these paths are gitignored by
repo policy, so they are not part of the published packages. The published libraries ship the client, payload
builders, and mock server; see each port's README for usage snippets. Examples talk to the real gateway, so bring
your own `.p8` key; credentials are gitignored.

## Tests

The test suites run fully offline against each port's validating mock server. The TLS/signing-key fixtures are
synthetic and **gitignored**; regenerate them once after cloning:

```sh
./scripts/generate-test-fixtures.sh
```

Then run the per-port suites (`bun test`, `go test ./...`, `cargo test`, `dart test`).

## License

MIT. apns-kit is an independent implementation, not a derivative of Pushy's code.
[Pushy](https://github.com/jchambers/pushy) (© Jon Chambers, MIT) is credited as a design reference and guide.
