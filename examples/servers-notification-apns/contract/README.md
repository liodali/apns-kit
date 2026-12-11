# Shared demo HTTP contract (v1)

All five backends (JavaScript, TypeScript/Bun, Dart, Go, Rust) implement this identical contract so
the SwiftUI app can switch backends by URL alone. Each server imports its local
`apns-kit` package for APNs transport and JWT signing — none re-implement them.

## Conventions

- JSON request/response bodies, `Content-Type: application/json`.
- Protected routes require `Authorization: Bearer <DEMO_SECRET>` (the demo access
  secret configured on the server). `GET /health` is open.
- Request bodies are limited (`MAX_BODY_BYTES`, default 65536); oversized bodies → `413`.
- Registrations are bounded, in-memory, and expire (`REGISTRATION_TTL_SECONDS`,
  default 3600; `MAX_REGISTRATIONS`, default 1000). A backend restart clears them.
- Errors are JSON: `{ "error": { "code": "<machine_code>", "message": "<human>" } }`.
  Credentials and full device tokens are never logged or returned.

## Routes

| Method & path | Auth | Purpose |
| --- | --- | --- |
| `GET /health` | no | `{ status, language, version, mock, registrations }` readiness |
| `POST /v1/registrations` | yes | register/refresh a typed token → `{ id, kind, expiresAt }` |
| `DELETE /v1/registrations/{id}` | yes | remove a registration → `204` |
| `POST /v1/notifications` | yes | alert to a registered device token |
| `POST /v1/live-activities/{id}/updates` | yes | progress/content-state update to an activity token |
| `POST /v1/live-activities/{id}/end` | yes | final content state + end the activity |

### `POST /v1/registrations`

Request: `{ "kind": "device" | "activity", "token": "<hex>" }`
- `device`: a standard APNs device push token (topic = app bundle ID).
- `activity`: a Live Activity update token (topic = `<bundle-id>.push-type.liveactivity`).

Response `201`: `{ "id": "<opaque>", "kind": "...", "expiresAt": "<ISO-8601>" }`.
Invalid kind/token → `400 invalid_registration`.

### `POST /v1/notifications`

Request: `{ "registrationId": "<id>", "title": "...", "body": "...", "sound": "default"? }`
Response `200`: `{ "accepted": bool, "apnsId": "...", "rejectionReason": "..."? , "tokenInvalidationTimestamp": "..."? }`.
Unknown/expired registration → `404 unknown_registration`. Non-device registration → `400 wrong_token_kind`.

### `POST /v1/live-activities/{id}/updates` and `/end`

Request: `{ "contentState": { ... }, "alert": { "title", "body" }?, "staleDate": "..."?, "dismissalDate": "..."? }`
(`/end` ignores `staleDate` and sets a dismissal date.) The registration must be an
`activity` token. Response shape matches `/v1/notifications`.

## Delivery semantics

- APNs **acceptance is not proof of device presentation**; the response reports the
  gateway's acceptance/rejection and `apns-id` separately from transport errors.
- Ambiguous delivery outcomes are **not silently retried**; they surface as
  `502 delivery_unknown` (or the mapped transport error) for the caller to reconcile.
- Transport/cancellation failures map to `502`/`504` with a machine code, distinct
  from APNs rejections (which are `200` with `accepted:false`).

## Error codes

`unauthorized` (401), `invalid_registration` / `wrong_token_kind` / `invalid_body` (400),
`unknown_registration` (404), `payload_too_large` (413), `registration_limit` (429),
`delivery_unknown` / `apns_unavailable` (502), `deadline_exceeded` (504),
`not_configured` (503), `internal` (500).

## Configuration (environment)

| Variable | Default | Meaning |
| --- | --- | --- |
| `HOST` | `127.0.0.1` | bind address (loopback by default) |
| `PORT` | `8080` | bind port (`0` = ephemeral, used by tests) |
| `DEMO_SECRET` | — | access secret for protected routes (required to send) |
| `APNS_MOCK` | `0` | `1` = use the port's `MockApnsServer` (offline) |
| `APNS_MOCK_FIXTURES` | port `test/fixtures` | TLS/auth fixtures for mock mode |
| `APNS_KEY_PATH` / `APNS_KEY_ID` / `APNS_TEAM_ID` | — | real signing key (real mode) |
| `APNS_TOPIC` | — | app bundle ID / topic |
| `APNS_PRODUCTION` | `0` | `1` = production gateway (real mode) |
| `MAX_BODY_BYTES` | `65536` | request body limit |
| `REGISTRATION_TTL_SECONDS` | `3600` | registration expiry |
| `MAX_REGISTRATIONS` | `1000` | registration bound |

See `fixtures.json` for shared example request payloads.
