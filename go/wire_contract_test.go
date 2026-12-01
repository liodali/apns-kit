package apnskit

import (
	"encoding/json"
	"os"
	"testing"
)

// wireContract is the shared cross-language contract (spec/wire-contract.json).
// Asserting Go's wire output against it catches divergence from the other ports
// even when Go's own mock agrees with Go (endpoint review recommendation 4).
type wireContract struct {
	PushTypeValues          []string `json:"pushTypeValues"`
	PriorityValues          []int    `json:"priorityValues"`
	ExpirationDeliverOnce   string   `json:"expirationDeliverOnce"`
	LiveActivityTopicSuffix string   `json:"liveActivityTopicSuffix"`
	PayloadFacts            struct {
		Badge            int    `json:"badge"`
		Sound            string `json:"sound"`
		ContentAvailable int    `json:"contentAvailable"`
		MutableContent   int    `json:"mutableContent"`
		CustomKey        string `json:"customKey"`
		CustomValue      string `json:"customValue"`
	} `json:"payloadFacts"`
	ErrorResponses []struct {
		Status int    `json:"status"`
		Reason string `json:"reason"`
		Retry  string `json:"retry"`
	} `json:"errorResponses"`
}

func loadWireContract(t *testing.T) wireContract {
	t.Helper()
	data, err := os.ReadFile("../spec/wire-contract.json")
	if err != nil {
		t.Fatal(err)
	}
	var c wireContract
	if err := json.Unmarshal(data, &c); err != nil {
		t.Fatal(err)
	}
	return c
}

func TestWireContract(t *testing.T) {
	c := loadWireContract(t)

	// Push-type header values must match the shared set exactly.
	goTypes := []PushType{
		PushTypeAccessory, PushTypeAlert, PushTypeBackground, PushTypeComplication,
		PushTypeControls, PushTypeFileProvider, PushTypeLiveActivity, PushTypeLocation,
		PushTypeMDM, PushTypePushToTalk, PushTypeVoIP, PushTypeWidgets,
	}
	got := map[string]bool{}
	for _, pt := range goTypes {
		got[string(pt)] = true
	}
	if len(got) != len(c.PushTypeValues) {
		t.Fatalf("push-type count = %d, want %d", len(got), len(c.PushTypeValues))
	}
	for _, v := range c.PushTypeValues {
		if !got[v] {
			t.Errorf("push-type %q missing or divergent", v)
		}
	}

	// Priority header values.
	priorities := map[int]bool{int(Immediate): true, int(ConservePower): true, int(DoNotAwaken): true}
	if len(priorities) != len(c.PriorityValues) {
		t.Fatalf("priority count = %d, want %d", len(priorities), len(c.PriorityValues))
	}
	for _, v := range c.PriorityValues {
		if !priorities[v] {
			t.Errorf("priority %d missing or divergent", v)
		}
	}

	// Topic suffix and deliver-once expiration header.
	if LiveActivityTopicSuffix != c.LiveActivityTopicSuffix {
		t.Errorf("topic suffix = %q, want %q", LiveActivityTopicSuffix, c.LiveActivityTopicSuffix)
	}
	if DeliverOnce.headerValue() != c.ExpirationDeliverOnce {
		t.Errorf("deliver-once = %q, want %q", DeliverOnce.headerValue(), c.ExpirationDeliverOnce)
	}
	h := buildNotificationHeaders(&Notification{Token: "t", Topic: "x", Expiration: DeliverOnce})
	if h["apns-expiration"] != c.ExpirationDeliverOnce {
		t.Errorf("apns-expiration header = %q, want %q", h["apns-expiration"], c.ExpirationDeliverOnce)
	}

	// Payload facts.
	apsOf := func(b *PayloadBuilder) map[string]any { return b.BuildMap()["aps"].(map[string]any) }
	if v := apsOf(NewPayloadBuilder().SetBadgeNumber(c.PayloadFacts.Badge))["badge"]; v != c.PayloadFacts.Badge {
		t.Errorf("badge = %v, want %d", v, c.PayloadFacts.Badge)
	}
	if v := apsOf(NewPayloadBuilder().SetSound(c.PayloadFacts.Sound))["sound"]; v != c.PayloadFacts.Sound {
		t.Errorf("sound = %v, want %q", v, c.PayloadFacts.Sound)
	}
	if v := apsOf(NewPayloadBuilder().SetContentAvailable(true))["content-available"]; v != c.PayloadFacts.ContentAvailable {
		t.Errorf("content-available = %v, want %d", v, c.PayloadFacts.ContentAvailable)
	}
	if v := apsOf(NewPayloadBuilder().SetMutableContent(true))["mutable-content"]; v != c.PayloadFacts.MutableContent {
		t.Errorf("mutable-content = %v, want %d", v, c.PayloadFacts.MutableContent)
	}
	custom, err := NewPayloadBuilder().AddCustomProperty(c.PayloadFacts.CustomKey, c.PayloadFacts.CustomValue)
	if err != nil {
		t.Fatal(err)
	}
	if v := custom.BuildMap()[c.PayloadFacts.CustomKey]; v != c.PayloadFacts.CustomValue {
		t.Errorf("custom %q = %v, want %q", c.PayloadFacts.CustomKey, v, c.PayloadFacts.CustomValue)
	}

	// Error-body reason parsing must agree with the shared canonical reasons.
	for _, e := range c.ErrorResponses {
		body, _ := json.Marshal(map[string]string{"reason": e.Reason})
		reason, _ := parseErrorBody(body)
		if reason != e.Reason {
			t.Errorf("parseErrorBody(%q) = %q, want %q", e.Reason, reason, e.Reason)
		}
	}
}

// TestWireContractEndpoints asserts request method/path/routing headers for the
// six operations against the shared endpoint contract.
func TestWireContractEndpoints(t *testing.T) {
	data, err := os.ReadFile("../spec/wire-contract.json")
	if err != nil {
		t.Fatal(err)
	}
	var c struct {
		Endpoints struct {
			SendNotification struct{ Method, PathPrefix string } `json:"sendNotification"`
			Broadcast        struct {
				Method, PathPrefix, ChannelHeader, PushType string
			} `json:"broadcast"`
			CreateChannel struct{ Method, AppResource string } `json:"createChannel"`
			ReadChannel   struct{ Method, AppResource, ChannelHeader string } `json:"readChannel"`
			DeleteChannel struct{ Method, AppResource, ChannelHeader string } `json:"deleteChannel"`
			ListChannels  struct{ Method, AppResource string } `json:"listChannels"`
			AppPathPrefix string `json:"appPathPrefix"`
		} `json:"endpoints"`
	}
	if err := json.Unmarshal(data, &c); err != nil {
		t.Fatal(err)
	}
	e := c.Endpoints
	const bundle = "com.example.app"

	nh := buildNotificationHeaders(&Notification{Token: "tok", Topic: bundle})
	if nh[":method"] != e.SendNotification.Method || nh[":path"] != e.SendNotification.PathPrefix+"tok" {
		t.Errorf("notification = %s %s, want %s %s", nh[":method"], nh[":path"], e.SendNotification.Method, e.SendNotification.PathPrefix+"tok")
	}

	bh, err := buildBroadcastHeaders(&BroadcastNotification{BundleID: bundle, ChannelID: "chan", Payload: "{}"})
	if err != nil {
		t.Fatal(err)
	}
	if bh[":method"] != e.Broadcast.Method || bh[":path"] != e.Broadcast.PathPrefix+bundle {
		t.Errorf("broadcast = %s %s, want %s %s", bh[":method"], bh[":path"], e.Broadcast.Method, e.Broadcast.PathPrefix+bundle)
	}
	if bh[e.Broadcast.ChannelHeader] != "chan" || bh["apns-push-type"] != e.Broadcast.PushType {
		t.Errorf("broadcast routing headers = %v", bh)
	}

	for _, tc := range []struct {
		resource, method, channelHeader string
	}{
		{e.CreateChannel.AppResource, e.CreateChannel.Method, ""},
		{e.ReadChannel.AppResource, e.ReadChannel.Method, e.ReadChannel.ChannelHeader},
		{e.DeleteChannel.AppResource, e.DeleteChannel.Method, e.DeleteChannel.ChannelHeader},
		{e.ListChannels.AppResource, e.ListChannels.Method, ""},
	} {
		path, err := appPath(bundle, tc.resource)
		if err != nil {
			t.Fatal(err)
		}
		if path != e.AppPathPrefix+bundle+"/"+tc.resource {
			t.Errorf("appPath(%q) = %q", tc.resource, path)
		}
	}
}
