package apnskit

import (
	"context"
	"strings"
	"testing"
)

// B4: the specialized Live Activity builder snapshots content-state, attributes,
// custom properties, and localized arguments, including nested collections.
func TestLiveActivityBuilderSnapshots(t *testing.T) {
	cs := map[string]any{"score": 1}
	attrs := map[string]any{"team": "A"}
	custom := map[string]any{"x": map[string]any{"y": 1}}
	args := []string{"arg1"}
	b := NewLiveActivityPayloadBuilder().
		SetEvent(EventStart).
		SetAttributesType("T").
		SetAttributes(attrs).
		SetContentState(cs).
		SetAlertTitle(Literal("title")).
		SetAlertBody(Localized("key", args...))
	if _, err := b.AddCustomProperty("custom", custom); err != nil {
		t.Fatal(err)
	}
	// Mutate every original after handing it to the builder.
	cs["score"] = 999
	attrs["team"] = "B"
	custom["x"].(map[string]any)["y"] = 999
	args[0] = "changed"

	m, err := b.BuildMap()
	if err != nil {
		t.Fatal(err)
	}
	aps := m["aps"].(map[string]any)
	if aps["content-state"].(map[string]any)["score"] != 1 {
		t.Fatal("content-state was not snapshotted")
	}
	if aps["attributes"].(map[string]any)["team"] != "A" {
		t.Fatal("attributes were not snapshotted")
	}
	if m["custom"].(map[string]any)["x"].(map[string]any)["y"] != 1 {
		t.Fatal("nested custom property was not snapshotted")
	}
	body := aps["alert"].(map[string]any)["body"].(map[string]any)
	if body["loc-args"].([]string)[0] != "arg1" {
		t.Fatal("localized arguments were not snapshotted")
	}
}

// B4: returned build maps are independent snapshots; mutating one must not affect
// a later build.
func TestBuildMapIndependence(t *testing.T) {
	cs := map[string]any{"score": 1}
	b := NewLiveActivityPayloadBuilder().SetEvent(EventUpdate).SetContentState(cs)
	m1, err := b.BuildMap()
	if err != nil {
		t.Fatal(err)
	}
	m1["aps"].(map[string]any)["content-state"].(map[string]any)["score"] = 999
	m2, err := b.BuildMap()
	if err != nil {
		t.Fatal(err)
	}
	if m2["aps"].(map[string]any)["content-state"].(map[string]any)["score"] != 1 {
		t.Fatal("build maps are not independent snapshots")
	}
}

// B4: cloneJSONValue supports concrete JSON-compatible collection types beyond
// map[string]any/[]any, without retaining mutable aliases.
func TestCloneJSONValueConcreteCollections(t *testing.T) {
	m := map[string]string{"k": "v"}
	b := NewPayloadBuilder()
	if _, err := b.AddCustomProperty("m", m); err != nil {
		t.Fatal(err)
	}
	m["k"] = "changed"
	if b.BuildMap()["m"].(map[string]string)["k"] != "v" {
		t.Fatal("map[string]string was aliased, not snapshotted")
	}

	s := []int{1, 2}
	b2 := NewPayloadBuilder()
	if _, err := b2.AddCustomProperty("s", s); err != nil {
		t.Fatal(err)
	}
	s[0] = 99
	if b2.BuildMap()["s"].([]int)[0] != 1 {
		t.Fatal("[]int was aliased, not snapshotted")
	}
}

// B4: snapshotting preserves the nil-versus-empty distinction for every
// supported collection kind (nil -> JSON null, non-nil empty -> [] / {} / "").
func TestSnapshotNilVersusEmpty(t *testing.T) {
	cases := []struct {
		name  string
		value any
		want  string
	}{
		{"nil map[string]any", map[string]any(nil), "null"},
		{"empty map[string]any", map[string]any{}, "{}"},
		{"nil []any", []any(nil), "null"},
		{"empty []any", []any{}, "[]"},
		{"nil []string", []string(nil), "null"},
		{"empty []string", []string{}, "[]"},
		{"nil []int", []int(nil), "null"},
		{"empty []int", []int{}, "[]"},
		{"nil []byte", []byte(nil), "null"},
		{"empty []byte", []byte{}, `""`},
		{"nil map[string]string", map[string]string(nil), "null"},
		{"empty map[string]string", map[string]string{}, "{}"},
	}
	for _, tc := range cases {
		b := NewPayloadBuilder()
		if _, err := b.AddCustomProperty("v", tc.value); err != nil {
			t.Fatal(err)
		}
		s, err := b.BuildChecked()
		if err != nil {
			t.Fatal(err)
		}
		want := `"v":` + tc.want
		if !strings.Contains(s, want) {
			t.Errorf("%s: got %s, want substring %s", tc.name, s, want)
		}
	}
}

// B4: nested nil collections keep their null representation after snapshotting.
func TestSnapshotNestedNilPreserved(t *testing.T) {
	b := NewPayloadBuilder()
	if _, err := b.AddCustomProperty("v", map[string]any{
		"nilSlice": []any(nil),
		"nilMap":   map[string]any(nil),
		"empty":    []string{},
	}); err != nil {
		t.Fatal(err)
	}
	s, err := b.BuildChecked()
	if err != nil {
		t.Fatal(err)
	}
	for _, want := range []string{`"nilSlice":null`, `"nilMap":null`, `"empty":[]`} {
		if !strings.Contains(s, want) {
			t.Errorf("got %s, want substring %s", s, want)
		}
	}
}

// B5: the full Live Activity invariants (priority AND topic suffix) are enforced
// at the send boundary and by the checked conversion, even after mutation.
func TestLiveActivitySendBoundaryFullInvariants(t *testing.T) {
	env := newTestEnv(t, false, nil)
	c, err := NewClient(env.clientOpts())
	if err != nil {
		t.Fatal(err)
	}
	defer c.Close()

	// Mutate the topic to drop the required suffix.
	la, _ := NewLiveActivityNotification(testDeviceToken, testTopic, "{}", Immediate)
	la.Topic = "com.example.app"
	if _, err := la.ToNotificationChecked(); err == nil {
		t.Fatal("checked conversion should reject a missing topic suffix")
	}
	if _, err := c.SendNotification(context.Background(), la.ToNotification()); err == nil {
		t.Fatal("send boundary should reject a missing topic suffix before submission")
	}

	// Mutate the priority to an invalid value.
	la2, _ := NewLiveActivityNotification(testDeviceToken, testTopic, "{}", Immediate)
	la2.Priority = DeliveryPriority(1)
	if _, err := la2.ToNotificationChecked(); err == nil {
		t.Fatal("checked conversion should reject an invalid priority")
	}
	if _, err := c.SendNotification(context.Background(), la2.ToNotification()); err == nil {
		t.Fatal("send boundary should reject an invalid priority before submission")
	}
}
