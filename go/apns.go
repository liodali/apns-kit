// Package apnskit is an HTTP/2 client for the Apple Push Notification service
// (APNs), with first-class Live Activities, broadcast push and channel
// management. It is the Go port of Pushy (Java) and the apns-kit reference port.
package apnskit

import (
	"encoding/json"
	"fmt"
	"strconv"
	"time"
)

// Hosts and ports for the APNs gateway and channel management.
const (
	ProductionAPNSHost  = "api.push.apple.com"
	DevelopmentAPNSHost = "api.sandbox.push.apple.com"

	DefaultAPNSPort   = 443
	AlternateAPNSPort = 2197

	DevelopmentChannelManagementHost = "api-manage-broadcast.sandbox.push.apple.com"
	DevelopmentChannelManagementPort = 2195
	ProductionChannelManagementHost  = "api-manage-broadcast.push.apple.com"
	ProductionChannelManagementPort  = 2196

	DefaultCloseAfterIdle   = 60 * time.Second
	DefaultTokenExpiration  = 50 * time.Minute
	DefaultExpirationPeriod = 24 * time.Hour
)

// PushType is the apns-push-type header value.
type PushType string

// All push types Apple supports.
const (
	PushTypeAccessory    PushType = "accessory"
	PushTypeAlert        PushType = "alert"
	PushTypeBackground   PushType = "background"
	PushTypeComplication PushType = "complication"
	PushTypeControls     PushType = "controls"
	PushTypeFileProvider PushType = "fileprovider"
	PushTypeLiveActivity PushType = "liveactivity"
	PushTypeLocation     PushType = "location"
	PushTypeMDM          PushType = "mdm"
	PushTypePushToTalk   PushType = "pushtotalk"
	PushTypeVoIP         PushType = "voip"
	PushTypeWidgets      PushType = "widgets"
)

// Valid reports whether t is a known push type.
func (t PushType) Valid() bool {
	switch t {
	case PushTypeAccessory, PushTypeAlert, PushTypeBackground, PushTypeComplication,
		PushTypeControls, PushTypeFileProvider, PushTypeLiveActivity, PushTypeLocation,
		PushTypeMDM, PushTypePushToTalk, PushTypeVoIP, PushTypeWidgets:
		return true
	}
	return false
}

// DeliveryPriority is the apns-priority header value.
type DeliveryPriority int

// Delivery priorities.
const (
	Immediate     DeliveryPriority = 10
	ConservePower DeliveryPriority = 5
	DoNotAwaken   DeliveryPriority = 1
)

// Valid reports whether p is a known priority.
func (p DeliveryPriority) Valid() bool {
	return p == Immediate || p == ConservePower || p == DoNotAwaken
}

// Expiration controls the apns-expiration header. A nil *Expiration on a
// notification omits the header (APNs applies its own storage policy). Use
// ExpirationAt for a date, or DeliverOnce for "deliver once, never store".
type Expiration struct{ seconds int64 }

// ExpirationAt returns an expiration at the given time.
func ExpirationAt(t time.Time) *Expiration {
	s := t.Unix()
	if s < 0 {
		s = 0
	}
	return &Expiration{seconds: s}
}

// DeliverOnce asks APNs to attempt delivery once and not store the notification.
var DeliverOnce = &Expiration{seconds: 0}

func (e *Expiration) headerValue() string { return strconv.FormatInt(e.seconds, 10) }

// Notification is a push notification to send to the APNs gateway.
type Notification struct {
	Token      string
	Topic      string
	Payload    string
	Expiration *Expiration
	Priority   DeliveryPriority // 0 omits the header
	PushType   PushType         // "" omits the header
	CollapseID string
	ApnsID     string
}

// NewSimpleNotification builds a notification with Pushy's defaults: it expires
// one day from now and uses immediate priority.
func NewSimpleNotification(token, topic, payload string) *Notification {
	return &Notification{
		Token:      token,
		Topic:      topic,
		Payload:    payload,
		Expiration: ExpirationAt(time.Now().Add(DefaultExpirationPeriod)),
		Priority:   Immediate,
	}
}

// Response is the APNs gateway's answer to a notification. Handling a rejection
// depends on StatusCode: 400/404/405/410/413 are permanent (do not resend the
// same notification unchanged); 403 calls for fixing authentication; 429 means
// throttling (back off, then retry); 500 and 503 are transient (retry later).
type Response struct {
	Notification               *Notification
	Accepted                   bool
	StatusCode                 int
	ApnsID                     string
	ApnsUniqueID               string
	RejectionReason            string
	TokenInvalidationTimestamp *time.Time
}

// BroadcastNotification is a Live Activity update broadcast on a channel (iOS 18+).
type BroadcastNotification struct {
	BundleID      string
	ChannelID     string
	Payload       string
	Expiration    *Expiration // nil defaults to DeliverOnce
	Priority      DeliveryPriority
	ApnsRequestID string
}

// BroadcastResponse is the gateway's answer to a broadcast notification.
type BroadcastResponse struct {
	Notification    *BroadcastNotification
	Accepted        bool
	StatusCode      int
	ApnsRequestID   string
	ApnsUniqueID    string
	RejectionReason string
}

// rawResponse is a raw HTTP/2 response from an APNs server.
type rawResponse struct {
	statusCode int
	headers    map[string]string
	body       []byte
}

func (r *rawResponse) header(name string) string { return r.headers[name] }

type errorBody struct {
	Reason    string `json:"reason"`
	Timestamp int64  `json:"timestamp"`
}

func parseErrorBody(body []byte) (reason string, timestamp *time.Time) {
	if len(body) == 0 {
		return "", nil
	}
	var e errorBody
	if err := json.Unmarshal(body, &e); err != nil {
		return "", nil
	}
	if e.Timestamp != 0 {
		t := time.UnixMilli(e.Timestamp)
		timestamp = &t
	}
	return e.Reason, timestamp
}

const apnsPathPrefix = "/3/device/"

func buildNotificationHeaders(n *Notification) map[string]string {
	h := map[string]string{
		":method": "POST",
		":path":   apnsPathPrefix + n.Token,
		"apns-topic": n.Topic,
	}
	if n.Expiration != nil {
		h["apns-expiration"] = n.Expiration.headerValue()
	}
	if n.CollapseID != "" {
		h["apns-collapse-id"] = n.CollapseID
	}
	if n.Priority != 0 {
		h["apns-priority"] = strconv.Itoa(int(n.Priority))
	}
	if n.PushType != "" {
		h["apns-push-type"] = string(n.PushType)
	}
	if n.ApnsID != "" {
		h["apns-id"] = n.ApnsID
	}
	return h
}

func parseNotificationResponse(n *Notification, r *rawResponse) *Response {
	resp := &Response{
		Notification: n,
		StatusCode:   r.statusCode,
		ApnsID:       r.header("apns-id"),
		ApnsUniqueID: r.header("apns-unique-id"),
	}
	if r.statusCode == 200 {
		resp.Accepted = true
		return resp
	}
	resp.RejectionReason, resp.TokenInvalidationTimestamp = parseErrorBody(r.body)
	return resp
}

const broadcastPathPrefix = "/4/broadcasts/apps/"

func buildBroadcastHeaders(n *BroadcastNotification) (map[string]string, error) {
	if n.BundleID == "" || contains(n.BundleID, '/') {
		return nil, fmt.Errorf("apnskit: invalid bundle ID %q", n.BundleID)
	}
	if n.ChannelID == "" {
		return nil, fmt.Errorf("apnskit: broadcast notifications require a channel ID")
	}
	exp := n.Expiration
	if exp == nil {
		exp = DeliverOnce
	}
	priority := n.Priority
	if priority == 0 {
		priority = Immediate
	}
	h := map[string]string{
		":method":         "POST",
		":path":           broadcastPathPrefix + n.BundleID,
		"apns-channel-id": n.ChannelID,
		"apns-push-type":  string(PushTypeLiveActivity),
		"apns-expiration": exp.headerValue(),
		"apns-priority":   strconv.Itoa(int(priority)),
	}
	if n.ApnsRequestID != "" {
		h["apns-request-id"] = n.ApnsRequestID
	}
	return h, nil
}

func parseBroadcastResponse(n *BroadcastNotification, r *rawResponse) *BroadcastResponse {
	resp := &BroadcastResponse{
		Notification:  n,
		StatusCode:    r.statusCode,
		ApnsRequestID: r.header("apns-request-id"),
		ApnsUniqueID:  r.header("apns-unique-id"),
	}
	if r.statusCode == 200 {
		resp.Accepted = true
		return resp
	}
	resp.RejectionReason, _ = parseErrorBody(r.body)
	return resp
}

func contains(s string, c byte) bool {
	for i := 0; i < len(s); i++ {
		if s[i] == c {
			return true
		}
	}
	return false
}
