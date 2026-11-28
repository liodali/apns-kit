package apnskit

import (
	"encoding/json"
	"testing"
)

func apsOf(t *testing.T, payload string) map[string]any {
	t.Helper()
	var m map[string]any
	if err := json.Unmarshal([]byte(payload), &m); err != nil {
		t.Fatalf("invalid payload JSON: %v", err)
	}
	return m["aps"].(map[string]any)
}

func TestPayloadBuilderEmpty(t *testing.T) {
	aps := apsOf(t, NewPayloadBuilder().Build())
	if len(aps) != 0 {
		t.Fatalf("expected empty aps, got %v", aps)
	}
}

func TestPayloadBuilderAlert(t *testing.T) {
	aps := apsOf(t, NewPayloadBuilder().
		SetAlertTitle("Order shipped").
		SetAlertBody("On its way").
		SetBadgeNumber(3).
		SetSound("default").
		SetThreadID("orders").
		Build())
	alert := aps["alert"].(map[string]any)
	if alert["title"] != "Order shipped" || alert["body"] != "On its way" {
		t.Fatalf("bad alert: %v", alert)
	}
	if aps["badge"] != float64(3) || aps["sound"] != "default" || aps["thread-id"] != "orders" {
		t.Fatalf("bad aps: %v", aps)
	}
}

func TestPayloadBuilderStringAlert(t *testing.T) {
	aps := apsOf(t, NewPayloadBuilder().SetPreferStringAlerts(true).SetAlertBody("Hello").Build())
	if aps["alert"] != "Hello" {
		t.Fatalf("expected string alert, got %v", aps["alert"])
	}
}

func TestPayloadBuilderLocalized(t *testing.T) {
	aps := apsOf(t, NewPayloadBuilder().
		SetLocalizedAlertMessage("GAME_INVITE", "Alice").
		SetLocalizedAlertTitle("INVITE_TITLE", "Bob").
		Build())
	alert := aps["alert"].(map[string]any)
	if alert["loc-key"] != "GAME_INVITE" || alert["title-loc-key"] != "INVITE_TITLE" {
		t.Fatalf("bad localized alert: %v", alert)
	}
}

func TestPayloadBuilderCriticalSound(t *testing.T) {
	b, err := NewPayloadBuilder().SetCriticalAlertSound("alarm.caf", true, 0.8)
	if err != nil {
		t.Fatal(err)
	}
	sound := apsOf(t, b.Build())["sound"].(map[string]any)
	if sound["critical"] != float64(1) || sound["name"] != "alarm.caf" || sound["volume"] != 0.8 {
		t.Fatalf("bad critical sound: %v", sound)
	}
	if _, err := NewPayloadBuilder().SetCriticalAlertSound("a.caf", true, 1.5); err == nil {
		t.Fatal("expected volume range error")
	}
}

func TestPayloadBuilderFilterCriteria(t *testing.T) {
	aps := apsOf(t, NewPayloadBuilder().SetFilterCriteria("work-related").Build())
	if aps["filter-criteria"] != "work-related" {
		t.Fatalf("expected filter-criteria, got %v", aps)
	}
}

func TestPayloadBuilderFlags(t *testing.T) {
	b, _ := NewPayloadBuilder().SetRelevanceScore(0.9)
	aps := apsOf(t, b.SetContentAvailable(true).SetMutableContent(true).
		SetInterruptionLevel(TimeSensitive).SetURLArguments("a", "b").Build())
	if aps["content-available"] != float64(1) || aps["mutable-content"] != float64(1) ||
		aps["interruption-level"] != "time-sensitive" || aps["relevance-score"] != 0.9 {
		t.Fatalf("bad aps: %v", aps)
	}
}

func TestPayloadBuilderLiveActivity(t *testing.T) {
	aps := apsOf(t, NewPayloadBuilder().
		SetEvent(EventUpdate).
		SetContentState(map[string]any{"homeScore": 2}).
		SetSound("goal.caf").
		SetLocalizedAlertTitle("GOAL_TITLE", "Home").
		SetTimestamp(1700000000).
		Build())
	if _, hasSound := aps["sound"]; hasSound {
		t.Fatal("sound should move into alert for Live Activities")
	}
	if aps["event"] != "update" || aps["timestamp"] != float64(1700000000) {
		t.Fatalf("bad LA aps: %v", aps)
	}
	alert := aps["alert"].(map[string]any)
	if alert["sound"] != "goal.caf" {
		t.Fatalf("bad LA alert: %v", alert)
	}
	title := alert["title"].(map[string]any)
	if title["loc-key"] != "GOAL_TITLE" {
		t.Fatalf("expected loc-key object, got %v", title)
	}
}

func TestPayloadBuilderCustomProperty(t *testing.T) {
	b, err := NewPayloadBuilder().AddCustomProperty("orderId", 1234)
	if err != nil {
		t.Fatal(err)
	}
	var m map[string]any
	json.Unmarshal([]byte(b.Build()), &m)
	if m["orderId"] != float64(1234) {
		t.Fatalf("bad custom property: %v", m)
	}
	if _, err := NewPayloadBuilder().AddCustomProperty("aps", 1); err == nil {
		t.Fatal("expected aps key rejection")
	}
}

func TestMDMPayload(t *testing.T) {
	var m map[string]any
	json.Unmarshal([]byte(BuildMDMPayload("magic")), &m)
	if m["mdm"] != "magic" {
		t.Fatalf("bad MDM payload: %v", m)
	}
}

// M6: serialization failures must be surfaced, not silently turned into an empty
// payload (which APNs would later reject as PayloadEmpty).
func TestPayloadBuildCheckedSurfacesMarshalError(t *testing.T) {
	b := NewPayloadBuilder().SetAlertBody("hi")
	if _, err := b.AddCustomProperty("bad", make(chan int)); err != nil {
		t.Fatal(err)
	}
	if _, err := b.BuildChecked(); err == nil {
		t.Fatal("expected BuildChecked to surface the marshal error")
	}
	if got := b.Build(); got != "" {
		t.Fatalf("Build should return empty on marshal failure, got %q", got)
	}
	s, err := NewPayloadBuilder().SetAlertBody("hi").BuildChecked()
	if err != nil || s == "" {
		t.Fatalf("valid payload failed: %q %v", s, err)
	}
}
