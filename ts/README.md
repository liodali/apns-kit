# apns-kit (TypeScript)

An HTTP/2 client for the Apple Push Notification service (APNs), written in TypeScript for **Bun** and **Node.js**,
with first-class support for **Live Activities**. It is an independent implementation inspired by
[Pushy](https://github.com/jchambers/pushy), the well-established Java APNs library, and follows its design: long-lived,
multiplexed HTTP/2 connections, a bounded connection pool with backoff, token- and certificate-based authentication, a
payload builder, and a mock APNs server for tests. It is not a fork or a line-by-line port.

- Live Activities end to end: start, update and end payloads validated against Apple's rules, push-to-start, broadcast
  push to channels (iOS 18+) and channel management
- Zero runtime dependencies: only `node:http2`, `node:tls` and `node:crypto`
- Works in any Node.js ≥ 18 project (ESM or CommonJS, with types for both) and in Bun ≥ 1.2
- Token (`.p8`) and TLS certificate (`.p12` / PEM) authentication
- HTTP CONNECT proxy support, plus a socket factory hook for SOCKS
- A mock APNs server that validates notifications the way Apple does

See the shared [protocol specification](../spec/PROTOCOL.md) for wire behavior.

## Feature parity with the JavaScript implementation

This **`ts/` implementation inside apns-kit** continues the TypeScript API from
pushy-ts. It is separate from the plain-JavaScript implementation in `js/` and
ships TypeScript declarations plus compiled ESM and CommonJS entry points.

### Verified support

- All **51 current JS root runtime exports** are present in TS. Existing public
  method names are retained, including `setFilterCriteria()`.
- Standard notifications, all 12 push types, token/PEM/PKCS#12 authentication,
  payloads, Live Activity start/update/end and push-to-start payloads, broadcasts,
  channel CRUD, proxy/custom TLS/socket hooks, metrics/logging, and mock servers.
- Notification/broadcast `AbortSignal` cancellation, queue limits, acquisition
  deadlines, stream caps, response-body bounds, numeric/timer validation, abort-safe
  setup, and awaited late-connection cleanup are implemented in source.
- `bun run check` passed after commit `b455b69`: typecheck, **70 Bun tests**, declaration/ESM/CommonJS
  build, and **12 Node ESM/CommonJS tests**. Passing these tests does not establish
  complete regression parity with JS or production APNs conformance.

### Remaining gaps found by direct comparison with js/

- [x] **Focus filter criteria:** implemented in `b455b69`, with regression coverage
  for string/object serialization and omission when null.
- [x] **Channel-management cancellation:** request options now include `signal`,
  and the shared channel `send()` forwards it. A pre-submission cancellation test
  confirms `deliveryUnknown: false` and no request submitted.
- [ ] **Additional channel cancellation regressions:** verify post-submission stream
  reset/connection reuse and cancellation while queued; the current dedicated
  regression covers pre-submission only.
- [ ] **Shared contract suite:** TS does not yet consume `spec/wire-contract.json`.
  Add serialization, captured endpoint-request, and response-parsing checks rather
  than assuming the JS fixtures also exercise TS.
- [ ] **Regression depth:** bring across the newer deterministic JS cases for
  cancellation across refused retries, peak stream admission, oversized-stream reset
  with same-connection reuse, and late setup/shutdown cleanup. The current TS
  post-submission cancellation test still assumes submission after a 50 ms delay.

**Conclusion:** the two identified runtime feature gaps are fixed. Shared-contract
and deterministic regression coverage still lag JS; passing the current suite is
not evidence of complete behavioral equivalence or production APNs conformance.

## Install

Choose the TypeScript package directory explicitly. The repository root is not an
npm package. From a consuming application's directory:

```sh
npm install /absolute/path/to/apns-kit/ts
# or
bun add /absolute/path/to/apns-kit/ts
```

Bun can load TypeScript sources directly. For Node or tarball distribution, install
this directory's development dependencies and run `npm run build` in `ts/`; then
use `npm pack` and install the generated tarball. The build produces `dist/index.js`,
`dist/index.cjs`, `dist/index.d.ts`, and `dist/index.d.cts`.

Both `ts/package.json` and `js/package.json` currently declare `apns-kit@0.1.0`.
They are alternative implementations, not two separately named dependencies. Pick
one directory/tarball; a canonical publishing strategy is needed before releasing
both, because they cannot be distinct npm releases under the same name/version.

## Quick start

```ts
import { ApnsClient, ApnsPayloadBuilder, ApnsSigningKey, DEVELOPMENT_APNS_HOST, PushType } from "apns-kit";

const client = new ApnsClient({
  host: DEVELOPMENT_APNS_HOST, // PRODUCTION_APNS_HOST in production
  signingKey: await ApnsSigningKey.loadFromPkcs8File("AuthKey_ABC123DEFG.p8", "TEAMID1234", "ABC123DEFG"),
});

const response = await client.sendNotification({
  token: deviceToken,
  topic: "com.example.app",
  pushType: PushType.ALERT,
  payload: new ApnsPayloadBuilder().setAlertTitle("Hello").setAlertBody("From apns-kit").setSound("default").build(),
});

if (response.accepted) {
  console.log("Accepted", response.apnsId);
} else {
  console.log("Rejected", response.rejectionReason);
  if (response.tokenInvalidationTimestamp) {
    // The device token is no longer valid; stop sending to it.
  }
}

// On shutdown:
await client.close();
```

CommonJS works the same way: `const { ApnsClient } = require("apns-kit");`.

Create one client per set of credentials when your app starts and share it. Each client keeps its connections open
and sends many notifications over each connection at once.

### Accepted, rejected, or failed

`sendNotification` distinguishes three outcomes, as Pushy does:

| Outcome | What you get | What to do |
| --- | --- | --- |
| Accepted | Resolves with `accepted: true` | Nothing; APNs will try to deliver it. |
| Rejected | Resolves with `accepted: false` and a `rejectionReason` | Inspect status/reason: correct permanent errors, handle invalid tokens, and back off for throttling or transient server failures. |
| Failed | Rejects with a transport, cancellation, timeout, overload, or other error | Determine whether submission occurred. Incomplete replies and post-submission cancellation may mean delivery is unknown; do not blindly resend. |

## Live Activities

Live Activities are updated with ActivityKit push notifications. apns-kit follows Apple's spec in
[Starting and updating Live Activities with ActivityKit push notifications](https://developer.apple.com/documentation/activitykit/starting-and-updating-live-activities-with-activitykit-push-notifications).

### Update or end a Live Activity

Send to the Live Activity's push token (from `activity.pushTokenUpdates` in your app). `LiveActivityPushNotification`
sets the headers Apple requires (`apns-push-type: liveactivity`, `apns-topic: <bundle ID>.push-type.liveactivity`) and
only accepts priorities 5 and 10.

```ts
import { LiveActivityEvent, LiveActivityPayloadBuilder, LiveActivityPushNotification, DeliveryPriority } from "apns-kit";

const payload = new LiveActivityPayloadBuilder()
  .setEvent(LiveActivityEvent.UPDATE)
  .setContentState({ homeScore: 2, awayScore: 1, minute: 67 }) // must match your ActivityAttributes.ContentState
  .setStaleDate(new Date(Date.now() + 15 * 60_000))
  .setRelevanceScore(100)
  .setAlert({ title: { locKey: "GOAL_%@", locArgs: ["Home"] }, body: "2 – 1", sound: "goal.caf" })
  .build();

await client.sendNotification(
  new LiveActivityPushNotification(activityPushToken, "com.example.app", payload, {
    priority: DeliveryPriority.CONSERVE_POWER, // 5 doesn't count toward the hourly budget; use 10 for urgent updates
  }),
);

// Ending: final content state, and when to remove it from the Lock Screen (a past date removes it immediately)
new LiveActivityPayloadBuilder()
  .setEvent(LiveActivityEvent.END)
  .setContentState({ homeScore: 3, awayScore: 1, minute: 90 })
  .setDismissalDate(new Date(Date.now() + 60 * 60_000))
  .build();
```

`timestamp` defaults to the time of `build()`; the system ignores updates older than the one it shows, so it must
increase with every push. `build()` throws when a payload breaks Apple's rules: a missing event, an update without
`content-state`, a start without attributes or alert, start-only keys on updates, `dismissal-date` outside `end`.

### Start a Live Activity remotely (push-to-start)

Send to the push-to-start token (from `Activity<…>.pushToStartTokenUpdates`). Starts need `attributes-type`,
`attributes`, a `content-state` and an alert. On iOS 18+, ask for an update token or subscribe the activity to a
broadcast channel in the same payload:

```ts
const start = new LiveActivityPayloadBuilder()
  .setEvent(LiveActivityEvent.START)
  .setAttributesType("MatchAttributes")
  .setAttributes({ homeTeam: "Home", awayTeam: "Away" })
  .setContentState({ homeScore: 0, awayScore: 0, minute: 0 })
  .setAlert({ title: "Kick-off", body: "Home vs Away has started", sound: "default" })
  .setInputPushToken(true) // or .setInputPushChannel(channelId)
  .build();

await client.sendNotification(new LiveActivityPushNotification(pushToStartToken, "com.example.app", start));
```

### Broadcast to many devices with channels (iOS 18+)

For events followed by many people, create a channel per event, give its ID to your app (which subscribes with
`pushType: .channel(channelId)`, or via `setInputPushChannel` on push-to-start), and broadcast one update to everyone.
Broadcasts can update and end Live Activities, not start them. Your app needs the broadcast capability, enabled on
developer.apple.com.

```ts
import {
  ApnsChannelManagementClient,
  DEVELOPMENT_CHANNEL_MANAGEMENT_HOST, // PRODUCTION_CHANNEL_MANAGEMENT_HOST in production
  MessageStoragePolicy,
} from "apns-kit";

// Channel management uses its own APNs host (port 2195 in development, 2196 in production, picked automatically)
const channels = new ApnsChannelManagementClient({ host: DEVELOPMENT_CHANNEL_MANAGEMENT_HOST, signingKey });

const { channelId } = await channels.createChannel("com.example.app", {
  messageStoragePolicy: MessageStoragePolicy.NO_MESSAGE_STORED, // higher budget; use MOST_RECENT_MESSAGE_STORED for rare updates
});

// Broadcasts go through the regular ApnsClient
const response = await client.sendBroadcastNotification({
  bundleId: "com.example.app", // no push type suffix
  channelId,
  payload, // an update or end payload, at most 5 KB
});
console.log(response.accepted, response.apnsUniqueId);

await channels.listChannels("com.example.app"); // { channels: [...] }
await channels.readChannel("com.example.app", channelId); // { messageStoragePolicy, pushType }
await channels.deleteChannel("com.example.app", channelId); // when the event is over (limit: 10,000 channels)
```

Broadcasts default to `apns-expiration: 0` and priority 10. Channels created with `NO_MESSAGE_STORED` only accept an
expiration of 0. Channel management methods reject with `ChannelManagementError` (with `statusCode`, `reason` and
`apnsRequestId`) when APNs refuses a request.

## Authentication

**Token-based (recommended).** Load the `.p8` key from Apple's developer portal. Tokens are created, cached and
refreshed automatically (every 50 minutes by default).

```ts
const signingKey = await ApnsSigningKey.loadFromPkcs8File("AuthKey_ABC123DEFG.p8", teamId, keyId);
// Keys kept in environment variables work too: PEM, PEM with escaped "\n", or the bare base64 body.
const fromEnv = ApnsSigningKey.loadFromPkcs8(process.env.APNS_KEY!, teamId, keyId);
```

**Certificate-based.** Pass a PKCS#12 bundle or a PEM certificate and key:

```ts
new ApnsClient({ host, clientCredentials: { pfx: readFileSync("push-cert.p12"), passphrase: "secret" } });
new ApnsClient({ host, clientCredentials: { cert: certPem, key: keyPem } });
```

## Client options

| Option | Default | Description |
| --- | --- | --- |
| `host` | required | `PRODUCTION_APNS_HOST` or `DEVELOPMENT_APNS_HOST` |
| `port` | `443` | `ALTERNATE_APNS_PORT` (2197) is also supported by Apple |
| `signingKey` / `clientCredentials` | one required | Token or TLS authentication, never both |
| `tokenExpirationMs` | 50 min | Lifetime of authentication tokens |
| `concurrentConnections` | `1` | Maximum number of connections to keep open |
| `maxQueuedRequests` | `0` (unbounded) | Reject excess queued acquisitions with `OverloadError` |
| `acquireTimeoutMs` | `0` (none) | Acquisition deadline including cold setup; `AcquireTimeoutError` on expiry |
| `maxConcurrentStreams` | `0` (peer-only) | Client-side per-connection stream cap; wait or use another connection when full |
| `maxResponseBodySize` | `1048576` (1 MiB) | Bound reply bytes and reset only the oversized stream; non-positive uses default |
| `connectionTimeoutMs` | none | Give up on connection attempts after this long |
| `closeAfterIdleMs` | 60 000 | Close idle connections (they reopen on demand); `0` disables |
| `gracefulShutdownTimeoutMs` | none | How long `close()` waits for in-flight notifications |
| `trustedServerCertificates` | system roots | Custom PEM CA trust replaces Node's default CA set; useful for mocks, not certificate pinning |
| `hostnameVerification` | `true` | Leave on outside of tests |
| `tlsOptions` | none | Extra `tls.connect` options (`ciphers`, `minVersion`, `secureContext`, `lookup` for custom DNS…), or a function returning them for each new connection, e.g. to rotate certificates. Verification can't be disabled |
| `proxy` | none | `{ host, port, username?, password? }` HTTP CONNECT proxy |
| `socketFactory` | none | `(host, port) => Promise<Duplex>` for custom transports such as SOCKS |
| `metricsListener` | none | Hooks for sent/acknowledged/failed notifications and connection lifecycle |
| `logger` | silent | Any `{ debug, info, warn, error }` logger, e.g. `console` or pino |

`sendNotification(notification, { signal })` and
`sendBroadcastNotification(notification, { signal })` accept an `AbortSignal`.
`RequestCancelledError.deliveryUnknown` is false before submission and true after
a stream exists; cancellation does not prove APNs did not process the request.
Channel-management methods also accept `signal` in their request options and
forward it through the same cancellation machinery.

Prefer Pushy's builder style? `ApnsClientBuilder` keeps Pushy's method names:

```ts
const client = new ApnsClientBuilder()
  .setApnsServer(PRODUCTION_APNS_HOST)
  .setSigningKey(signingKey)
  .setConcurrentConnections(4)
  .build();
```

## Notifications

Any object with `token`, `topic` and `payload` can be sent. Optional fields map to APNs headers:

| Field | Header | Notes |
| --- | --- | --- |
| `expiration` | `apns-expiration` | A `Date`, or `0` to deliver once without storing; omitted means APNs's default |
| `priority` | `apns-priority` | `DeliveryPriority.IMMEDIATE` (10), `CONSERVE_POWER` (5), `DO_NOT_AWAKEN` (1) |
| `pushType` | `apns-push-type` | `PushType.ALERT`, `BACKGROUND`, `VOIP`, `LIVE_ACTIVITY`, `WIDGETS`, `CONTROLS`, … |
| `collapseId` | `apns-collapse-id` | At most 64 bytes |
| `apnsId` | `apns-id` | A canonical UUID |

`SimpleApnsPushNotification` gives Pushy's defaults: it expires after one day and uses immediate priority.

## Payloads

```ts
const payload = new ApnsPayloadBuilder()
  .setAlertTitle("Order shipped")
  .setAlertBody("Your order #1234 is on its way")
  .setBadgeNumber(1)
  .setSound("default")
  .setThreadId("orders")
  .setInterruptionLevel(InterruptionLevel.TIME_SENSITIVE)
  .addCustomProperty("orderId", 1234)
  .build();
```

`ApnsPayloadBuilder` also writes Live Activity keys, as Pushy's does; `LiveActivityPayloadBuilder` (above) is the
stricter choice for Live Activities.

## Testing with the mock server

`MockApnsServer` speaks the APNs protocol and, with `ValidatingPushNotificationHandlerFactory`, rejects notifications
the way Apple would (bad tokens, wrong topics, invalid or expired provider tokens, oversized payloads, and so on). It
also validates broadcasts against the channels you register with `broadcastChannels` (unknown channels, topic
mismatches, nonzero expirations on no-storage channels, payloads over 5 KB).

```ts
import { ApnsVerificationKey, MockApnsServer, ValidatingPushNotificationHandlerFactory } from "apns-kit";

const server = new MockApnsServer({
  serverCredentials: { cert: serverCertPem, key: serverKeyPem },
  handlerFactory: new ValidatingPushNotificationHandlerFactory({
    deviceTokensByTopic: { "com.example.app": [deviceToken] },
    verificationKeys: [{ key: ApnsVerificationKey.fromSigningKey(signingKey), topics: ["com.example.app"] }],
  }),
});
const port = await server.start();

const client = new ApnsClient({ host: "localhost", port, signingKey, trustedServerCertificates: caPem });
```

Test certificates for local use can be generated with `bun run gen:test-certs`.

## Development

```sh
bun install
bun test             # unit and integration tests against the mock server (Bun)
bun run test:node    # builds dist/ and runs end-to-end tests under Node.js (ESM and CommonJS)
bun run typecheck
bun run check        # all of the above
```

## License

MIT. Pushy is © Jon Chambers, also under the MIT license; see [LICENSE](LICENSE).
