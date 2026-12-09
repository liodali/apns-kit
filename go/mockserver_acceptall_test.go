package apnskit

import (
	"context"
	"crypto/tls"
	"net"
	"os"
	"strconv"
	"strings"
	"testing"
)

// AcceptAll is an additive demo/benchmark option: it accepts any well-formed
// notification without token-registration or provider-token validation, while
// keeping structural checks. It defaults to false (strict validation).
func TestMockServerAcceptAll(t *testing.T) {
	cert, err := tls.LoadX509KeyPair("testdata/server.pem", "testdata/server.key")
	if err != nil {
		t.Fatal(err)
	}
	caPEM, _ := os.ReadFile("testdata/ca.pem")
	key, err := LoadSigningKeyPKCS8File("testdata/AuthKey_TESTKEY123.p8", "TEAMID1234", "TESTKEY123")
	if err != nil {
		t.Fatal(err)
	}
	start := func(opts MockServerOptions) (*Client, func()) {
		opts.ServerCertificate = cert
		server := NewMockServer(opts)
		addr, err := server.Start()
		if err != nil {
			t.Fatal(err)
		}
		host, portStr, _ := net.SplitHostPort(addr)
		port, _ := strconv.Atoi(portStr)
		c, err := NewClient(ClientOptions{
			Host: host, Port: port, SigningKey: key,
			TrustedServerCertificates: [][]byte{caPEM}, CloseAfterIdle: -1,
		})
		if err != nil {
			t.Fatal(err)
		}
		return c, func() { c.Close(); server.Close() }
	}

	arbitrary := strings.Repeat("f", 64)
	payload := `{"aps":{"alert":"hi"}}`

	t.Run("accepts an unregistered token", func(t *testing.T) {
		c, cleanup := start(MockServerOptions{AcceptAll: true})
		defer cleanup()
		resp, err := c.SendNotification(context.Background(), NewSimpleNotification(arbitrary, testTopic, payload))
		if err != nil {
			t.Fatal(err)
		}
		if !resp.Accepted {
			t.Fatalf("AcceptAll should accept arbitrary token, got %q", resp.RejectionReason)
		}
	})

	t.Run("still rejects an empty payload", func(t *testing.T) {
		c, cleanup := start(MockServerOptions{AcceptAll: true})
		defer cleanup()
		resp, err := c.SendNotification(context.Background(), NewSimpleNotification(arbitrary, testTopic, ""))
		if err != nil {
			t.Fatal(err)
		}
		if resp.Accepted || resp.RejectionReason != "PayloadEmpty" {
			t.Fatalf("AcceptAll must keep structural checks, got accepted=%v reason=%q", resp.Accepted, resp.RejectionReason)
		}
	})

	t.Run("defaults to strict validation", func(t *testing.T) {
		c, cleanup := start(MockServerOptions{}) // AcceptAll defaults false
		defer cleanup()
		resp, err := c.SendNotification(context.Background(), NewSimpleNotification(arbitrary, testTopic, payload))
		if err != nil {
			t.Fatal(err)
		}
		if resp.Accepted {
			t.Fatal("default mock must reject an unregistered token")
		}
	})
}
