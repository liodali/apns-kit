// Command channel-management creates, reads, lists and deletes a broadcast
// channel (iOS 18+). Channel management uses its own APNs hosts (ports 2195/2196).
//
//	APNS_KEY_PATH=./AuthKey_ABC.p8 APNS_KEY_ID=ABC123DEFG APNS_TEAM_ID=TEAMID1234 \
//	APNS_TOPIC=com.example.app go run ./examples/channel-management
//
// Set APNS_PRODUCTION=1 for the production management host.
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
	host := apnskit.DevelopmentChannelManagementHost
	if os.Getenv("APNS_PRODUCTION") != "" {
		host = apnskit.ProductionChannelManagementHost
	}
	bundleID := env("APNS_TOPIC")

	key, err := apnskit.LoadSigningKeyPKCS8File(env("APNS_KEY_PATH"), env("APNS_TEAM_ID"), env("APNS_KEY_ID"))
	if err != nil {
		fmt.Fprintln(os.Stderr, "load signing key:", err)
		os.Exit(1)
	}
	cm, err := apnskit.NewChannelManagementClient(apnskit.ClientOptions{
		Host: host, SigningKey: key, ConnectionTimeout: 10 * time.Second,
	})
	if err != nil {
		fmt.Fprintln(os.Stderr, "create client:", err)
		os.Exit(1)
	}
	defer cm.Close()

	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()

	created, err := cm.CreateChannel(ctx, bundleID, apnskit.NoMessageStored, "")
	if err != nil {
		fmt.Fprintln(os.Stderr, "create channel:", err)
		os.Exit(1)
	}
	fmt.Printf("Created channel %s\n", created.ChannelID)

	config, err := cm.ReadChannel(ctx, bundleID, created.ChannelID, "")
	if err != nil {
		fmt.Fprintln(os.Stderr, "read channel:", err)
		os.Exit(1)
	}
	fmt.Printf("Read channel: push-type=%s storage-policy=%d\n", config.PushType, config.MessageStoragePolicy)

	channels, _, err := cm.ListChannels(ctx, bundleID, "")
	if err != nil {
		fmt.Fprintln(os.Stderr, "list channels:", err)
		os.Exit(1)
	}
	fmt.Printf("App has %d channel(s)\n", len(channels))

	if _, err := cm.DeleteChannel(ctx, bundleID, created.ChannelID, ""); err != nil {
		fmt.Fprintln(os.Stderr, "delete channel:", err)
		os.Exit(1)
	}
	fmt.Println("Deleted channel")
}
