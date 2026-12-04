# apnskit (Go)

Go port of [apns-kit](../README.md). Implements the [conformance spec](../spec/PROTOCOL.md) with full feature
parity: HTTP/2 provider client, token + certificate auth, Live Activities, broadcast push, channel management, and a
validating mock APNs server.

Built on `net/http` + `golang.org/x/net/http2` (multiplexed connections), `crypto/ecdsa` + `crypto/x509`
(ES256 P-256 tokens, PKCS#8 / PEM credentials).

## Usage

```go
key, _ := apnskit.LoadSigningKeyPKCS8File("AuthKey_ABC.p8", "TEAMID", "KEYID")
client, _ := apnskit.NewClient(apnskit.ClientOptions{
    Host:       apnskit.DevelopmentAPNSHost,
    SigningKey: key,
})
defer client.Close()

payload := apnskit.NewPayloadBuilder().SetAlertBody("Hello").Build()
resp, err := client.SendNotification(ctx, &apnskit.Notification{
    Token: deviceToken, Topic: "com.example.app",
    PushType: apnskit.PushTypeAlert, Payload: payload,
})
// resp.Accepted / resp.RejectionReason / resp.TokenInvalidationTimestamp
```

Live Activities, broadcasts and channels:

```go
laPayload, _ := apnskit.NewLiveActivityPayloadBuilder().
    SetEvent(apnskit.EventUpdate).
    SetContentState(map[string]any{"homeScore": 2}).Build()
la, _ := apnskit.NewLiveActivityNotification(token, "com.example.app", laPayload, apnskit.ConservePower)
client.SendNotification(ctx, la.ToNotification())

client.SendBroadcastNotification(ctx, &apnskit.BroadcastNotification{
    BundleID: "com.example.app", ChannelID: channelID, Payload: laPayload,
})

cm, _ := apnskit.NewChannelManagementClient(opts)
cm.CreateChannel(ctx, "com.example.app", apnskit.NoMessageStored, "")
```

## Layout

`apns.go` (types/headers), `payload.go`, `liveactivity.go`, `auth.go`, `connection.go`, `pool.go`, `client.go`,
`channel.go`, `mockserver.go`, `errors.go`, `logger.go`.

## Tests

```sh
go test ./...
```

71 tests cover the payload builders (incl. `filter-criteria`), Live Activity validation, ES256 sign/verify with DER
interop, the token provider, and end-to-end sends against the mock server (accept/reject, `Unregistered` timestamps,
oversized payloads, multiplexing, certificate auth, broadcasts, channel CRUD). Test certificates are in `testdata/`.
