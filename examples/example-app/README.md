# NotificationDemo — SwiftUI APNs example

A small native iOS app for the four interchangeable
[`servers-notification-apns/`](../servers-notification-apns/) backends. Includes a
SwiftUI control screen, APNs device registration, local Live Activity start,
activity-token registration, and a WidgetKit Lock Screen / Dynamic Island UI.

**Manual validation:** the maintainer reports the app working with **Go,
JavaScript, and Dart**. Rust app/device validation remains pending. Device/iOS
versions and individual tested flows have not yet been recorded here; this is not
proof of every foreground/background or failure scenario.


> This app folder is currently gitignored. The implementation and this README
> exist locally; tracking/distribution requires a narrow ignore-rule exception.

## Layout

```text
example-app/
├── NotificationDemo.xcodeproj/          # app + widget extension targets
├── NotificationDemo/
│   ├── NotificationDemoApp.swift        # app entry point and delegate wiring
│   ├── ContentView.swift                # backend, registration, activity controls, log
│   ├── AppModel.swift                   # state, token registration, lifecycle
│   ├── BackendClient.swift              # shared HTTP contract client
│   ├── AppDelegate.swift                # APNs registration callbacks
│   ├── DeliveryActivityAttributes.swift # shared attributes/content state
│   └── NotificationDemo.entitlements
└── LiveActivityWidget/
    └── LiveActivityWidget.swift         # Lock Screen + Dynamic Island layouts
```

## Run with a backend

1. Start a backend using its [run instructions](../servers-notification-apns/README.md).
   Use real APNs mode for device delivery; mock mode only validates server wiring.
2. Open `NotificationDemo.xcodeproj` in Xcode. Select your development team, app
   bundle ID, and a physical device; configure provisioning and Push Notifications.
   The project targets iOS 16.2+. Dynamic Island requires supported hardware.
3. Set the backend's `APNS_TOPIC` to the main app bundle ID, not the widget's bundle
   ID. Match sandbox/production to the signed app's APNs entitlement. Keep signing
   keys, key ID, and team ID on the server—not in the app.
4. In the app, enter a reachable backend URL and its demo secret, then tap **Check
   health**. A physical device must use the Mac's reachable LAN address, not
   `localhost`. The current app has a development LAN URL as its default; replace it.
5. Request notification permission and wait for APNs registration. Device-token
   callbacks automatically attempt backend registration; **Register device** also
   lets you repeat it after switching backends or restarting a server.
6. Tap **Send alert**. Then **Start activity**, wait for the log confirming activity
   token registration, and try **Update (0.5)** / **End activity**.

A simulator build can check compilation/layout, but does not replace signed-device
APNs acceptance testing:

```sh
xcodebuild -project NotificationDemo.xcodeproj -scheme NotificationDemo \
  -destination 'generic/platform=iOS Simulator' build CODE_SIGNING_ALLOWED=NO
```

## Validation caveats and next work

- **Local versus remote:** Update changes the activity locally before sending an
  APNs update. End also ends it locally after attempting APNs. Visible changes alone
  cannot prove remote delivery. Send remote-only update/end requests from outside
  the app while it is backgrounded/locked and record the results separately.
- **Server switching:** registration IDs are server-local and expire. Re-register
  the device and end/restart the activity when switching backends; automatic
  invalidation/rebinding of all app state is not implemented.
- **Lifecycle:** activity tokens are observed, but old registration cleanup,
  externally ended activities, and restoration after app relaunch need hardening.
- **Notifications:** the delegate handles APNs registration, not foreground-banner
  presentation or notification taps. Those flows remain acceptance/implementation work.
- **Development security:** the app persists the demo secret in UserDefaults, and
  the Debug networking configuration permits local HTTP. This is not a production
  credential-storage/networking design; use HTTPS and appropriate secret storage
  before adapting it outside a trusted local demo.
- **Remaining validation:** Rust app testing, device/iOS/backend versions,
  screenshots, permission-denied and disabled-activity cases, and real remote-only
  activity delivery. Push-to-start and broadcast/channel flows are later milestones.

See the [examples guide](../README.md) for the shared contract and acceptance checklist.
