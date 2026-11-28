package apnskit

import (
	"context"
	"crypto/tls"
	"errors"
	"net"
	"os"
	"strconv"
	"strings"
	"sync"
	"testing"
	"time"
)

const testTopic = "com.example.app"

var testDeviceToken = strings.Repeat("a", 64)
var unregisteredToken = strings.Repeat("b", 64)

type testEnv struct {
	server *MockServer
	addr   string
	host   string
	port   int
	key    *SigningKey
	caPEM  []byte
}

func newTestEnv(t *testing.T, requestClientCert bool, channels []MockBroadcastChannel) *testEnv {
	t.Helper()
	cert, err := tls.LoadX509KeyPair("testdata/server.pem", "testdata/server.key")
	if err != nil {
		t.Fatal(err)
	}
	caPEM, _ := os.ReadFile("testdata/ca.pem")
	key, err := LoadSigningKeyPKCS8File("testdata/AuthKey_TESTKEY123.p8", "TEAMID1234", "TESTKEY123")
	if err != nil {
		t.Fatal(err)
	}
	server := NewMockServer(MockServerOptions{
		ServerCertificate:        cert,
		RequestClientCertificate: requestClientCert,
		DeviceTokensByTopic:      map[string][]string{testTopic: {testDeviceToken}},
		ExpirationTimestampsByDeviceToken: map[string]time.Time{
			unregisteredToken: time.UnixMilli(1700000000000),
		},
		VerificationKeys: []MockVerificationKey{
			{Key: VerificationKeyFromSigningKey(key), Topics: []string{testTopic}},
		},
		BroadcastChannels: channels,
	})
	addr, err := server.Start()
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(server.Close)
	host, portStr, _ := net.SplitHostPort(addr)
	port, _ := strconv.Atoi(portStr)
	return &testEnv{server: server, addr: addr, host: host, port: port, key: key, caPEM: caPEM}
}

func (e *testEnv) clientOpts() ClientOptions {
	return ClientOptions{
		Host:                      e.host,
		Port:                      e.port,
		SigningKey:                e.key,
		TrustedServerCertificates: [][]byte{e.caPEM},
		CloseAfterIdle:            -1,
	}
}

func TestClientAccepts(t *testing.T) {
	env := newTestEnv(t, false, nil)
	c, err := NewClient(env.clientOpts())
	if err != nil {
		t.Fatal(err)
	}
	defer c.Close()
	resp, err := c.SendNotification(context.Background(), &Notification{
		Token: testDeviceToken, Topic: testTopic, PushType: PushTypeAlert,
		Payload: NewPayloadBuilder().SetAlertBody("Hello").Build(),
	})
	if err != nil {
		t.Fatal(err)
	}
	if !resp.Accepted || resp.StatusCode != 200 || resp.ApnsID == "" {
		t.Fatalf("expected accepted, got %+v", resp)
	}
}

func TestClientEchoesApnsID(t *testing.T) {
	env := newTestEnv(t, false, nil)
	c, _ := NewClient(env.clientOpts())
	defer c.Close()
	id := "123e4567-e89b-12d3-a456-4266554400a0"
	resp, err := c.SendNotification(context.Background(), &Notification{
		Token: testDeviceToken, Topic: testTopic, Payload: "{}", ApnsID: id,
	})
	if err != nil {
		t.Fatal(err)
	}
	if resp.ApnsID != id {
		t.Fatalf("expected echoed apns-id, got %s", resp.ApnsID)
	}
}

func TestClientRejections(t *testing.T) {
	env := newTestEnv(t, false, nil)
	c, _ := NewClient(env.clientOpts())
	defer c.Close()

	resp, err := c.SendNotification(context.Background(), &Notification{
		Token: strings.Repeat("c", 64), Topic: testTopic, Payload: "{}",
	})
	if err != nil {
		t.Fatal(err)
	}
	if resp.Accepted || resp.RejectionReason != "DeviceTokenNotForTopic" {
		t.Fatalf("expected DeviceTokenNotForTopic, got %+v", resp)
	}

	resp, _ = c.SendNotification(context.Background(), &Notification{
		Token: "not-a-token", Topic: testTopic, Payload: "{}",
	})
	if resp.RejectionReason != "BadDeviceToken" {
		t.Fatalf("expected BadDeviceToken, got %+v", resp)
	}
}

func TestClientUnregisteredTimestamp(t *testing.T) {
	env := newTestEnv(t, false, nil)
	c, _ := NewClient(env.clientOpts())
	defer c.Close()
	resp, err := c.SendNotification(context.Background(), &Notification{
		Token: unregisteredToken, Topic: testTopic, Payload: "{}",
	})
	if err != nil {
		t.Fatal(err)
	}
	if resp.RejectionReason != "Unregistered" || resp.StatusCode != 410 {
		t.Fatalf("expected Unregistered, got %+v", resp)
	}
	if resp.TokenInvalidationTimestamp == nil || resp.TokenInvalidationTimestamp.UnixMilli() != 1700000000000 {
		t.Fatalf("bad invalidation timestamp: %v", resp.TokenInvalidationTimestamp)
	}
}

func TestClientPayloadTooLarge(t *testing.T) {
	env := newTestEnv(t, false, nil)
	c, _ := NewClient(env.clientOpts())
	defer c.Close()
	b, _ := NewPayloadBuilder().AddCustomProperty("blob", strings.Repeat("x", 5000))
	resp, err := c.SendNotification(context.Background(), &Notification{
		Token: testDeviceToken, Topic: testTopic, Payload: b.Build(),
	})
	if err != nil {
		t.Fatal(err)
	}
	if resp.RejectionReason != "PayloadTooLarge" || resp.StatusCode != 413 {
		t.Fatalf("expected PayloadTooLarge, got %+v", resp)
	}
}

func TestClientLiveActivity(t *testing.T) {
	env := newTestEnv(t, false, nil)
	c, _ := NewClient(env.clientOpts())
	defer c.Close()
	payload, _ := NewLiveActivityPayloadBuilder().SetEvent(EventUpdate).
		SetContentState(map[string]any{"homeScore": 2}).Build()
	la, _ := NewLiveActivityNotification(testDeviceToken, testTopic, payload, ConservePower)
	resp, err := c.SendNotification(context.Background(), la.ToNotification())
	if err != nil {
		t.Fatal(err)
	}
	if !resp.Accepted {
		t.Fatalf("expected accepted Live Activity, got %+v", resp)
	}
}

func TestClientMultiplexing(t *testing.T) {
	env := newTestEnv(t, false, nil)
	opts := env.clientOpts()
	opts.ConcurrentConnections = 2
	c, _ := NewClient(opts)
	defer c.Close()
	var wg sync.WaitGroup
	results := make(chan bool, 25)
	for i := 0; i < 25; i++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			resp, err := c.SendNotification(context.Background(), &Notification{
				Token: testDeviceToken, Topic: testTopic, Payload: "{}",
			})
			results <- err == nil && resp.Accepted
		}()
	}
	wg.Wait()
	close(results)
	for ok := range results {
		if !ok {
			t.Fatal("a multiplexed notification failed")
		}
	}
}

func TestClientClosed(t *testing.T) {
	env := newTestEnv(t, false, nil)
	c, _ := NewClient(env.clientOpts())
	c.Close()
	_, err := c.SendNotification(context.Background(), &Notification{
		Token: testDeviceToken, Topic: testTopic, Payload: "{}",
	})
	if !errors.Is(err, ErrClientClosed) {
		t.Fatalf("expected ErrClientClosed, got %v", err)
	}
}

func TestClientCertificateAuth(t *testing.T) {
	env := newTestEnv(t, true, nil)
	certPEM, _ := os.ReadFile("testdata/client.pem")
	keyPEM, _ := os.ReadFile("testdata/client.key")
	opts := env.clientOpts()
	opts.SigningKey = nil
	opts.ClientCredentials = &ClientCredentials{CertificatePEM: certPEM, PrivateKeyPEM: keyPEM}
	c, err := NewClient(opts)
	if err != nil {
		t.Fatal(err)
	}
	defer c.Close()
	resp, err := c.SendNotification(context.Background(), &Notification{
		Token: testDeviceToken, Topic: testTopic, Payload: "{}",
	})
	if err != nil {
		t.Fatal(err)
	}
	if !resp.Accepted {
		t.Fatalf("expected accepted with client cert, got %+v", resp)
	}
}

func TestClientBroadcast(t *testing.T) {
	channelID := "YWJjZGVmZ2hpamtsbW5vcA=="
	env := newTestEnv(t, false, []MockBroadcastChannel{
		{BundleID: testTopic, ChannelID: channelID, MessageStoragePolicy: NoMessageStored},
	})
	c, _ := NewClient(env.clientOpts())
	defer c.Close()
	payload, _ := NewLiveActivityPayloadBuilder().SetEvent(EventUpdate).
		SetContentState(map[string]any{"homeScore": 2}).Build()

	resp, err := c.SendBroadcastNotification(context.Background(), &BroadcastNotification{
		BundleID: testTopic, ChannelID: channelID, Payload: payload,
	})
	if err != nil {
		t.Fatal(err)
	}
	if !resp.Accepted || resp.ApnsUniqueID == "" {
		t.Fatalf("expected accepted broadcast, got %+v", resp)
	}

	resp, _ = c.SendBroadcastNotification(context.Background(), &BroadcastNotification{
		BundleID: testTopic, ChannelID: "dW5rbm93bg==", Payload: "{}",
	})
	if resp.RejectionReason != "ChannelNotRegistered" {
		t.Fatalf("expected ChannelNotRegistered, got %+v", resp)
	}

	resp, _ = c.SendBroadcastNotification(context.Background(), &BroadcastNotification{
		BundleID: testTopic, ChannelID: channelID, Payload: "{}",
		Expiration: ExpirationAt(time.Now().Add(time.Hour)),
	})
	if resp.RejectionReason != "BadExpirationDate" {
		t.Fatalf("expected BadExpirationDate, got %+v", resp)
	}
}

func TestChannelManagementCRUD(t *testing.T) {
	env := newTestEnv(t, false, nil)
	cm, err := NewChannelManagementClient(env.clientOpts())
	if err != nil {
		t.Fatal(err)
	}
	defer cm.Close()
	ctx := context.Background()

	created, err := cm.CreateChannel(ctx, testTopic, NoMessageStored, "")
	if err != nil {
		t.Fatal(err)
	}
	if created.ChannelID == "" {
		t.Fatal("expected channel ID")
	}
	read, err := cm.ReadChannel(ctx, testTopic, created.ChannelID, "")
	if err != nil {
		t.Fatal(err)
	}
	if read.MessageStoragePolicy != NoMessageStored || read.PushType != "LiveActivity" {
		t.Fatalf("bad channel config: %+v", read)
	}
	list, _, err := cm.ListChannels(ctx, testTopic, "")
	if err != nil {
		t.Fatal(err)
	}
	found := false
	for _, id := range list {
		if id == created.ChannelID {
			found = true
		}
	}
	if !found {
		t.Fatal("created channel not in list")
	}
	if _, err := cm.DeleteChannel(ctx, testTopic, created.ChannelID, ""); err != nil {
		t.Fatal(err)
	}
	if _, err := cm.ReadChannel(ctx, testTopic, created.ChannelID, ""); err == nil {
		t.Fatal("expected error reading deleted channel")
	} else {
		var cme *ChannelManagementError
		if !errors.As(err, &cme) || cme.Reason != "ChannelNotRegistered" {
			t.Fatalf("expected ChannelNotRegistered, got %v", err)
		}
	}
}
