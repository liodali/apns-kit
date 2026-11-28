package apnskit

import (
	"context"
	"sync/atomic"
	"testing"
	"time"
)

type recordingMetrics struct {
	NoopMetrics
	added   int32
	removed int32
}

func (m *recordingMetrics) ConnectionAdded()   { atomic.AddInt32(&m.added, 1) }
func (m *recordingMetrics) ConnectionRemoved() { atomic.AddInt32(&m.removed, 1) }

// G3: an encrypted-key passphrase must be rejected explicitly, not silently
// ignored (which previously implied encrypted-key support).
func TestEncryptedKeyPassphraseRejected(t *testing.T) {
	env := newTestEnv(t, false, nil)
	opts := env.clientOpts()
	opts.SigningKey = nil
	opts.ClientCredentials = &ClientCredentials{
		CertificatePEM: []byte("unused"),
		PrivateKeyPEM:  []byte("unused"),
		Passphrase:     "secret",
	}
	if _, err := NewClient(opts); err == nil {
		t.Fatal("expected a non-empty passphrase to be rejected")
	}
}

// G4: every connection addition is balanced by exactly one removal, including
// the shutdown path.
func TestConnectionLifecycleMetricsBalanced(t *testing.T) {
	env := newTestEnv(t, false, nil)
	m := &recordingMetrics{}
	opts := env.clientOpts()
	opts.Metrics = m
	c, err := NewClient(opts)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := c.SendNotification(context.Background(), &Notification{
		Token: testDeviceToken, Topic: testTopic, PushType: PushTypeAlert,
		Payload: NewPayloadBuilder().SetAlertBody("hi").Build(),
	}); err != nil {
		t.Fatal(err)
	}
	c.Close()

	deadline := time.Now().Add(2 * time.Second)
	for time.Now().Before(deadline) && atomic.LoadInt32(&m.removed) < 1 {
		time.Sleep(5 * time.Millisecond)
	}
	if got := atomic.LoadInt32(&m.added); got != 1 {
		t.Fatalf("expected 1 connection added, got %d", got)
	}
	if got := atomic.LoadInt32(&m.removed); got != 1 {
		t.Fatalf("expected 1 connection removed, got %d (G4)", got)
	}
}