package apnskit

import (
	"strings"
	"testing"
	"time"
)

func startBuilder() *LiveActivityPayloadBuilder {
	return NewLiveActivityPayloadBuilder().
		SetEvent(EventStart).
		SetAttributesType("MatchAttributes").
		SetAttributes(map[string]any{"homeTeam": "Home"}).
		SetContentState(map[string]any{"homeScore": 0}).
		SetAlertTitle(Literal("Kick-off"))
}

func TestLiveActivityRequiresEvent(t *testing.T) {
	if _, err := NewLiveActivityPayloadBuilder().Build(); err == nil {
		t.Fatal("expected event requirement")
	}
}

func TestLiveActivityStartRequirements(t *testing.T) {
	if _, err := NewLiveActivityPayloadBuilder().SetEvent(EventStart).Build(); err == nil {
		t.Fatal("expected start requirements")
	}
	payload, err := startBuilder().Build()
	if err != nil {
		t.Fatal(err)
	}
	aps := apsOf(t, payload)
	if aps["event"] != "start" || aps["attributes-type"] != "MatchAttributes" {
		t.Fatalf("bad start aps: %v", aps)
	}
}

func TestLiveActivityUpdateRequiresContentState(t *testing.T) {
	if _, err := NewLiveActivityPayloadBuilder().SetEvent(EventUpdate).Build(); err == nil {
		t.Fatal("expected content-state requirement")
	}
	if _, err := NewLiveActivityPayloadBuilder().SetEvent(EventUpdate).
		SetContentState(map[string]any{}).SetAttributesType("X").Build(); err == nil {
		t.Fatal("expected attributes-on-update rejection")
	}
	if _, err := NewLiveActivityPayloadBuilder().SetEvent(EventUpdate).
		SetContentState(map[string]any{}).SetInputPushToken(true).Build(); err == nil {
		t.Fatal("expected input-push-token-on-update rejection")
	}
}

func TestLiveActivityDismissalDateOnlyOnEnd(t *testing.T) {
	if _, err := NewLiveActivityPayloadBuilder().SetEvent(EventUpdate).
		SetContentState(map[string]any{}).SetDismissalDate(time.Now()).Build(); err == nil {
		t.Fatal("expected dismissal-date-on-update rejection")
	}
	payload, err := NewLiveActivityPayloadBuilder().SetEvent(EventEnd).
		SetContentState(map[string]any{"homeScore": 3}).
		SetDismissalDate(time.Unix(1700003600, 0)).Build()
	if err != nil {
		t.Fatal(err)
	}
	aps := apsOf(t, payload)
	if aps["event"] != "end" || aps["dismissal-date"] != float64(1700003600) {
		t.Fatalf("bad end aps: %v", aps)
	}
}

func TestLiveActivityInputMutuallyExclusive(t *testing.T) {
	if _, err := startBuilder().SetInputPushToken(true).SetInputPushChannel("abc").Build(); err == nil {
		t.Fatal("expected mutual exclusion")
	}
	p1, _ := startBuilder().SetInputPushToken(true).Build()
	if apsOf(t, p1)["input-push-token"] != float64(1) {
		t.Fatal("expected input-push-token")
	}
	p2, _ := startBuilder().SetInputPushChannel("abc").Build()
	if apsOf(t, p2)["input-push-channel"] != "abc" {
		t.Fatal("expected input-push-channel")
	}
}

func TestLiveActivityLocalizedAlert(t *testing.T) {
	payload, err := NewLiveActivityPayloadBuilder().SetEvent(EventUpdate).
		SetContentState(map[string]any{"homeScore": 2}).
		SetAlertTitle(Localized("GOAL_%@", "Home")).
		SetAlertBody(Literal("2 – 1")).
		SetAlertSound("goal.caf").Build()
	if err != nil {
		t.Fatal(err)
	}
	alert := apsOf(t, payload)["alert"].(map[string]any)
	title := alert["title"].(map[string]any)
	if title["loc-key"] != "GOAL_%@" || alert["body"] != "2 – 1" || alert["sound"] != "goal.caf" {
		t.Fatalf("bad alert: %v", alert)
	}
}

func TestLiveActivityNotificationTopicAndPriority(t *testing.T) {
	n, err := NewLiveActivityNotification(strings.Repeat("a", 64), "com.example.app", "{}", ConservePower)
	if err != nil {
		t.Fatal(err)
	}
	if n.Topic != "com.example.app.push-type.liveactivity" {
		t.Fatalf("bad topic: %s", n.Topic)
	}
	if n.ToNotification().PushType != PushTypeLiveActivity {
		t.Fatal("bad push type")
	}
	if _, err := NewLiveActivityNotification("t", "com.example.app", "{}", DoNotAwaken); err == nil {
		t.Fatal("expected priority rejection")
	}
}

func TestLiveActivityTopicNoDoubleSuffix(t *testing.T) {
	if LiveActivityTopic("com.example.app.push-type.liveactivity") != "com.example.app.push-type.liveactivity" {
		t.Fatal("double suffix")
	}
}

func TestBroadcastHeaders(t *testing.T) {
	h, err := buildBroadcastHeaders(&BroadcastNotification{BundleID: "com.example.app", ChannelID: "abc", Payload: "{}"})
	if err != nil {
		t.Fatal(err)
	}
	if h[":path"] != "/4/broadcasts/apps/com.example.app" || h["apns-expiration"] != "0" || h["apns-priority"] != "10" {
		t.Fatalf("bad broadcast headers: %v", h)
	}
	if _, err := buildBroadcastHeaders(&BroadcastNotification{BundleID: "a/b", ChannelID: "c"}); err == nil {
		t.Fatal("expected invalid bundle ID")
	}
	if _, err := buildBroadcastHeaders(&BroadcastNotification{BundleID: "com.example.app", ChannelID: ""}); err == nil {
		t.Fatal("expected empty channel ID")
	}
}
