// Command send-notification sends one alert notification with token-based auth.
//
//	APNS_KEY_PATH=./AuthKey_ABC123DEFG.p8 APNS_KEY_ID=ABC123DEFG APNS_TEAM_ID=TEAMID1234 \
//	APNS_TOPIC=com.example.app DEVICE_TOKEN=<hex token> go run ./examples/send-notification
//
// Set APNS_PRODUCTION=1 to use the production gateway. The .p8 is a real secret:
// keep it out of version control (see the repository .gitignore).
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

	key, err := apnskit.LoadSigningKeyPKCS8File(env("APNS_KEY_PATH"), env("APNS_TEAM_ID"), env("APNS_KEY_ID"))
	if err != nil {
		fmt.Fprintln(os.Stderr, "load signing key:", err)
		os.Exit(1)
	}
	client, err := apnskit.NewClient(apnskit.ClientOptions{
		Host:              host,
		SigningKey:        key,
		ConnectionTimeout: 10 * time.Second,
	})
	if err != nil {
		fmt.Fprintln(os.Stderr, "create client:", err)
		os.Exit(1)
	}
	defer client.Close()

	payload := apnskit.NewPayloadBuilder().
		SetAlertTitle("apns-kit").
		SetAlertBody("Hello from Go!").
		SetSound("default").
		Build()

	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()

	resp, err := client.SendNotification(ctx, &apnskit.Notification{
		Token:    env("DEVICE_TOKEN"),
		Topic:    env("APNS_TOPIC"),
		PushType: apnskit.PushTypeAlert,
		Payload:  payload,
	})
	if err != nil {
		fmt.Fprintln(os.Stderr, "send failed:", err)
		os.Exit(1)
	}
	if resp.Accepted {
		fmt.Printf("Accepted (apns-id %s)\n", resp.ApnsID)
	} else {
		fmt.Printf("Rejected: %s\n", resp.RejectionReason)
		if resp.TokenInvalidationTimestamp != nil {
			fmt.Printf("Token invalid since %s\n", resp.TokenInvalidationTimestamp.Format(time.RFC3339))
		}
	}
}
