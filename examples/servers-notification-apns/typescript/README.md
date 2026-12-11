# TypeScript demo server (Bun)

A small `Bun.serve` backend for the shared SwiftUI app and admin dashboard. It
imports the local **`ts/src/index.ts`** implementation directly: no library build,
JavaScript-server wrapper, or runtime dependency install is needed.

From the repository root, generate synthetic certificates once for mock mode:

```sh
./scripts/generate-test-fixtures.sh
cd examples/servers-notification-apns/typescript
APNS_MOCK=1 DEMO_SECRET=dev-secret PORT=8080 bun index.ts
```

Then use `/health`, register a device or activity token, and send an alert or Live
Activity update/end through the [shared HTTP contract](../contract/README.md).
The [dashboard](../../admin-dashboard/) starts this backend on **8085** by default.
All configuration variables match the other demo servers. `APNS_MOCK_FIXTURES`
defaults to the synthetic `js/test/fixtures` directory; transport/signing still use
only the TypeScript library.

For real APNs, omit `APNS_MOCK=1` and configure `APNS_KEY_PATH`, `APNS_KEY_ID`,
`APNS_TEAM_ID`, `APNS_TOPIC`, and `DEMO_SECRET`. See the
[server guide](../README.md#real-apns-mode). Bind to loopback by default; set `HOST`
explicitly for LAN testing. This is a local development example, not a public push
relay. Registrations expire and are lost on restart.

## Checks

```sh
bun install                 # development types/compiler only
bun run typecheck
bun test                    # mock-backed API tests; generates fixtures if absent
```

Tests exercise HTTP routing, auth, token registrations, notification and activity
sends, validation, and body limits. They do **not** prove APNs/device delivery;
TypeScript real-device testing with the SwiftUI app remains pending.
