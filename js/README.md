# apns-kit

An HTTP/2 client for the Apple Push Notification service (APNs), written in plain JavaScript (ESM) for **Bun** and
**Node.js**, with first-class support for **Live Activities**. It is the JavaScript reference port of apns-kit,
inspired by the design of [Pushy](https://github.com/jchambers/pushy) (the well-established Java APNs library):
long-lived, multiplexed HTTP/2 connections, a bounded connection pool with backoff, token- and certificate-based
authentication, a payload builder, and a mock APNs server for tests.

- Live Activities end to end: start, update and end payloads validated against Apple's rules, push-to-start, broadcast
  push to channels (iOS 18+) and channel management
- Zero runtime dependencies: only `node:http2`, `node:tls` and `node:crypto`
- Works in any Node.js ≥ 18 project (ESM, or CommonJS via `require(esm)` on Node ≥ 22) and in Bun ≥ 1.2
- Token (`.p8`) and TLS certificate (`.p12` / PEM) authentication
- HTTP CONNECT proxy support, plus a socket factory hook for SOCKS
- A mock APNs server that validates notifications the way Apple does

See the root [protocol specification](../spec/PROTOCOL.md) for shared wire behavior.

## Migrating from pushy-ts

The plain-JavaScript implementation of apns-kit continues the functionality of
[`liodali/pushy-ts`](https://github.com/liodali/pushy-ts). It lives in **`apns-kit/js/`**.
The separate **[`ts/`](../ts/)** implementation retains TypeScript interfaces,
declaration files, and compiled ESM/CommonJS builds. Its identified filter-criteria
and channel-cancellation gaps are fixed; see its remaining coverage checklist. Dart, Go, and Rust expose independent APIs. This is a package/repository
migration, not a promise that every old packaging or TypeScript integration is unchanged.

### Functionality audit

Compared against pushy-ts commit
[`d852c3e`](https://github.com/liodali/pushy-ts/tree/d852c3e38bdcad314d19f8fbb4a547c923fe8b0e):

| Area | apns-kit JavaScript status |
| --- | --- |
| Public runtime API | All **46 original runtime exports** retained; no missing public instance/static method names or changed exported constant values found |
| Notifications | Device sends, all original push types, headers, response IDs, rejection reasons, and invalidation timestamps retained |
| Authentication | ES256 signing/verification, token caching, PEM and PKCS#12 credentials retained |
| Transport | HTTP/2 pooling, backoff, idle/graceful close, connection timeout, TLS hooks, custom sockets, and HTTP CONNECT proxy retained |
| Live Activities | Validated start/update/end builders, push-to-start payloads, localized alerts, update-token/channel fields retained |
| Broadcast/channels | Broadcast sends and channel create/read/list/delete retained |
| Utilities and testing | Payload/token utilities, client builder, metrics/logger hooks, accepting/validating mock server retained |
| Additions | `filter-criteria`, AbortSignal cancellation, acquisition queue/deadline bounds, stream admission cap, response limits, and lifecycle hardening |

**Verification:** all **56 original Bun tests** passed against the current JS
implementation using a temporary compatibility harness. The current JS suite
also passed **100 Bun tests + 12 Node ESM/CommonJS tests**. This establishes tested
runtime compatibility, not exhaustive behavioral equivalence or Apple production
conformance. It does not establish identical APIs across the other language ports.

### Intentional differences and migration constraints

- **Imports:** replace `"pushy-ts"` with `"apns-kit"`. Existing runtime class and
  method names remain available; rebuild dependencies against the new package.
- **Plain JavaScript, not TypeScript:** the package has no TypeScript source/build
  requirement and currently ships **no `.d.ts` / `.d.cts` declarations**. Original
  type-only exports such as `ApnsClientOptions`, `ApnsPushNotification`,
  `SocketFactory`, and `Logger` are not provided as TypeScript contracts. Typed
  consumers need declarations/adaptation; this is not type-level drop-in parity.
- **ESM packaging:** Node 18+ ESM and Bun remain supported. There is no separate
  compiled CommonJS bundle. The tested/documented `require("apns-kit")` path uses
  Node 22+ `require(esm)`; some newer Node 20 releases also implement that facility,
  but the old package's standalone CommonJS build is no longer provided. Older
  CommonJS applications can use asynchronous `import("apns-kit")` or stay on their
  previous package until adapted. Node 18/20 ESM support was not removed.
- **Installation:** the repository root is a monorepo, not the npm package. Do not
  replace the old GitHub install URL with `github:liodali/apns-kit` and expect npm
  to select `js/` automatically. Install/package the JS subdirectory as below.
- **Stricter configuration and bounded responses:** invalid numeric options now
  fail early, timer delays above `2^31 - 1` ms are rejected, and responses default
  to a 1 MiB cap. Account for the new errors and configure limits for unusually
  large channel-list responses. Acquisition/stream limits are opt-in.
- **Retry safety:** never treat every rejected promise as safe to resend.
  Cancellation after submission and an incomplete reply may have followed APNs
  processing. Only known-unprocessed failures are automatically retried.

**Choosing typed/CJS support:** those artifacts are not shipped by this `js/`
package, but the separate [`ts/`](../ts/) package builds them. TS still has shared-contract
and regression-coverage gaps relative to JS, documented in its README. Choose deliberately;
no missing original pushy-ts APNs runtime feature was identified in this JS audit.

## Install

Until using a published npm release, install the **JS package directory**, not the
GitHub monorepo root. From a consuming application's directory:

```sh
npm install /absolute/path/to/apns-kit/js
# or
bun add /absolute/path/to/apns-kit/js
```

For a portable tarball, run `npm pack` inside `apns-kit/js`, then install the
resulting `apns-kit-<version>.tgz` in the consuming app. Check package metadata and
contents before publishing or distributing it.

The package ships plain ES modules with no build step: Bun and Node.js load `src/`
directly, and there are no runtime dependencies.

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

On Node 22+, CommonJS can use `const { ApnsClient } = require("apns-kit");`.
Older CommonJS projects can load the ESM package with `await import("apns-kit")`
inside an async function.

Create one client per set of credentials when your app starts and share it. Each client keeps its connections open
and sends many notifications over each connection at once.

### Accepted, rejected, or failed

`sendNotification` distinguishes three outcomes, as Pushy does:

| Outcome | What you get | What to do |
| --- | --- | --- |
| Accepted | Resolves with `accepted: true` | Nothing; APNs will try to deliver it. |
| Rejected | Resolves with `accepted: false` and a `rejectionReason` | Inspect status/reason: correct permanent errors, handle invalid tokens, and back off for throttling or transient server failures. |
| Failed | Rejects with a transport, cancellation, timeout, overload, or other error | Determine whether submission occurred. An incomplete reply or post-submission cancellation may mean delivery is unknown; do not blindly resend. |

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
| `maxQueuedRequests` | `0` (unbounded) | Bound acquisitions waiting for a connection; beyond it, requests fail with `OverloadError` |
| `acquireTimeoutMs` | `0` (none) | Give up waiting for a connection (including cold dials) after this long; fails with `AcquireTimeoutError` |
| `maxConcurrentStreams` | `0` (peer-only) | Client-side cap on concurrent in-flight streams per connection; a saturated connection spills to another or waits |
| `maxResponseBodySize` | `1048576` (1 MiB) | Cap the reply body read into memory; an oversized reply resets only that stream (`ResponseTooLargeError`). A non-positive value uses the default |
| `connectionTimeoutMs` | none | Give up on connection attempts after this long |
| `closeAfterIdleMs` | 60 000 | Close idle connections (they reopen on demand); `0` disables |
| `gracefulShutdownTimeoutMs` | none | How long `close()` waits for in-flight notifications |
| `trustedServerCertificates` | system roots | Custom PEM CA trust (replaces Node's default CA set); useful for mock servers, not certificate pinning |
| `hostnameVerification` | `true` | Leave on outside of tests |
| `tlsOptions` | none | Extra `tls.connect` options (`ciphers`, `minVersion`, `secureContext`, `lookup` for custom DNS…), or a function returning them for each new connection, e.g. to rotate certificates. Verification can't be disabled |
| `proxy` | none | `{ host, port, username?, password? }` HTTP CONNECT proxy |
| `socketFactory` | none | `(host, port) => Promise<Duplex>` for custom transports such as SOCKS |
| `metricsListener` | none | Hooks for sent/acknowledged/failed notifications and connection lifecycle |
| `logger` | silent | Any `{ debug, info, warn, error }` logger, e.g. `console` or pino |

### Hardening parity with the other ports

The JavaScript port matches Go/Dart/Rust on the core bounded-load and cancellation
behavior:

- **Response-memory bound:** `maxResponseBodySize` (default 1 MiB); an oversized
  reply resets only that stream (`ResponseTooLargeError`).
- **Acquisition bounds:** `maxQueuedRequests` (→ `OverloadError`) and
  `acquireTimeoutMs` (→ `AcquireTimeoutError`, covering cold dials).
- **Client-side stream cap:** `maxConcurrentStreams` (0 = rely on the peer's
  `SETTINGS_MAX_CONCURRENT_STREAMS`). A saturated connection spills to another or
  waits; waiters wake when a stream completes.
- **Caller-driven cancellation:** `sendNotification` / `sendBroadcastNotification`
  and the channel-management methods accept `{ signal }` (an `AbortSignal`).
  Cancelling before submission fails with `RequestCancelledError`
  (`deliveryUnknown: false`); cancelling a submitted request resets only that stream
  and reports `deliveryUnknown: true`. Ambiguous delivery outcomes are never
  auto-replayed.
- **Shutdown:** `close()` aborts owned setup, settles waiting acquisitions promptly,
  and awaits late connection cleanup.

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
bun test             # unit and integration tests against the mock server (Bun)
bun run test:node    # end-to-end tests under Node.js (ESM, and CommonJS via require(esm) on Node >= 22)
bun run check        # all of the above
```

## License

MIT. Pushy is © Jon Chambers, also under the MIT license; see [LICENSE](LICENSE).
