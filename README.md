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
(`spec/wire-contract.json`), including bounded load (response-memory, acquisition,
and stream caps) and caller-driven cancellation. See each port's README for
API-specific shapes (e.g. JS `AbortSignal`, Go `context`, Dart `ApnsCancellation`).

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

Current example scaffolding is local-only and gitignored. The following is the **planned example application**,
not an already implemented demo. The libraries continue to ship independently of the example apps.

### Plan: four notification servers + one SwiftUI app

Build a small end-to-end demo under `examples/servers-notification-apns/`: four interchangeable HTTP servers,
each using its own apns-kit implementation, and **one native iOS SwiftUI app** that works with any of them.
Use a simple delivery-progress scenario to demonstrate a standard notification and a Live Activity on the
Lock Screen / Dynamic Island.

```text
examples/servers-notification-apns/       # planned; not implemented yet
├── README.md                            # setup, run commands, device walkthrough, troubleshooting
├── contract/                            # shared HTTP examples and ActivityKit payload fixtures
├── javascript/                          # plain JavaScript, Node.js / Bun; no TypeScript
├── dart/                                # small Dart HTTP server
├── go/                                  # small Go HTTP server
├── rust/                                # small Rust HTTP server
└── ios/                                 # one shared native iOS example
    ├── NotificationDemo/                # SwiftUI app + notification registration/delegate
    ├── LiveActivityWidget/              # WidgetKit extension: Lock Screen + Dynamic Island
    └── README.md                        # Xcode signing, capabilities, device and deployment setup
```

#### Scope and constraints

- **Same demo, four backends:** identical HTTP contract and equivalent behavior; each backend imports its local
  apns-kit package instead of implementing JWT signing or APNs transport again. Keep dependencies minimal and
  share fixtures, not cross-language implementation code.
- **Small, runnable examples:** no database, accounts, queues, Docker, or hosted service required. Keep demo
  registrations in bounded in-memory storage with expiry; server restart requires registration again. Bind to
  loopback by default and document explicit LAN exposure for physical-device testing.
- **One iOS app:** a configurable backend URL, permission/registration status, last received notification,
  delivery-progress state, and buttons to register, send a test alert, start, update, and end a Live Activity.
  The widget extension shares a single `ActivityAttributes` / `ContentState` model with the app.
- **MVP platform:** iOS 16.2+ for the ActivityKit lifecycle APIs, with notification-only fallback when Live
  Activities are unavailable or disabled. Dynamic Island requires supported hardware; the Lock Screen UI is
  the fallback on other supported devices. Do not promise Dynamic Island on every iPhone.
- **MVP lifecycle:** start the activity locally in the foreground with push updates enabled, observe its
  per-activity push token, register that token with the selected backend, then send update/end pushes. The app
  must also observe token rotation and activity termination, replacing/removing stale registrations.
- **Later, separate milestones:** remote push-to-start (iOS 17.2+) and broadcast/channel management (iOS 18+).
  Push-to-start, standard device, and per-activity update tokens are distinct; never substitute one for another.
  Broadcast/channel subscription is a separate flow, not a requirement for the initial token-addressed demo.
- **Credentials stay on the backend:** `.p8` path, team ID, key ID, bundle ID, APNs environment, port, and a demo
  access secret come from documented environment variables. Never embed the signing key in the app, commit
  real tokens/credentials, log full tokens, or expose an unrestricted public push relay. A demo access secret
  is a local-development safeguard, not production authentication.
- **Real APNs walkthrough:** an Apple developer team with Push Notifications enabled, provisioning/signing,
  an APNs key, an explicit app bundle ID, and a signed physical device are the acceptance baseline. Configure
  the app's Live Activities support and widget extension; match the backend APNs environment to the signed
  app's entitlement. The widget extension's bundle ID is not the notification topic.
- **Networking:** a physical device cannot reach the Mac through `localhost`; document a reachable LAN URL
  and local-network privacy configuration where needed. Prefer HTTPS; any HTTP/ATS exception must be narrow,
  development-only, and documented—not a global production security bypass.

#### Shared example HTTP contract

All four servers expose the same versioned routes. Keep identifiers, validation, JSON errors, and example
requests documented in `contract/`; reject unsupported token kinds and invalid progress/state values.

| Route | Purpose |
| --- | --- |
| `GET /health` | Backend language/version and non-secret readiness information |
| `POST /v1/registrations` | Register/refresh a typed device or activity token; return an opaque demo registration ID |
| `DELETE /v1/registrations/{id}` | Remove an expired, rotated, or no-longer-used registration |
| `POST /v1/notifications` | Send a title/body alert to a registered device |
| `POST /v1/live-activities/{registrationId}/updates` | Send validated progress/content state to an activity update token |
| `POST /v1/live-activities/{registrationId}/end` | Send final content state and end the activity |

Use the main app bundle ID for standard pushes and `<bundle-id>.push-type.liveactivity` for activity pushes.
Return APNs acceptance/rejection and request IDs separately from transport/cancellation errors; acceptance is
**not proof of device presentation**. Preserve ambiguous-delivery semantics and do not silently retry such
outcomes. Apply request/body limits, protect registration/send routes with the demo access secret, and shut
clients down cleanly. The app displays useful errors without revealing credentials or full tokens.

#### Implementation and acceptance checklist

- [ ] **1. Make the example distributable:** narrow the root `examples` ignore rule so this demo's source,
  fixtures, Xcode project, README, and `.env.example` files are tracked. Keep real credentials, local
  configuration, Xcode user state, and build products ignored. Do not broadly unignore existing local examples.
- [ ] **2. Specify the contract:** define registration/token kinds, request/response JSON, shared delivery
  attributes/content state, timestamps, expiry, auth, limits, and error semantics before implementing servers.
- [ ] **3. Build the four servers:** consistent configuration and run commands, reusable APNs clients, bounded
  registration storage, validation, graceful shutdown, and contract/smoke tests against local mocks.
- [ ] **4. Build the SwiftUI app and widget:** request notification permission, register with APNs, handle
  foreground presentation and notification taps, register tokens with the selected backend, and render all
  required Lock Screen / compact / minimal / expanded Dynamic Island layouts. Make activity start/update/end
  and token-registration ordering visible; disable actions until their prerequisites are ready.
- [ ] **5. Verify the MVP on a real device with every backend:** register → alert → foreground local activity
  start → token registration → remote update → remote end. Check a notification while backgrounded/locked and
  handle foreground presentation explicitly. Record device/iOS/backend versions and distinguish APNs
  acceptance from observed UI; background delivery and Live Activity updates are not guaranteed timers.
- [ ] **6. Cover failures:** permission denied, Live Activities disabled, invalid/unregistered tokens, wrong
  APNs environment/topic, token rotation, backend restart, unreachable server, and ambiguous transport errors.
  Mock tests validate contracts and wire behavior; they cannot prove SpringBoard/Dynamic Island rendering.
- [ ] **7. Document and automate:** clean-clone setup, Xcode requirements, all four run commands, safe `.env`
  templates, example `curl` requests, screenshots, and a troubleshooting matrix. Add backend contract checks
  to CI; keep credentialed/device testing separate from offline suites.
- [ ] **8. Optional extensions after MVP:** push-to-start, then iOS 18+ broadcast/channel lifecycle, with separate
  capability checks, token/subscription handling, fixtures, and device acceptance tests.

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
