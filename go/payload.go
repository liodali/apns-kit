package apnskit

import (
	"encoding/json"
	"fmt"
	"math"
	"reflect"
)

// InterruptionLevel is the importance and delivery timing of a notification.
type InterruptionLevel string

// Interruption levels.
const (
	Passive       InterruptionLevel = "passive"
	Active        InterruptionLevel = "active"
	TimeSensitive InterruptionLevel = "time-sensitive"
	Critical      InterruptionLevel = "critical"
)

// LiveActivityEvent describes whether a payload starts, updates or ends a Live Activity.
type LiveActivityEvent string

// Live Activity events.
const (
	EventStart  LiveActivityEvent = "start"
	EventUpdate LiveActivityEvent = "update"
	EventEnd    LiveActivityEvent = "end"
)

// DefaultSoundFilename is the system sound.
const DefaultSoundFilename = "default"

// PayloadBuilder builds the aps dictionary and custom top-level properties.
// Setting an event makes it a Live Activity payload (sound moves into the alert,
// localized title/body become {loc-key, loc-args} objects).
type PayloadBuilder struct {
	preferStringAlert bool

	alertBody                 string
	localizedAlertKey         string
	localizedAlertArgs        []string
	alertTitle                string
	localizedAlertTitleKey    string
	localizedAlertTitleArgs   []string
	alertSubtitle             string
	localizedAlertSubtitleKey string
	localizedAlertSubtitleArgs []string
	launchImage               string
	showActionButton          bool
	actionButtonLabel         string
	localizedActionButtonKey  string
	badge                     *int
	category                  string
	sound                     string
	criticalSound             *criticalSound
	contentAvailable          bool
	mutableContent            bool
	threadID                  string
	targetContentID           string
	summaryArg                string
	summaryArgCount           *int
	interruptionLevel         InterruptionLevel
	relevanceScore            *float64
	filterCriteria            string
	urlArgs                   []string
	attributesType            string
	attributes                map[string]any
	contentState              map[string]any
	inputPushToken            bool
	inputPushChannel          string
	event                     LiveActivityEvent
	timestamp                 *int64
	dismissalDate             *int64
	staleDate                 *int64
	custom                    map[string]any
}

type criticalSound struct {
	critical int
	name     string
	volume   float64
}

// NewPayloadBuilder returns an empty builder.
func NewPayloadBuilder() *PayloadBuilder {
	return &PayloadBuilder{showActionButton: true, custom: map[string]any{}}
}

func (b *PayloadBuilder) SetPreferStringAlerts(v bool) *PayloadBuilder { b.preferStringAlert = v; return b }
func (b *PayloadBuilder) SetAlertBody(v string) *PayloadBuilder        { b.alertBody = v; return b }
func (b *PayloadBuilder) SetAlertTitle(v string) *PayloadBuilder       { b.alertTitle = v; return b }
func (b *PayloadBuilder) SetAlertSubtitle(v string) *PayloadBuilder    { b.alertSubtitle = v; return b }
func (b *PayloadBuilder) SetLocalizedAlertMessage(key string, args ...string) *PayloadBuilder {
	b.localizedAlertKey = key
	b.localizedAlertArgs = args
	return b
}
func (b *PayloadBuilder) SetLocalizedAlertTitle(key string, args ...string) *PayloadBuilder {
	b.localizedAlertTitleKey = key
	b.localizedAlertTitleArgs = args
	return b
}
func (b *PayloadBuilder) SetLocalizedAlertSubtitle(key string, args ...string) *PayloadBuilder {
	b.localizedAlertSubtitleKey = key
	b.localizedAlertSubtitleArgs = args
	return b
}
func (b *PayloadBuilder) SetLaunchImage(v string) *PayloadBuilder      { b.launchImage = v; return b }
func (b *PayloadBuilder) SetShowActionButton(v bool) *PayloadBuilder   { b.showActionButton = v; return b }
func (b *PayloadBuilder) SetActionButtonLabel(v string) *PayloadBuilder { b.actionButtonLabel = v; return b }
func (b *PayloadBuilder) SetLocalizedActionButtonKey(v string) *PayloadBuilder {
	b.localizedActionButtonKey = v
	return b
}
func (b *PayloadBuilder) SetBadgeNumber(v int) *PayloadBuilder { b.badge = &v; return b }
func (b *PayloadBuilder) SetCategoryName(v string) *PayloadBuilder { b.category = v; return b }
func (b *PayloadBuilder) SetSound(v string) *PayloadBuilder {
	b.sound = v
	b.criticalSound = nil
	return b
}

// SetCriticalAlertSound sets a critical-alert sound at a volume in [0,1].
func (b *PayloadBuilder) SetCriticalAlertSound(name string, critical bool, volume float64) (*PayloadBuilder, error) {
	if volume < 0 || volume > 1 {
		return nil, fmt.Errorf("apnskit: critical alert volume must be between 0 and 1")
	}
	c := 0
	if critical {
		c = 1
	}
	b.sound = ""
	b.criticalSound = &criticalSound{critical: c, name: name, volume: volume}
	return b, nil
}
func (b *PayloadBuilder) SetContentAvailable(v bool) *PayloadBuilder { b.contentAvailable = v; return b }
func (b *PayloadBuilder) SetMutableContent(v bool) *PayloadBuilder   { b.mutableContent = v; return b }
func (b *PayloadBuilder) SetThreadID(v string) *PayloadBuilder       { b.threadID = v; return b }
func (b *PayloadBuilder) SetTargetContentID(v string) *PayloadBuilder { b.targetContentID = v; return b }
func (b *PayloadBuilder) SetSummaryArgument(v string) *PayloadBuilder { b.summaryArg = v; return b }
func (b *PayloadBuilder) SetSummaryArgumentCount(v int) *PayloadBuilder { b.summaryArgCount = &v; return b }
func (b *PayloadBuilder) SetInterruptionLevel(v InterruptionLevel) *PayloadBuilder {
	b.interruptionLevel = v
	return b
}

// SetRelevanceScore sets the notification-summary ranking score.
func (b *PayloadBuilder) SetRelevanceScore(v float64) (*PayloadBuilder, error) {
	if math.IsNaN(v) {
		return nil, fmt.Errorf("apnskit: relevance score must be a number")
	}
	b.relevanceScore = &v
	return b, nil
}

// SetFilterCriteria sets the filter-criteria key (Focus filtering).
func (b *PayloadBuilder) SetFilterCriteria(v string) *PayloadBuilder { b.filterCriteria = v; return b }
func (b *PayloadBuilder) SetURLArguments(v ...string) *PayloadBuilder {
	b.urlArgs = append([]string(nil), v...)
	return b
}
func (b *PayloadBuilder) SetAttributesType(v string) *PayloadBuilder  { b.attributesType = v; return b }
func (b *PayloadBuilder) SetAttributes(v map[string]any) *PayloadBuilder {
	b.attributes = cloneJSONMap(v)
	return b
}
func (b *PayloadBuilder) SetContentState(v map[string]any) *PayloadBuilder {
	b.contentState = cloneJSONMap(v)
	return b
}
func (b *PayloadBuilder) SetInputPushToken(v bool) *PayloadBuilder    { b.inputPushToken = v; return b }
func (b *PayloadBuilder) SetInputPushChannel(v string) *PayloadBuilder { b.inputPushChannel = v; return b }
func (b *PayloadBuilder) SetEvent(v LiveActivityEvent) *PayloadBuilder { b.event = v; return b }
func (b *PayloadBuilder) SetTimestamp(v int64) *PayloadBuilder        { b.timestamp = &v; return b }
func (b *PayloadBuilder) SetDismissalDate(v int64) *PayloadBuilder    { b.dismissalDate = &v; return b }
func (b *PayloadBuilder) SetStaleDate(v int64) *PayloadBuilder        { b.staleDate = &v; return b }

// AddCustomProperty adds a top-level property outside aps. The key "aps" is reserved.
func (b *PayloadBuilder) AddCustomProperty(key string, value any) (*PayloadBuilder, error) {
	if key == "aps" {
		return nil, fmt.Errorf("apnskit: custom property key must not be aps")
	}
	b.custom[key] = cloneJSONValue(value)
	return b, nil
}

func localizedText(key string, args []string) map[string]any {
	m := map[string]any{"loc-key": key}
	if len(args) > 0 {
		m["loc-args"] = append([]string(nil), args...)
	}
	return m
}

// cloneJSONValue recursively snapshots JSON-like collections so a caller mutating
// the original data after passing it cannot change the payload (M5, B4).
// Supported JSON inputs are maps with string keys, slices, and primitives
// (string, bool, numeric, nil). Any other map or slice kind is snapshotted
// reflectively so no mutable alias is silently retained; other values pass
// through unchanged. Nil collections stay nil (JSON null) and non-nil empty
// collections stay empty (JSON [] / {}); the distinction is preserved.
func cloneJSONValue(v any) any {
	if v == nil {
		return nil
	}
	switch t := v.(type) {
	case map[string]any:
		return cloneJSONMap(t)
	case []any:
		if t == nil {
			return t
		}
		out := make([]any, len(t))
		for i, val := range t {
			out[i] = cloneJSONValue(val)
		}
		return out
	case []string:
		if t == nil {
			return t
		}
		out := make([]string, len(t))
		copy(out, t)
		return out
	}
	rv := reflect.ValueOf(v)
	switch rv.Kind() {
	case reflect.Map:
		if rv.IsNil() {
			return v
		}
		out := reflect.MakeMapWithSize(rv.Type(), rv.Len())
		iter := rv.MapRange()
		for iter.Next() {
			out.SetMapIndex(iter.Key(), cloneElem(rv.Type().Elem(), iter.Value().Interface()))
		}
		return out.Interface()
	case reflect.Slice:
		if rv.IsNil() {
			return v
		}
		out := reflect.MakeSlice(rv.Type(), rv.Len(), rv.Len())
		for i := 0; i < rv.Len(); i++ {
			out.Index(i).Set(cloneElem(rv.Type().Elem(), rv.Index(i).Interface()))
		}
		return out.Interface()
	default:
		return v
	}
}

// cloneElem snapshots a value and adapts it to a collection element type,
// preserving typed nils.
func cloneElem(elemType reflect.Type, v any) reflect.Value {
	cv := cloneJSONValue(v)
	if cv == nil {
		return reflect.Zero(elemType)
	}
	return reflect.ValueOf(cv)
}

func cloneJSONMap(m map[string]any) map[string]any {
	if m == nil {
		return nil
	}
	out := make(map[string]any, len(m))
	for k, v := range m {
		out[k] = cloneJSONValue(v)
	}
	return out
}

// BuildMap builds the payload as a map.
func (b *PayloadBuilder) BuildMap() map[string]any {
	isLA := b.event != ""
	aps := map[string]any{}

	if b.badge != nil {
		aps["badge"] = *b.badge
	}
	if b.sound != "" && !isLA {
		aps["sound"] = b.sound
	} else if b.criticalSound != nil {
		aps["sound"] = map[string]any{
			"critical": b.criticalSound.critical,
			"name":     b.criticalSound.name,
			"volume":   b.criticalSound.volume,
		}
	}
	if b.category != "" {
		aps["category"] = b.category
	}
	if b.contentAvailable {
		aps["content-available"] = 1
	}
	if b.mutableContent {
		aps["mutable-content"] = 1
	}
	if b.threadID != "" {
		aps["thread-id"] = b.threadID
	}
	if b.targetContentID != "" {
		aps["target-content-id"] = b.targetContentID
	}
	if b.urlArgs != nil {
		aps["url-args"] = cloneJSONValue(b.urlArgs)
	}
	if b.interruptionLevel != "" {
		aps["interruption-level"] = string(b.interruptionLevel)
	}
	if b.relevanceScore != nil {
		aps["relevance-score"] = *b.relevanceScore
	}
	if b.filterCriteria != "" {
		aps["filter-criteria"] = b.filterCriteria
	}
	if b.timestamp != nil {
		aps["timestamp"] = *b.timestamp
	}
	if b.event != "" {
		aps["event"] = string(b.event)
	}
	if b.attributesType != "" {
		aps["attributes-type"] = b.attributesType
	}
	if b.attributes != nil {
		aps["attributes"] = cloneJSONMap(b.attributes)
	}
	if b.contentState != nil {
		aps["content-state"] = cloneJSONMap(b.contentState)
	}
	if b.inputPushToken {
		aps["input-push-token"] = 1
	}
	if b.inputPushChannel != "" {
		aps["input-push-channel"] = b.inputPushChannel
	}
	if b.dismissalDate != nil {
		aps["dismissal-date"] = *b.dismissalDate
	}
	if b.staleDate != nil {
		aps["stale-date"] = *b.staleDate
	}

	alert := map[string]any{}
	if b.alertBody != "" {
		alert["body"] = b.alertBody
	}
	if b.alertTitle != "" {
		alert["title"] = b.alertTitle
	}
	if b.alertSubtitle != "" {
		alert["subtitle"] = b.alertSubtitle
	}
	if b.summaryArg != "" {
		alert["summary-arg"] = b.summaryArg
	}
	if b.summaryArgCount != nil {
		alert["summary-arg-count"] = *b.summaryArgCount
	}
	if b.showActionButton {
		if b.localizedActionButtonKey != "" {
			alert["action-loc-key"] = b.localizedActionButtonKey
		}
		if b.actionButtonLabel != "" {
			alert["action"] = b.actionButtonLabel
		}
	} else {
		alert["action-loc-key"] = nil
	}

	if isLA {
		if b.localizedAlertTitleKey != "" {
			alert["title"] = localizedText(b.localizedAlertTitleKey, b.localizedAlertTitleArgs)
		}
		if b.localizedAlertKey != "" {
			alert["body"] = localizedText(b.localizedAlertKey, b.localizedAlertArgs)
		}
	} else {
		if b.localizedAlertKey != "" {
			alert["loc-key"] = b.localizedAlertKey
			if len(b.localizedAlertArgs) > 0 {
				alert["loc-args"] = append([]string(nil), b.localizedAlertArgs...)
			}
		}
		if b.localizedAlertTitleKey != "" {
			alert["title-loc-key"] = b.localizedAlertTitleKey
			if len(b.localizedAlertTitleArgs) > 0 {
				alert["title-loc-args"] = append([]string(nil), b.localizedAlertTitleArgs...)
			}
		}
	}
	if b.localizedAlertSubtitleKey != "" {
		alert["subtitle-loc-key"] = b.localizedAlertSubtitleKey
		if len(b.localizedAlertSubtitleArgs) > 0 {
			alert["subtitle-loc-args"] = append([]string(nil), b.localizedAlertSubtitleArgs...)
		}
	}
	if b.launchImage != "" {
		alert["launch-image"] = b.launchImage
	}
	if b.sound != "" && isLA {
		alert["sound"] = b.sound
	}

	if len(alert) == 1 && alert["body"] != nil && b.preferStringAlert {
		aps["alert"] = alert["body"]
	} else if len(alert) > 0 {
		aps["alert"] = alert
	}

	payload := map[string]any{"aps": aps}
	for k, v := range b.custom {
		payload[k] = cloneJSONValue(v)
	}
	return payload
}

// Build builds the payload as a JSON string. If serialization fails (for example
// because a custom property holds an unsupported value), it returns an empty
// string; use BuildChecked to surface such errors instead of sending an empty
// payload that APNs would reject as PayloadEmpty.
func (b *PayloadBuilder) Build() string {
	s, _ := b.BuildChecked()
	return s
}

// BuildChecked builds the payload as a JSON string, returning any serialization
// error (unsupported custom property values, cyclic data, non-finite floats).
func (b *PayloadBuilder) BuildChecked() (string, error) {
	data, err := json.Marshal(b.BuildMap())
	if err != nil {
		return "", fmt.Errorf("apnskit: marshal payload: %w", err)
	}
	return string(data), nil
}

// BuildMDMPayload builds an MDM payload with the given push magic value.
func BuildMDMPayload(pushMagic string) string {
	data, _ := json.Marshal(map[string]string{"mdm": pushMagic})
	return string(data)
}
