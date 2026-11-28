# APNs provider protocol — conformance spec

The language-agnostic behavior every `apns-kit` port must implement. Ports may differ in idiom, but not in what
goes over the wire or how outcomes are classified. Source of truth: Apple's
[Sending notification requests to APNs](https://developer.apple.com/documentation/usernotifications/sending-notification-requests-to-apns),
[Generating a remote notification](https://developer.apple.com/documentation/usernotifications/generating-a-remote-notification),
[broadcast push](https://developer.apple.com/documentation/usernotifications/sending-broadcast-push-notification-requests-to-apns) and
[channel management](https://developer.apple.com/documentation/usernotifications/sending-channel-management-requests-to-apns).

## Hosts and ports

| Purpose | Development | Production |
| --- | --- | --- |
| Notifications / broadcasts | `api.sandbox.push.apple.com` | `api.push.apple.com` |
| Channel management | `api-manage-broadcast.sandbox.push.apple.com` | `api-manage-broadcast.push.apple.com` |

Notification port: `443` (or `2197`). Channel-management port: `2195` (dev) / `2196` (prod). TLS 1.2+, ALPN `h2`.

## Three outcomes (the core contract)

1. **Accepted** — HTTP 200. Resolve normally; delivery is best-effort, not guaranteed.
2. **Rejected** — non-200 with a JSON body `{"reason": "...", "timestamp": <epoch ms>}`. Resolve normally with
   `accepted: false`. Handling is status-specific: 400/404/405/410/413 are permanent (don't resend unchanged;
   `Unregistered` / `BadDeviceToken` → drop the token); 403 → fix authentication (expired provider tokens are
   refreshed automatically); 429 → throttled, back off and retry; 500/503 → transient, retry later.
3. **Failed** — the request never completed (connection error, stream closed before reply). Raise an error.
   Only failures *known* to be unprocessed are retried automatically (see below). A failure after submission is an
   **ambiguous outcome**: APNs may have processed the request, so blindly resending may duplicate delivery
   (Go/Rust: `DeliveryUnknown`; JS/Dart: `StreamClosedBeforeReplyError`).

## Device notification

`POST /3/device/{token}`. Headers:

- `apns-topic` (required) — bundle ID, with a suffix for some push types.
- `apns-push-type` — one of: `alert`, `background`, `location`, `voip`, `complication`, `fileprovider`, `mdm`,
  `liveactivity`, `pushtotalk`, `widgets`, `controls`, `accessory`.
- `apns-priority` — `10` (immediate), `5` (conserve power), `1` (do not awaken). Omit → APNs uses 10.
- `apns-expiration` — epoch seconds; `0` = deliver once, never store. **Omit the header entirely when unset**
  (Pushy sends `0`; this toolkit lets APNs apply its default storage policy).
- `apns-collapse-id` (≤ 64 bytes), `apns-id` (canonical UUID), `authorization: bearer <JWT>` (token auth).

Response headers: `apns-id`, `apns-unique-id` (dev console lookup).

### Topic suffixes by push type

`liveactivity` → `.push-type.liveactivity`; `widgets` → `.push-type.widgets`; `controls` → `.push-type.controls`;
`accessory` → `.push-type.accessory`; `fileprovider` → `.pushkit.fileprovider`; `location` → `.location-query`;
`complication` → `.complication`; `pushtotalk` → `.voip-ptt`; `voip` → `.voip`. A bundle ID authorizes all its
suffixed topics.

### Payload size limits

4 KB (4096 bytes) for regular notifications; 5 KB (5120 bytes) for VoIP and broadcasts.

## Authentication

- **Token** — ES256 JWT: header `{alg: ES256, typ: JWT, kid}`, claims `{iss: teamId, iat: epoch seconds}`. Sign with
  standard JWS (IEEE P1363 `r || s`); accept DER too when verifying (Java Pushy emits DER). One token shared across a
  client's connections; refresh every 50 min (APNs expires at 60, rejects refreshes more often than every 20).
  `ExpiredProviderToken` wedges the connection → close it, mint a fresh token on a new connection.
- **Certificate** — TLS client cert (PEM or PKCS#12); allowed topics come from the cert subject `UID`.

## Connection behavior

- Ready once the server's first SETTINGS frame arrives. Respect `MAX_CONCURRENT_STREAMS`.
- Failed connect attempts back off 1 s, doubling to 60 s; success resets.
- Idle connections close after 60 s (configurable) and reopen on demand.
- GOAWAY → close the connection. Streams **above** the peer's last-stream-ID were not processed: retry on another
  connection. Streams **at or below** it may have been processed: if they fail, surface an ambiguous outcome — never
  replay automatically. The GOAWAY opaque data carries a JSON `{reason}`.
- REFUSED_STREAM → the server never processed it; retry on another connection (up to 3 times).
- I/O failure after submission → ambiguous outcome; do not retry automatically.
- Cancellation/deadline (where the port accepts a context) → abort the round trip and body read promptly; surface the
  cancellation error, never a retryable connection error.

## Live Activities

`apns-push-type: liveactivity`, topic `<bundleId>.push-type.liveactivity`, priority **5 or 10 only**. Payload `aps`:

- `event` (`start`/`update`/`end`) and `timestamp` (epoch seconds) always present; timestamp must increase.
- `start` requires `attributes-type`, `attributes`, `content-state`, and an `alert`; may set `input-push-token: 1`
  **or** `input-push-channel` (not both).
- `update` requires `content-state`. `dismissal-date` only on `end`.
- Alert `title`/`body` may be strings or `{loc-key, loc-args}` objects.

## Broadcast push (iOS 18+)

`POST /4/broadcasts/apps/{bundleId}` (no topic suffix). Headers: `apns-channel-id`, `apns-push-type: liveactivity`,
`apns-expiration` (default `0`), `apns-priority` (default 10), optional `apns-request-id`. Response: `apns-request-id`,
`apns-unique-id`. Can update/end, not start. Payload ≤ 5 KB. Channels with `NO_MESSAGE_STORED` accept expiration `0` only.

## Channel management

On the management hosts: `POST /1/apps/{bundleId}/channels` (create, body
`{"message-storage-policy": 0|1, "push-type": "LiveActivity"}` → 201 + `apns-channel-id`);
`GET /1/apps/{bundleId}/channels` + `apns-channel-id` (read → 200); `DELETE` same (→ 204);
`GET /1/apps/{bundleId}/all-channels` (list → 200 `{"channels": [...]}`). Limit 10,000 channels per app per environment.

## Payload `aps` keys (regular notifications)

`alert`, `badge`, `sound` (string or critical-alert dict `{critical, name, volume}`), `category`, `content-available`,
`mutable-content`, `thread-id`, `target-content-id`, `interruption-level` (`passive`/`active`/`time-sensitive`/`critical`),
`relevance-score`, **`filter-criteria`** (Focus filtering), `url-args` (web push), `summary-arg`/`summary-arg-count`,
plus the Live Activity keys above. Custom keys go **outside** `aps`. MDM payloads are `{"mdm": "<push magic>"}`.

## HPACK note for ports that control HTTP/2 framing

Apple recommends: `:path` and `authorization` as literal header fields **without indexing**;
`apns-id`/`apns-expiration`/`apns-collapse-id` incremental-indexing on first use then without-indexing; other fields
with incremental indexing. This keeps APNs's small dynamic table from filling up. (Node's `http2` and Dart's `http2`
manage this internally; Go/Rust ports control it directly.)

## Not a provider API

Apple's **Push Notification Console** and **Metrics** (delivery status export) are console-only — there is no public
provider REST API for them, so no port implements them.
