package apnskit

import (
	"errors"
	"fmt"
	"time"
)

// Sentinel errors returned by the client. A send fails with an error only when
// the request did not complete; rejections resolve normally with Accepted=false.
//
// Retry safety differs by error:
//   - ErrRefusedStream and ErrConnectionNotUsable mean the request was known not
//     to have been processed; the client retries them automatically.
//   - ErrDeliveryUnknown means the request was submitted but no reply arrived;
//     APNs may have processed it. Resending may duplicate delivery.
//   - ErrStreamClosed means response headers arrived but the reply was
//     truncated; the request was processed.
var (
	ErrClientClosed        = errors.New("apnskit: client has been closed")
	ErrPoolClosed          = errors.New("apnskit: connection pool has closed")
	ErrConnectionNotUsable = errors.New("apnskit: connection is closing and can no longer send")
	ErrRefusedStream       = errors.New("apnskit: server refused the stream before processing it")
	ErrStreamClosed        = errors.New("apnskit: stream closed after response headers; the reply is incomplete")
	// ErrDeliveryUnknown reports an ambiguous outcome: the request was submitted
	// but the connection failed before a reply. APNs may or may not have
	// processed it, so it is never retried automatically; resending may
	// duplicate a notification or create a second channel.
	ErrDeliveryUnknown = errors.New("apnskit: request submitted but its outcome is unknown; it may have been processed")
	// ErrOverload reports that the acquisition queue is full (MaxQueuedRequests).
	// The request was not submitted; back off and retry later.
	ErrOverload = errors.New("apnskit: too many queued requests; the client is overloaded")
	// ErrResponseTooLarge reports a reply body exceeding MaxResponseBodySize (X1).
	ErrResponseTooLarge = errors.New("apnskit: response body exceeds the configured size limit")
	// ErrStreamSaturated reports a healthy connection that is at its client-side
	// stream cap (B2). It is distinct from ErrConnectionNotUsable: the connection
	// is alive and the pool should wait for capacity or use another connection,
	// not treat it as dead or replay the request.
	ErrStreamSaturated = errors.New("apnskit: connection is at its concurrent-stream capacity")
)

// ConnectionTimeoutError is returned when a connection is not established in time.
type ConnectionTimeoutError struct{ Timeout time.Duration }

func (e *ConnectionTimeoutError) Error() string {
	return fmt.Sprintf("apnskit: timed out after %s connecting to the APNs server", e.Timeout)
}

// ChannelManagementError is returned when APNs rejects a channel management
// request. Handling depends on the status: 400/403/404/405/410/413 rejections
// are permanent for the unchanged request (fix the request or credentials
// first); 429 means throttling (back off, then retry); 500 and 503 are
// transient service failures (retry later). Do not retry other rejections
// unchanged.
type ChannelManagementError struct {
	StatusCode    int
	Reason        string
	ApnsRequestID string
}

func (e *ChannelManagementError) Error() string {
	if e.Reason != "" {
		return fmt.Sprintf("apnskit: channel management rejected with status %d (%s)", e.StatusCode, e.Reason)
	}
	return fmt.Sprintf("apnskit: channel management rejected with status %d", e.StatusCode)
}

// RejectionReason maps the reason strings APNs sends to their HTTP status.
var RejectionReason = map[string]int{
	"BadChannelId":                400,
	"BadCollapseId":               400,
	"BadDeviceToken":              400,
	"BadExpirationDate":           400,
	"BadMessageId":                400,
	"BadPriority":                 400,
	"BadRequestParams":            400,
	"BadRequestPayload":           400,
	"BadTopic":                    400,
	"CannotCreateChannelConfig":   400,
	"ChannelNotRegistered":        400,
	"DeviceTokenNotForTopic":      400,
	"DuplicateHeaders":            400,
	"FeatureNotEnabled":           400,
	"IdleTimeout":                 400,
	"InvalidPushType":             400,
	"MissingChannelId":            400,
	"MissingDeviceToken":          400,
	"MissingPushType":             400,
	"MissingTopic":                400,
	"PayloadEmpty":                400,
	"TopicDisallowed":             400,
	"BadCertificate":              403,
	"BadCertificateEnvironment":   403,
	"ExpiredProviderToken":        403,
	"Forbidden":                   403,
	"InvalidProviderToken":        403,
	"MissingProviderToken":        403,
	"TopicMismatch":               403,
	"BadPath":                     404,
	"MethodNotAllowed":            405,
	"ExpiredToken":                410,
	"Unregistered":                410,
	"PayloadTooLarge":             413,
	"TooManyProviderTokenUpdates": 429,
	"TooManyRequests":             429,
	"InternalServerError":         500,
	"ServiceUnavailable":          503,
	"Shutdown":                    503,
}
