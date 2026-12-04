# apns-kit (Rust)

Rust port of [apns-kit](../README.md). Implements the [conformance spec](../spec/PROTOCOL.md) with full feature
parity: HTTP/2 provider client, token + certificate auth, Live Activities, broadcast push, channel management, and a
validating mock APNs server.

Built on `tokio` + `h2` (multiplexed HTTP/2), `rustls` + `tokio-rustls` (TLS), and `p256` (ECDSA P-256 / ES256,
PKCS#8).

## Usage

```rust
use apns_kit::*;

# async fn example() -> Result<()> {
let key = SigningKey::load_pkcs8_file("AuthKey_ABC.p8", "TEAMID", "KEYID")?;
let client = Client::new(ClientOptions {
    host: DEVELOPMENT_APNS_HOST.into(),
    signing_key: Some(key),
    ..Default::default()
})?;

let payload = PayloadBuilder::new().alert_body("Hello").build();
let resp = client.send_notification(&Notification {
    token: device_token, topic: "com.example.app".into(),
    push_type: Some(PushType::Alert), payload, ..Default::default()
}).await?;
// resp.accepted / resp.rejection_reason / resp.token_invalidation_timestamp
client.close().await;
# Ok(())
# }
```

Live Activities, broadcasts and channels:

```rust
let la_payload = LiveActivityPayloadBuilder::new()
    .event(LiveActivityEvent::Update)
    .content_state(state).build()?;
let la = LiveActivityNotification::new(token, "com.example.app", la_payload, DeliveryPriority::ConservePower)?;
client.send_notification(&la.to_notification()).await?;

client.send_broadcast_notification(&BroadcastNotification {
    bundle_id: "com.example.app".into(), channel_id, payload: la_payload,
    expiration: None, priority: None, apns_request_id: None,
}).await?;

let cm = ChannelManagementClient::new(opts)?;
cm.create_channel("com.example.app", MessageStoragePolicy::NoMessageStored, None).await?;
```

## Layout

`src/notification.rs`, `payload.rs`, `live_activity.rs`, `auth.rs`, `connection.rs`, `pool.rs`, `client.rs`,
`channel.rs`, `mock_server.rs`, `error.rs`, `constants.rs`.

## Tests

```sh
cargo test
cargo clippy --all-targets
```

73 tests (clippy-clean) cover the payload builders (incl. `filter-criteria`), Live Activity validation, ES256
sign/verify with DER interop, the token provider, and end-to-end sends against the mock server (accept/reject,
`Unregistered` timestamps, oversized payloads, multiplexing, certificate auth, broadcasts, channel CRUD). Test
certificates are in `tests/certs/`.

## Notes

- The mock server's TLS-auth path uses a configured `tls_topic` (the certificate's UID) rather than parsing the
  client certificate subject, to avoid an extra x509-parsing dependency. Production APNs derives the topic from the
  certificate's UID as usual.
- ECDSA signing is deterministic (RFC 6979); a token minted within the same second with the same claims is
  byte-identical, which is expected.
- Transport is customizable, matching the Go/Dart/JS ports: `tls_config` builds the rustls `ClientConfig` per
  connection (rotate certificates, choose cipher suites), and `socket_factory` opens the raw pre-TLS TCP socket —
  e.g. through a proxy or a custom DNS resolver in restricted networks.
