package apnskit

import (
	"encoding/json"
	"fmt"
	"math"
	"strings"
	"time"
)

// LiveActivityTopicSuffix is the apns-topic suffix for Live Activity notifications.
const LiveActivityTopicSuffix = ".push-type.liveactivity"

// LiveActivityTopic returns <bundleID>.push-type.liveactivity.
func LiveActivityTopic(bundleID string) string {
	if strings.HasSuffix(bundleID, LiveActivityTopicSuffix) {
		return bundleID
	}
	return bundleID + LiveActivityTopicSuffix
}

// AlertText is Live Activity alert text: a literal string or a localized key
// with arguments. Use Literal or Localized.
type AlertText struct {
	literal string
	locKey  string
	locArgs []string
	isLoc   bool
}

// Literal returns literal alert text.
func Literal(s string) AlertText { return AlertText{literal: s} }

// Localized returns localized alert text.
func Localized(key string, args ...string) AlertText {
	return AlertText{locKey: key, locArgs: append([]string(nil), args...), isLoc: true}
}

func (a AlertText) toJSON() any {
	if !a.isLoc {
		return a.literal
	}
	m := map[string]any{"loc-key": a.locKey}
	if len(a.locArgs) > 0 {
		m["loc-args"] = append([]string(nil), a.locArgs...)
	}
	return m
}

// LiveActivityNotification is a Live Activity notification sent to a push token
// (or push-to-start token). It sets apns-push-type: liveactivity and the
// .push-type.liveactivity topic, and only allows priority 5 or 10.
type LiveActivityNotification struct {
	Token      string
	Topic      string
	Payload    string
	Priority   DeliveryPriority
	Expiration *Expiration
	CollapseID string
	ApnsID     string
}

// NewLiveActivityNotification builds a Live Activity notification. bundleID gets
// the topic suffix added automatically.
func NewLiveActivityNotification(token, bundleID, payload string, priority DeliveryPriority) (*LiveActivityNotification, error) {
	if priority == 0 {
		priority = Immediate
	}
	if priority != Immediate && priority != ConservePower {
		return nil, fmt.Errorf("apnskit: Live Activity notifications must use priority 5 or 10")
	}
	return &LiveActivityNotification{
		Token:    token,
		Topic:    LiveActivityTopic(bundleID),
		Payload:  payload,
		Priority: priority,
	}, nil
}

// ToNotification converts to a generic Notification for sending. This is a
// low-level escape hatch: it does NOT re-validate the Live Activity invariants,
// so mutated fields can produce an invalid notification. The send path enforces
// priority and topic regardless; use ToNotificationChecked to validate at
// conversion time (B5).
func (n *LiveActivityNotification) ToNotification() *Notification {
	return &Notification{
		Token:      n.Token,
		Topic:      n.Topic,
		Payload:    n.Payload,
		PushType:   PushTypeLiveActivity,
		Priority:   n.Priority,
		Expiration: n.Expiration,
		CollapseID: n.CollapseID,
		ApnsID:     n.ApnsID,
	}
}

// ToNotificationChecked validates the Live Activity invariants (priority and
// topic suffix) before converting (B5). Use it when fields may have been mutated
// after construction.
func (n *LiveActivityNotification) ToNotificationChecked() (*Notification, error) {
	if err := n.Validate(); err != nil {
		return nil, err
	}
	return n.ToNotification(), nil
}

// Validate checks the Live Activity invariants that publicly mutable fields could
// otherwise break after construction (M4): priority must be 5 or 10 and the topic
// must carry the Live Activity suffix. The send path also enforces priority.
func (n *LiveActivityNotification) Validate() error {
	if n.Priority != Immediate && n.Priority != ConservePower {
		return fmt.Errorf("apnskit: Live Activity notifications must use priority 5 or 10")
	}
	if !strings.HasSuffix(n.Topic, LiveActivityTopicSuffix) {
		return fmt.Errorf("apnskit: Live Activity topic must end with %q", LiveActivityTopicSuffix)
	}
	return nil
}

// LiveActivityPayloadBuilder builds ActivityKit payloads that start, update or
// end Live Activities, enforcing Apple's rules. Build returns an error if the
// payload breaks a rule.
type LiveActivityPayloadBuilder struct {
	event            LiveActivityEvent
	timestamp        *int64
	contentState     map[string]any
	staleDate        *int64
	dismissalDate    *int64
	relevanceScore   *float64
	alertTitle       *AlertText
	alertBody        *AlertText
	alertSound       string
	attributesType   string
	attributes       map[string]any
	inputPushToken   bool
	inputPushChannel string
	custom           map[string]any
}

// NewLiveActivityPayloadBuilder returns an empty builder.
func NewLiveActivityPayloadBuilder() *LiveActivityPayloadBuilder {
	return &LiveActivityPayloadBuilder{custom: map[string]any{}}
}

func (b *LiveActivityPayloadBuilder) SetEvent(e LiveActivityEvent) *LiveActivityPayloadBuilder {
	b.event = e
	return b
}
func (b *LiveActivityPayloadBuilder) SetTimestamp(t time.Time) *LiveActivityPayloadBuilder {
	s := t.Unix()
	b.timestamp = &s
	return b
}
func (b *LiveActivityPayloadBuilder) SetContentState(v map[string]any) *LiveActivityPayloadBuilder {
	b.contentState = cloneJSONMap(v)
	return b
}
func (b *LiveActivityPayloadBuilder) SetStaleDate(t time.Time) *LiveActivityPayloadBuilder {
	s := t.Unix()
	b.staleDate = &s
	return b
}
func (b *LiveActivityPayloadBuilder) SetDismissalDate(t time.Time) *LiveActivityPayloadBuilder {
	s := t.Unix()
	b.dismissalDate = &s
	return b
}
func (b *LiveActivityPayloadBuilder) SetRelevanceScore(v float64) (*LiveActivityPayloadBuilder, error) {
	if math.IsNaN(v) || math.IsInf(v, 0) {
		return nil, fmt.Errorf("apnskit: relevance score must be finite")
	}
	b.relevanceScore = &v
	return b, nil
}
func (b *LiveActivityPayloadBuilder) SetAlert(title, body *AlertText, sound string) *LiveActivityPayloadBuilder {
	b.alertTitle = title
	b.alertBody = body
	b.alertSound = sound
	return b
}
func (b *LiveActivityPayloadBuilder) SetAlertTitle(t AlertText) *LiveActivityPayloadBuilder {
	b.alertTitle = &t
	return b
}
func (b *LiveActivityPayloadBuilder) SetAlertBody(t AlertText) *LiveActivityPayloadBuilder {
	b.alertBody = &t
	return b
}
func (b *LiveActivityPayloadBuilder) SetAlertSound(s string) *LiveActivityPayloadBuilder {
	b.alertSound = s
	return b
}
func (b *LiveActivityPayloadBuilder) SetAttributesType(v string) *LiveActivityPayloadBuilder {
	b.attributesType = v
	return b
}
func (b *LiveActivityPayloadBuilder) SetAttributes(v map[string]any) *LiveActivityPayloadBuilder {
	b.attributes = cloneJSONMap(v)
	return b
}
func (b *LiveActivityPayloadBuilder) SetInputPushToken(v bool) *LiveActivityPayloadBuilder {
	b.inputPushToken = v
	return b
}
func (b *LiveActivityPayloadBuilder) SetInputPushChannel(v string) *LiveActivityPayloadBuilder {
	b.inputPushChannel = v
	return b
}
func (b *LiveActivityPayloadBuilder) AddCustomProperty(key string, value any) (*LiveActivityPayloadBuilder, error) {
	if key == "aps" {
		return nil, fmt.Errorf("apnskit: custom property key must not be aps")
	}
	b.custom[key] = cloneJSONValue(value)
	return b, nil
}

// BuildMap builds the payload map, enforcing Apple's rules.
func (b *LiveActivityPayloadBuilder) BuildMap() (map[string]any, error) {
	if b.event == "" {
		return nil, fmt.Errorf("apnskit: Live Activity payloads require an event")
	}
	hasAlert := b.alertTitle != nil || b.alertBody != nil

	if b.event == EventStart {
		if b.attributesType == "" || b.attributes == nil {
			return nil, fmt.Errorf("apnskit: starting a Live Activity requires attributes-type and attributes")
		}
		if b.contentState == nil {
			return nil, fmt.Errorf("apnskit: starting a Live Activity requires a content-state")
		}
		if !hasAlert {
			return nil, fmt.Errorf("apnskit: starting a Live Activity requires an alert")
		}
		if b.inputPushToken && b.inputPushChannel != "" {
			return nil, fmt.Errorf("apnskit: use either input-push-token or input-push-channel, not both")
		}
	} else {
		if b.attributesType != "" || b.attributes != nil {
			return nil, fmt.Errorf("apnskit: attributes are only allowed when starting a Live Activity")
		}
		if b.inputPushToken || b.inputPushChannel != "" {
			return nil, fmt.Errorf("apnskit: input-push-token/channel are only allowed when starting")
		}
		if b.event == EventUpdate && b.contentState == nil {
			return nil, fmt.Errorf("apnskit: updating a Live Activity requires a content-state")
		}
	}
	if b.dismissalDate != nil && b.event != EventEnd {
		return nil, fmt.Errorf("apnskit: dismissal-date is only allowed when ending a Live Activity")
	}

	ts := time.Now().Unix()
	if b.timestamp != nil {
		ts = *b.timestamp
	}
	aps := map[string]any{"timestamp": ts, "event": string(b.event)}
	if b.contentState != nil {
		aps["content-state"] = cloneJSONMap(b.contentState)
	}
	if b.staleDate != nil {
		aps["stale-date"] = *b.staleDate
	}
	if b.dismissalDate != nil {
		aps["dismissal-date"] = *b.dismissalDate
	}
	if b.relevanceScore != nil {
		aps["relevance-score"] = *b.relevanceScore
	}
	if b.inputPushToken {
		aps["input-push-token"] = 1
	}
	if b.inputPushChannel != "" {
		aps["input-push-channel"] = b.inputPushChannel
	}
	if b.attributesType != "" {
		aps["attributes-type"] = b.attributesType
	}
	if b.attributes != nil {
		aps["attributes"] = cloneJSONMap(b.attributes)
	}
	if hasAlert || b.alertSound != "" {
		alert := map[string]any{}
		if b.alertTitle != nil {
			alert["title"] = b.alertTitle.toJSON()
		}
		if b.alertBody != nil {
			alert["body"] = b.alertBody.toJSON()
		}
		if b.alertSound != "" {
			alert["sound"] = b.alertSound
		}
		aps["alert"] = alert
	}

	payload := map[string]any{"aps": aps}
	for k, v := range b.custom {
		payload[k] = cloneJSONValue(v)
	}
	return payload, nil
}

// Build builds the payload as a JSON string, enforcing Apple's rules.
func (b *LiveActivityPayloadBuilder) Build() (string, error) {
	m, err := b.BuildMap()
	if err != nil {
		return "", err
	}
	data, err := json.Marshal(m)
	if err != nil {
		return "", fmt.Errorf("apnskit: marshal live activity payload: %w", err)
	}
	return string(data), nil
}
