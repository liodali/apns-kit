# apns-kit admin dashboard

A local web dashboard (**Bun**, no dependencies) to **run the five demo backends**
and **send test notifications / Live Activities** through the shared contract.

```sh
cd examples/admin-dashboard
bun server.js         # → http://127.0.0.1:9000
```

Open http://127.0.0.1:9000.

## What it does

- **Backends:** start/stop the JavaScript, TypeScript, Dart, Go, and Rust demo servers
  (`../servers-notification-apns/`). JS and TypeScript run under Bun; Dart/Go/Rust use
  their toolchains. Each binds its own port (JS 8081, Dart 8082, Go 8083, Rust 8084,
  TypeScript 8085). Set `TYPESCRIPT_PORT` when starting the dashboard to override 8085.
  The TypeScript backend uses the separate `ts/` library, not the JavaScript implementation.
  Status is polled from `/health`; Rust/Go compile on first start, so allow a moment.
- **Configuration:** demo secret, topic (bundle ID), mock-vs-real APNs, and the
  signing-key path / Key ID / Team ID. Defaults to **mock mode** (offline) and the
  local key at `../utils/AuthKey_SBX38USYP8.p8`.
- **Register tokens:** register device or activity tokens; the dashboard keeps the
  returned registration IDs for the send actions.
- **Send a notification:** alert (title/body) to a registered device token.
- **Live Activity:** send a content-state update (status + progress) or end to a
  registered activity token.
- **Response log:** every contract call's HTTP status + JSON (acceptance, `apns-id`,
  rejection reason, or transport error).

The dashboard proxies contract calls through its own server (so the demo secret
stays server-side and there are no CORS issues). It never embeds the signing key —
the backend reads it from the configured path.

## Real APNs mode

Uncheck **Mock APNs**, set the topic to your bundle ID (e.g.
`com.adetify.notificationdemo`), and confirm the key path / Key ID / Team ID. The
backend then sends to Apple (sandbox by default; check **Production** for the
production gateway). Acceptance is reported separately from device presentation.

## Notes

- Source lives under `examples/`; this is a local testing tool, not a production service.
- Before the first mock-mode run, generate synthetic fixtures from the repository root:
  `./scripts/generate-test-fixtures.sh`.
- Run `bun test` here to test starting the TypeScript backend and proxying an alert
  through mock APNs. This does not prove device delivery.
- Stopping the dashboard stops any backends it started.
- For the SwiftUI app side, see [`../example-app/`](../example-app/).
