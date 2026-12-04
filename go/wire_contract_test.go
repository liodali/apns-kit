package apnskit

import (
	"context"
	"crypto/tls"
	"encoding/json"
	"net"
	"net/http"
	"os"
	"strconv"
	"sync"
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

// TestWireContractChannelRequests captures actual channel-management requests
// (method/path/routing headers) and asserts them against the shared contract.
func TestWireContractChannelRequests(t *testing.T) {
	data, err := os.ReadFile("../spec/wire-contract.json")
	if err != nil {
		t.Fatal(err)
	}
	var c struct {
		Endpoints struct {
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

	cert, err := tls.LoadX509KeyPair("testdata/server.pem", "testdata/server.key")
	if err != nil {
		t.Fatal(err)
	}
	caPEM, _ := os.ReadFile("testdata/ca.pem")
	key, err := LoadSigningKeyPKCS8File("testdata/AuthKey_TESTKEY123.p8", "TEAMID1234", "TESTKEY123")
	if err != nil {
		t.Fatal(err)
	}
	var mu sync.Mutex
	type captured struct{ method, path, channelID string }
	var got []captured
	server := NewMockServer(MockServerOptions{
		ServerCertificate: cert,
		VerificationKeys:  []MockVerificationKey{{Key: VerificationKeyFromSigningKey(key), Topics: []string{testTopic}}},
		OnRequest: func(method, path string, header http.Header) {
			mu.Lock()
			got = append(got, captured{method, path, header.Get("apns-channel-id")})
			mu.Unlock()
		},
	})
	addr, err := server.Start()
	if err != nil {
		t.Fatal(err)
	}
	defer server.Close()
	host, portStr, _ := net.SplitHostPort(addr)
	port, _ := strconv.Atoi(portStr)
	client, err := NewChannelManagementClient(ClientOptions{
		Host: host, Port: port, SigningKey: key, TrustedServerCertificates: [][]byte{caPEM},
	})
	if err != nil {
		t.Fatal(err)
	}
	defer client.Close()

	const bundle = "com.example.app"
	ctx := context.Background()
	created, err := client.CreateChannel(ctx, bundle, NoMessageStored, "")
	if err != nil {
		t.Fatal(err)
	}
	if _, err := client.ReadChannel(ctx, bundle, created.ChannelID, ""); err != nil {
		t.Fatal(err)
	}
	if _, err := client.DeleteChannel(ctx, bundle, created.ChannelID, ""); err != nil {
		t.Fatal(err)
	}
	if _, _, err := client.ListChannels(ctx, bundle, ""); err != nil {
		t.Fatal(err)
	}

	mu.Lock()
	defer mu.Unlock()
	want := []struct {
		method, resource, channelHeader string
	}{
		{e.CreateChannel.Method, e.CreateChannel.AppResource, ""},
		{e.ReadChannel.Method, e.ReadChannel.AppResource, e.ReadChannel.ChannelHeader},
		{e.DeleteChannel.Method, e.DeleteChannel.AppResource, e.DeleteChannel.ChannelHeader},
		{e.ListChannels.Method, e.ListChannels.AppResource, ""},
	}
	if len(got) != len(want) {
		t.Fatalf("captured %d requests, want %d", len(got), len(want))
	}
	for i, w := range want {
		g := got[i]
		if g.method != w.method || g.path != e.AppPathPrefix+bundle+"/"+w.resource {
			t.Errorf("request %d = %s %s, want %s %s", i, g.method, g.path, w.method, e.AppPathPrefix+bundle+"/"+w.resource)
		}
		if w.channelHeader != "" && g.channelID == "" {
			t.Errorf("request %d missing %s header", i, w.channelHeader)
		}
	}
}

// TestWireContractResponses asserts response parsing (accept/reject, reason,
// token-invalidation timestamp, IDs) against the shared canonical responses.
func TestWireContractResponses(t *testing.T) {
	data, err := os.ReadFile("../spec/wire-contract.json")
	if err != nil {
		t.Fatal(err)
	}
	var c struct {
		Responses struct {
			Accept struct {
				Status       int    `json:"status"`
				Accepted     bool   `json:"accepted"`
				ApnsID       string `json:"apnsId"`
				ApnsUniqueID string `json:"apnsUniqueId"`
			} `json:"accept"`
			Unregistered struct {
				Status      int    `json:"status"`
				Reason      string `json:"reason"`
				TimestampMs int64  `json:"timestampMs"`
			} `json:"unregistered"`
			BadDeviceToken struct {
				Status int    `json:"status"`
				Reason string `json:"reason"`
			} `json:"badDeviceToken"`
		} `json:"responses"`
	}
	if err := json.Unmarshal(data, &c); err != nil {
		t.Fatal(err)
	}
	r := c.Responses
	n := &Notification{Token: "t", Topic: "x"}

	acc := parseNotificationResponse(n, &rawResponse{
		statusCode: r.Accept.Status,
		headers:    map[string]string{"apns-id": r.Accept.ApnsID, "apns-unique-id": r.Accept.ApnsUniqueID},
	})
	if !acc.Accepted || acc.ApnsID != r.Accept.ApnsID || acc.ApnsUniqueID != r.Accept.ApnsUniqueID {
		t.Errorf("accept parsed = %+v", acc)
	}

	unregBody, _ := json.Marshal(map[string]any{"reason": r.Unregistered.Reason, "timestamp": r.Unregistered.TimestampMs})
	unreg := parseNotificationResponse(n, &rawResponse{statusCode: r.Unregistered.Status, body: unregBody})
	if unreg.Accepted || unreg.RejectionReason != r.Unregistered.Reason ||
		unreg.TokenInvalidationTimestamp == nil || unreg.TokenInvalidationTimestamp.UnixMilli() != r.Unregistered.TimestampMs {
		t.Errorf("unregistered parsed = %+v", unreg)
	}

	badBody, _ := json.Marshal(map[string]any{"reason": r.BadDeviceToken.Reason})
	bad := parseNotificationResponse(n, &rawResponse{statusCode: r.BadDeviceToken.Status, body: badBody})
	if bad.Accepted || bad.RejectionReason != r.BadDeviceToken.Reason || bad.TokenInvalidationTimestamp != nil {
		t.Errorf("badDeviceToken parsed = %+v", bad)
	}
}
