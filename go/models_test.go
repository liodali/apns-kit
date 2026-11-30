package apnskit

import (
	"context"
	"errors"
	"testing"
)

// M5: payload builders snapshot caller-owned collections so later mutation cannot
// change the payload.
func TestPayloadSnapshotsCallerData(t *testing.T) {
	custom := map[string]any{"nested": map[string]any{"x": 1}}
	b, err := NewPayloadBuilder().AddCustomProperty("data", custom)
	if err != nil {
		t.Fatal(err)
	}
	custom["nested"].(map[string]any)["x"] = 2 // mutate the original
	m := b.BuildMap()
	got := m["data"].(map[string]any)["nested"].(map[string]any)["x"]
	if got != 1 {
		t.Fatalf("payload aliased caller data: got %v, want 1", got)
	}
}

// M4: an invalid Live Activity priority is rejected at the send boundary even if
// public fields were mutated after construction.
func TestLiveActivitySendBoundaryValidation(t *testing.T) {
	env := newTestEnv(t, false, nil)
	c, err := NewClient(env.clientOpts())
	if err != nil {
		t.Fatal(err)
	}
	defer c.Close()
	_, err = c.SendNotification(context.Background(), &Notification{
		Token: testDeviceToken, Topic: testTopic + LiveActivityTopicSuffix,
		PushType: PushTypeLiveActivity, Priority: 1, // invalid for Live Activity
		Payload: NewPayloadBuilder().SetAlertBody("hi").Build(),
	})
	if err == nil {
		t.Fatal("expected invalid Live Activity priority to be rejected")
	}

	la, _ := NewLiveActivityNotification(testDeviceToken, testTopic, "{}", Immediate)
	la.Priority = 1 // mutate after construction
	if err := la.Validate(); err == nil {
		t.Fatal("expected Validate to reject the mutated priority")
	}
}

// X1: a reply body exceeding MaxResponseBodySize is rejected.
func TestResponseBodySizeLimit(t *testing.T) {
	env := newTestEnv(t, false, nil)
	opts := env.clientOpts()
	opts.MaxResponseBodySize = 5
	c, err := NewClient(opts)
	if err != nil {
		t.Fatal(err)
	}
	defer c.Close()
	_, err = c.SendNotification(context.Background(), &Notification{
		Token: unregisteredToken, Topic: testTopic, PushType: PushTypeAlert,
		Payload: NewPayloadBuilder().SetAlertBody("hi").Build(),
	})
	if !errors.Is(err, ErrResponseTooLarge) {
		t.Fatalf("expected ErrResponseTooLarge, got %v", err)
	}
}