package apnskit

import "log/slog"

// Logger receives log messages from a client. *slog.Logger satisfies it via
// SlogLogger; the default is silent.
type Logger interface {
	Debug(msg string, args ...any)
	Info(msg string, args ...any)
	Warn(msg string, args ...any)
	Error(msg string, args ...any)
}

type noopLogger struct{}

func (noopLogger) Debug(string, ...any) {}
func (noopLogger) Info(string, ...any)  {}
func (noopLogger) Warn(string, ...any)  {}
func (noopLogger) Error(string, ...any) {}

// SlogLogger adapts a *slog.Logger to Logger.
type SlogLogger struct{ L *slog.Logger }

func (s SlogLogger) Debug(msg string, args ...any) { s.L.Debug(msg, args...) }
func (s SlogLogger) Info(msg string, args ...any)  { s.L.Info(msg, args...) }
func (s SlogLogger) Warn(msg string, args ...any)  { s.L.Warn(msg, args...) }
func (s SlogLogger) Error(msg string, args ...any) { s.L.Error(msg, args...) }

// Metrics receives metrics about a client's behavior. All methods have no-op
// defaults via NoopMetrics.
type Metrics interface {
	NotificationSent(topic string)
	NotificationAcknowledged(resp *Response, latency int64)
	BroadcastAcknowledged(resp *BroadcastResponse, latency int64)
	WriteFailure(topic string)
	ConnectionAdded()
	ConnectionRemoved()
	ConnectionCreationFailed()
	// NotificationRejected reports a gateway rejection (status and APNs reason).
	NotificationRejected(status int, reason string)
	// AcquisitionOverload reports an acquisition rejected because the queue was
	// full (X1).
	AcquisitionOverload()
}

// NoopMetrics discards all metrics.
type NoopMetrics struct{}

func (NoopMetrics) NotificationSent(string)                  {}
func (NoopMetrics) NotificationAcknowledged(*Response, int64) {}
func (NoopMetrics) BroadcastAcknowledged(*BroadcastResponse, int64) {}
func (NoopMetrics) WriteFailure(string)                      {}
func (NoopMetrics) ConnectionAdded()                         {}
func (NoopMetrics) ConnectionRemoved()                       {}
func (NoopMetrics) ConnectionCreationFailed()                {}
func (NoopMetrics) NotificationRejected(int, string)         {}
func (NoopMetrics) AcquisitionOverload()                     {}
