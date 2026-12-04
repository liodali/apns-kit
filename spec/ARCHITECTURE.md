# apns-kit — system design

Every port (JS, Dart, Go, Rust) implements the same layered design, inspired by Pushy (Java). Only the transport
and crypto primitives differ per language; the structure, wire behavior and outcome contract are identical
(see [`PROTOCOL.md`](PROTOCOL.md)).

## Layered architecture

```
┌──────────────────────────────────────────────────────────────────────┐
│  PUBLIC API                                                           │
│  ApnsClient · ApnsChannelManagementClient · (ApnsClientBuilder)       │
│  Notification · LiveActivityNotification · BroadcastNotification      │
│  PayloadBuilder · LiveActivityPayloadBuilder                          │
└───────────────────────────────┬──────────────────────────────────────┘
                                 │ sendNotification / sendBroadcast / channel ops
┌───────────────────────────────▼──────────────────────────────────────┐
│  BASE CLIENT  (request orchestration)                                 │
│  · option validation        · retry loop (unprocessed requests, ≤3×)  │
│  · metrics + logging hooks  · graceful shutdown / closed-state        │
└───────────────────────────────┬──────────────────────────────────────┘
                                 │ acquire()
┌───────────────────────────────▼──────────────────────────────────────┐
│  CONNECTION POOL                                                      │
│  · bounded capacity          · least-busy connection selection        │
│  · exponential backoff 1s→60s · idle eviction                         │
└───────────────────────────────┬──────────────────────────────────────┘
                                 │ request(headers, body)
┌───────────────────────────────▼──────────────────────────────────────┐
│  CONNECTION  (one HTTP/2 session, many multiplexed streams)           │
│  · in-flight counting        · GOAWAY / REFUSED_STREAM handling       │
│  · ExpiredProviderToken → invalidate + close   · idle timer / close   │
└───────────────────────────────┬──────────────────────────────────────┘
                                 │
┌───────────────────────────────▼──────────────────────────────────────┐
│  TRANSPORT   TLS 1.2+ (ALPN "h2")  →  HTTP/2                          │
│  JS: node:http2/tls   Dart: SecureSocket + http2   Go: x/net/http2    │
│  Rust: tokio-rustls + h2                                              │
└──────────────────────────────────────────────────────────────────────┘

Cross-cutting:
  AUTH        SigningKey(.p8) → TokenProvider → ES256 JWT (shared, 50-min refresh)
  MOCK SERVER same wire protocol + Apple-like validation, for tests
```

## The send path (core contract)

1. **Build headers** from the notification: `apns-topic`, `apns-push-type`, `apns-priority`, `apns-expiration`
   (omitted when unset), `apns-collapse-id`, `apns-id`.
2. **Acquire a connection** from the pool — open a new one below capacity, else reuse the least-busy open connection
   (HTTP/2 multiplexes, so one connection carries many notifications).
3. **Attach auth** — `authorization: bearer <JWT>` from the shared `TokenProvider` (token-based), or rely on the TLS
   client certificate (certificate-based).
4. **Open a stream** — `POST /3/device/{token}`, or `POST /4/broadcasts/apps/{bundleId}` for broadcasts, or the
   `/1/apps/...` channel-management endpoints.
5. **Classify the outcome** (the three-way contract):
   - `200` → **Accepted** (delivery is best-effort, not guaranteed).
   - non-200 + `{reason, timestamp}` → **Rejected** (status-specific: 400/404/405/410/413 permanent; 403 fix auth;
     429 back off and retry; 500/503 transient, retry later).
   - stream/connection failure before a reply → **Failed**. Known-unprocessed → retry automatically; failure after
     submission → **ambiguous outcome** (may have been processed; never replay automatically).
6. **Retry only unprocessed failures** — `REFUSED_STREAM`, GOAWAY above the peer's last-stream-ID, or a connection
   that was closing before submission — up to 3 times, on another connection.
7. **`ExpiredProviderToken`** wedges the connection → invalidate the token and close it; the next send mints a fresh
   token on a fresh connection.

## Authentication flow

```
.p8 (PKCS#8, P-256) ──► SigningKey ──► TokenProvider
                                          │  mint ES256 JWT: header {alg,typ,kid}, claims {iss,iat}
                                          │  P1363 (r||s) signature; cache 50 min; ONE token shared
                                          ▼  across all connections (avoids TooManyProviderTokenUpdates)
                                     authorization: bearer <jwt>
```

Verification (mock server) accepts both P1363 and DER signatures, so tokens produced by Java Pushy verify too.

## Connection lifecycle

- **Ready** once the server's first SETTINGS frame arrives; respect `MAX_CONCURRENT_STREAMS`.
- **Backoff** on failed dial: 1s doubling to 60s; a success resets it.
- **Idle** 60s (configurable) → close; reopened on demand.
- **GOAWAY** → close the connection. Streams above the peer's last-stream-ID were not processed (retry elsewhere);
  streams at or below it that fail are ambiguous outcomes (never replay automatically).
- **REFUSED_STREAM** → the server never processed it; retry on another connection.

## Mock server (tests)

A real HTTP/2 + TLS server that speaks the APNs protocol and validates like Apple: device-token registry, topic/push-type
rules, payload-size limits (4KB / 5KB VoIP+broadcast), provider-token verification, broadcast channels and in-memory
channel management. Each port's end-to-end tests run against its own mock server using shared test certificates.

## Per-language transport & crypto

| Concern | JS | Dart | Go | Rust |
| --- | --- | --- | --- | --- |
| HTTP/2 | `node:http2` | `package:http2` | `x/net/http2` | `h2` |
| TLS | `node:tls` | `dart:io` SecureSocket | `crypto/tls` | `rustls` + `tokio-rustls` |
| ES256 / P-256 | `node:crypto` | `ecdsa` + `elliptic` | `crypto/ecdsa` | `p256` |
| Async runtime | event loop | `Future`/`async` | goroutines | `tokio` |
| JSON | built-in | `dart:convert` | `encoding/json` | `serde_json` |
