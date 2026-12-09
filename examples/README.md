# apns-kit examples

Runnable examples for every port. Each one talks to the **real** APNs gateway, so you need your own credentials:

- A token-based signing key (`.p8`) from the Apple Developer portal, plus its **Key ID** and your **Team ID**.
- A device push token (hex) for the app/topic you're sending to.

> **Keep secrets out of git.** The repository `.gitignore` excludes `*.p8`, `*.p12`, `*.key`, `*.pem` and `.env*`,
> so a key you drop in here (or anywhere in the tree) won't be committed. Never `git add -f` a credential.

## Plan: four notification servers + one SwiftUI app

**Status: planned, not implemented.** Build two sibling examples:

- **`examples/example-app/`** — one simple native SwiftUI iOS app and its Live
  Activity widget extension, shared by all four backends.
- **`examples/servers-notification-apns/`** — four interchangeable HTTP servers
  using the JavaScript, Dart, Go, and Rust apns-kit packages.

Use delivery progress to demonstrate standard notifications and Live Activities
on the Lock Screen / Dynamic Island. The app selects a backend URL; it is not
nested inside a server project and does not need a separate version per language.

```text
examples/
├── README.md                         # this plan and cross-port example guide
├── example-app/                      # simple native SwiftUI iOS app
│   ├── README.md                     # Xcode signing, capabilities, device setup
│   ├── NotificationDemo/             # SwiftUI app, registration and delegate
│   └── LiveActivityWidget/            # WidgetKit: Lock Screen + Dynamic Island
└── servers-notification-apns/
    ├── README.md                     # setup, run commands, troubleshooting
    ├── contract/                     # shared HTTP and ActivityKit payload fixtures
    ├── javascript/                   # plain JavaScript, Node.js / Bun; no TypeScript
    ├── dart/                         # small Dart HTTP server
    ├── go/                           # small Go HTTP server
    └── rust/                         # small Rust HTTP server
```

### Scope and constraints

- **Same contract, four backends:** each server imports its local apns-kit package;
  do not implement APNs transport or JWT signing again. Keep dependencies minimal
  and share fixtures, not cross-language implementation code.
- **Small runnable examples:** no database, accounts, queues, Docker, or hosted
  service required. Use bounded in-memory registrations with expiry; a backend
  restart requires registration again. Bind to loopback by default and document
  explicit LAN exposure for physical-device testing.
- **One simple SwiftUI app in `examples/example-app/`:** configurable backend URL,
  permission/registration status, last
  notification, delivery progress, and buttons to register, send an alert, start,
  update, and end a Live Activity. Share one `ActivityAttributes` / `ContentState`
  model between the app and widget extension.
- **MVP platform:** iOS 16.2+; provide notification-only fallback when Live
  Activities are unavailable or disabled. Dynamic Island requires supported
  hardware; use the Lock Screen presentation on other supported devices.
- **MVP lifecycle:** start locally in the foreground with push updates enabled,
  observe the per-activity push token, register it with the selected backend,
  then send remote update/end pushes. Observe token rotation and activity
  termination; replace/remove stale registrations.
- **Optional later milestones:** remote push-to-start (iOS 17.2+), followed by
  broadcast/channel management (iOS 18+). Device, push-to-start, and activity-update
  tokens are distinct. Broadcast subscription is a separate flow, not required
  for the initial token-addressed demo.
- **Credentials stay on the backend:** configure `.p8` path, team/key IDs, bundle
  ID, APNs environment, port, and demo access secret via environment variables.
  Never embed signing keys in the app, commit real tokens/credentials, log full
  tokens, or expose an unrestricted public push relay. The demo secret is a local
  safeguard, not production authentication.
- **Real-device baseline:** require an Apple developer team with Push Notifications
  enabled, signing/provisioning, an APNs key, an explicit app bundle ID, and a
  signed physical device. Configure Live Activities support and the widget
  extension. Match APNs environment to the signed app's entitlement; the widget
  extension's bundle ID is not the notification topic.
- **Networking:** a physical device cannot reach the Mac through `localhost`.
  Document a reachable LAN URL and local-network privacy configuration where
  needed. Prefer HTTPS; any HTTP/ATS exception must be narrow, development-only,
  and documented—not a global production security bypass.

### Shared demo HTTP contract

All four servers expose these versioned routes. Define identifiers, token kinds,
validation, JSON errors, and example requests in
`examples/servers-notification-apns/contract/`; the app implements this same contract.

| Route | Purpose |
| --- | --- |
| `GET /health` | Backend language/version and non-secret readiness information |
| `POST /v1/registrations` | Register/refresh a typed device or activity token; return an opaque registration ID |
| `DELETE /v1/registrations/{id}` | Remove an expired, rotated, or unused registration |
| `POST /v1/notifications` | Send a title/body alert to a registered device |
| `POST /v1/live-activities/{registrationId}/updates` | Send validated progress/content state to an activity update token |
| `POST /v1/live-activities/{registrationId}/end` | Send final content state and end the activity |

Use the main app bundle ID for standard pushes and
`<bundle-id>.push-type.liveactivity` for activity pushes. Return APNs acceptance,
rejection, and request IDs separately from transport/cancellation errors.
**Acceptance is not proof of device presentation.** Do not silently retry
ambiguous delivery outcomes. Apply request/body limits, protect registration/send
routes with the demo access secret, and shut clients down cleanly. Display useful
errors without exposing credentials or full tokens.

### Implementation and acceptance checklist

- [ ] **1. Make sources distributable:** narrow the root `examples` ignore rule to
  track this guide, `examples/example-app/`, and `examples/servers-notification-apns/`
  source, fixtures, Xcode project, and
  `.env.example` files. Keep real credentials, local config, Xcode user state,
  and build products ignored. Do not broadly unignore existing local examples.
- [ ] **2. Specify the contract:** registration/token kinds, request/response JSON,
  delivery attributes/content state, timestamps, expiry, auth, limits, and errors.
- [ ] **3. Build four servers:** consistent configuration/run commands, reusable
  clients, bounded registrations, validation, graceful shutdown, and mock-backed
  contract/smoke tests.
- [ ] **4. Build the SwiftUI app and widget:** notification permission and APNs
  registration, foreground presentation and notification taps, backend token
  registration, and Lock Screen / compact / minimal / expanded Dynamic Island
  layouts. Expose lifecycle/registration state and disable actions until ready.
- [ ] **5. Verify every backend on a real device:** register → alert → foreground
  activity start → token registration → remote update → remote end. Check a
  notification while backgrounded/locked and foreground presentation explicitly.
  Record device/iOS/backend versions and distinguish accepted pushes from observed
  UI. Background delivery and Live Activity updates are not guaranteed timers.
- [ ] **6. Cover failures:** denied permissions, disabled Live Activities, invalid
  tokens, wrong environment/topic, token rotation, backend restart, unreachable
  server, and ambiguous transport errors. Mocks cannot prove Dynamic Island UI.
- [ ] **7. Document and automate:** clean-clone setup, Xcode requirements, four run
  commands, safe environment templates, `curl` examples, screenshots, and a
  troubleshooting matrix. Add backend checks to CI; keep credentialed/device
  testing separate from offline suites.
- [ ] **8. Extend after MVP:** push-to-start, then broadcast/channel lifecycle,
  with separate capability checks, token/subscription handling, fixtures, and
  real-device acceptance tests.

## Existing standalone examples

The commands below describe the current per-port examples, not the planned demo.

## Environment variables

All examples read the same variables:

| Variable | Meaning |
| --- | --- |
| `APNS_KEY_PATH` | Path to your `.p8` signing key |
| `APNS_KEY_ID` | The key's 10-character Key ID |
| `APNS_TEAM_ID` | Your 10-character Team ID |
| `APNS_TOPIC` | App bundle ID / topic (e.g. `com.example.app`) |
| `DEVICE_TOKEN` | Device push token (hex) |
| `APNS_PRODUCTION` | Set to `1` to use the production gateway (default: sandbox) |

Live Activity / broadcast examples additionally accept:

| Variable | Meaning |
| --- | --- |
| `CHANNEL_ID` | Broadcast to this channel instead of a single token (iOS 18+) |
| `END` | Set to `1` to end the Live Activity instead of updating it |

The JS Live Activity example uses `APNS_BUNDLE_ID` and `ACTIVITY_TOKEN` (same meaning as `APNS_TOPIC` / `DEVICE_TOKEN`).

## Run

```sh
# JavaScript (Bun or Node) — from js/
APNS_KEY_PATH=~/keys/AuthKey_ABC.p8 APNS_KEY_ID=ABC123DEFG APNS_TEAM_ID=TEAMID1234 \
APNS_TOPIC=com.example.app DEVICE_TOKEN=<hex> bun examples/send-notification.js

# Go — from go/
... go run ./examples/send-notification
... go run ./examples/live-activity
... go run ./examples/channel-management

# Rust — from rust/
... cargo run --example send_notification
... cargo run --example live_activity
... cargo run --example channel_management

# Dart — from dart/
... dart run example/send_notification.dart
... dart run example/live_activity.dart
... dart run example/channel_management.dart
```

Each port has three examples:

- **send-notification** — one alert push to a device token.
- **live-activity** — update/end a Live Activity by token, or broadcast to a channel (`CHANNEL_ID`).
- **channel-management** — create, read, list and delete a broadcast channel.

## No credentials? Use the mock server

Every port ships a validating `MockApnsServer` for tests. The test suites (and the synthetic fixtures regenerated by
`../scripts/generate-test-fixtures.sh`) run fully offline — see each port's README.
