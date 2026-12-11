// Command live-activity updates (or ends) a Live Activity, or broadcasts an
// update to a channel, with token-based auth.
//
//	APNS_KEY_PATH=./AuthKey_ABC.p8 APNS_KEY_ID=ABC123DEFG APNS_TEAM_ID=TEAMID1234 \
//	APNS_TOPIC=com.example.app DEVICE_TOKEN=<activity hex token> go run ./examples/live-activity
//
// Set CHANNEL_ID=<base64 channel ID> to broadcast to a channel instead of a
// single token (iOS 18+), END=1 to end the activity, and APNS_PRODUCTION=1 for
// the production gateway. The content state must match your app's
// ActivityAttributes.ContentState; this one is an example.
package main

import (
	"context"
	"fmt"
	"os"
	"time"

	apnskit "github.com/liodali/apns-kit/go"
)

func env(name string) string {
	v := os.Getenv(name)
	if v == "" {
		fmt.Fprintf(os.Stderr, "missing environment variable %s\n", name)
		os.Exit(1)
	}
	return v
}

func main() {
	host := apnskit.DevelopmentAPNSHost
	if os.Getenv("APNS_PRODUCTION") != "" {
		host = apnskit.ProductionAPNSHost
	}
	bundleID := env("APNS_TOPIC")
	ending := os.Getenv("END") != ""

	state := map[string]any{"status": "On its way", "progress": 0.5}
	if ending {
		state = map[string]any{"status": "Delivered", "progress": 1.0}
	}
	event := apnskit.EventUpdate
	if ending {
		event = apnskit.EventEnd
	}

	builder := apnskit.NewLiveActivityPayloadBuilder().
		SetEvent(event).
		SetContentState(state).
		SetAlertTitle(apnskit.Literal("apns-kit")).
		SetAlertBody(apnskit.Literal(state["status"].(string))).
		SetAlertSound("default")
	if ending {
		builder = builder.SetDismissalDate(time.Now().Add(time.Hour))
	} else {
		builder = builder.SetStaleDate(time.Now().Add(15 * time.Minute))
	}
	payload, err := builder.Build()
	if err != nil {
		fmt.Fprintln(os.Stderr, "build payload:", err)
		os.Exit(1)
	}

	key, err := apnskit.LoadSigningKeyPKCS8File(env("APNS_KEY_PATH"), env("APNS_TEAM_ID"), env("APNS_KEY_ID"))
	if err != nil {
		fmt.Fprintln(os.Stderr, "load signing key:", err)
		os.Exit(1)
	}
	client, err := apnskit.NewClient(apnskit.ClientOptions{Host: host, SigningKey: key, ConnectionTimeout: 10 * time.Second})
	if err != nil {
		fmt.Fprintln(os.Stderr, "create client:", err)
		os.Exit(1)
	}
	defer client.Close()

	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()

	if channelID := os.Getenv("CHANNEL_ID"); channelID != "" {
		resp, err := client.SendBroadcastNotification(ctx, &apnskit.BroadcastNotification{
			BundleID: bundleID, ChannelID: channelID, Payload: payload,
		})
		if err != nil {
			fmt.Fprintln(os.Stderr, "broadcast failed:", err)
			os.Exit(1)
		}
		fmt.Println(boolResult(resp.Accepted, resp.RejectionReason))
		return
	}

	la, err := apnskit.NewLiveActivityNotification(env("DEVICE_TOKEN"), bundleID, payload, apnskit.ConservePower)
	if err != nil {
		fmt.Fprintln(os.Stderr, "build notification:", err)
		os.Exit(1)
	}
	resp, err := client.SendNotification(ctx, la.ToNotification())
	if err != nil {
		fmt.Fprintln(os.Stderr, "send failed:", err)
		os.Exit(1)
	}
	fmt.Println(boolResult(resp.Accepted, resp.RejectionReason))
}

func boolResult(accepted bool, reason string) string {
	if accepted {
		return "Accepted"
	}
	return "Rejected: " + reason
}
