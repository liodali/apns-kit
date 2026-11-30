package apnskit

import (
	"bytes"
	"context"
	"crypto/tls"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/url"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"golang.org/x/net/http2"
)

// SocketFactory opens the raw (pre-TLS) socket to the server, e.g. through a
// proxy. The connection wraps it in TLS itself.
type SocketFactory func(ctx context.Context, host string, port int) (net.Conn, error)

type connectionOptions struct {
	host                    string
	port                    int
	tlsConfig               func() *tls.Config
	connectionTimeout       time.Duration
	closeAfterIdle          time.Duration
	gracefulShutdownTimeout time.Duration
	tokenProvider           *TokenProvider
	socketFactory           SocketFactory
	logger                  Logger
	maxResponseBodyBytes    int64
	maxConcurrentStreams    int64
}

// DefaultMaxResponseBodySize caps the reply body read into memory (X1). APNs
// replies are tiny; this bounds memory against a misbehaving peer.
const DefaultMaxResponseBodySize int64 = 1 << 20

// connection is a single HTTP/2 connection to the APNs gateway. Notifications
// are multiplexed over it as concurrent streams.
type connection struct {
	tlsConn *tls.Conn
	cc      *http2.ClientConn
	opts    connectionOptions

	inFlight  atomic.Int64
	closing   atomic.Bool
	closed    chan struct{}
	closeOnce sync.Once

	mu             sync.Mutex
	idleTimer      *time.Timer
	closeListeners []func()

	// admissionMu makes the usability check and stream reservation atomic (B1).
	admissionMu sync.Mutex
	// onCapacityReleased is set by the pool to wake capacity waiters whenever a
	// stream reservation is released (B2).
	onCapacityReleased func()
}

func dialConnection(ctx context.Context, opts connectionOptions) (*connection, error) {
	parentCtx := ctx
	if opts.connectionTimeout > 0 {
		var cancel context.CancelFunc
		ctx, cancel = context.WithTimeout(ctx, opts.connectionTimeout)
		defer cancel()
	}

	var raw net.Conn
	var err error
	if opts.socketFactory != nil {
		raw, err = opts.socketFactory(ctx, opts.host, opts.port)
	} else {
		var d net.Dialer
		raw, err = d.DialContext(ctx, "tcp", net.JoinHostPort(opts.host, fmt.Sprint(opts.port)))
	}
	if err != nil {
		return nil, err
	}

	tlsConn := tls.Client(raw, opts.tlsConfig())
	if err := tlsConn.HandshakeContext(ctx); err != nil {
		raw.Close()
		if parentCtx.Err() != nil {
			return nil, parentCtx.Err()
		}
		if ctx.Err() != nil && opts.connectionTimeout > 0 {
			return nil, &ConnectionTimeoutError{Timeout: opts.connectionTimeout}
		}
		return nil, err
	}
	if proto := tlsConn.ConnectionState().NegotiatedProtocol; proto != "h2" {
		tlsConn.Close()
		return nil, fmt.Errorf("apnskit: server did not negotiate HTTP/2 via ALPN (got %q)", proto)
	}

	transport := &http2.Transport{}
	cc, err := transport.NewClientConn(tlsConn)
	if err != nil {
		tlsConn.Close()
		return nil, err
	}

	c := &connection{tlsConn: tlsConn, cc: cc, opts: opts, closed: make(chan struct{})}
	c.armIdleTimer()
	return c, nil
}

func (c *connection) usable() bool {
	return !c.closing.Load() && c.cc.CanTakeNewRequest()
}

// hasStreamCapacity reports whether the connection can admit another stream
// under the client-side cap (B2). A zero cap defers to the peer's stream limit.
func (c *connection) hasStreamCapacity() bool {
	return c.opts.maxConcurrentStreams <= 0 || c.inFlight.Load() < c.opts.maxConcurrentStreams
}

func (c *connection) onClose(fn func()) {
	c.mu.Lock()
	defer c.mu.Unlock()
	select {
	case <-c.closed:
		go fn()
	default:
		c.closeListeners = append(c.closeListeners, fn)
	}
}

func (c *connection) markClosed() {
	c.closeOnce.Do(func() {
		close(c.closed)
		c.mu.Lock()
		if c.idleTimer != nil {
			c.idleTimer.Stop()
		}
		listeners := c.closeListeners
		c.closeListeners = nil
		c.mu.Unlock()
		for _, fn := range listeners {
			fn()
		}
	})
}

// x/net/http2 aborts streams whose ID is above the peer's GOAWAY
// last-stream-ID with these unexported sentinels. Such streams are guaranteed
// by HTTP/2 to be unprocessed, so they are safe to retry. The errors are not
// exported, so match their messages; if a future x/net release changes them,
// the failure is classified as ambiguous (ErrDeliveryUnknown), which is the
// safe fallback.
const (
	http2GotGoAwayMessage    = "http2: Transport received Server's graceful shutdown GOAWAY"
	http2GoAwayErrCodePrefix = "http2: Transport received GOAWAY from server ErrCode:"
)

// request sends a request and returns the server's reply.
func (c *connection) request(ctx context.Context, headers map[string]string, body []byte, onWritten func()) (*rawResponse, error) {
	// Atomic admission (B1): the usability check and the stream reservation
	// happen under one lock so concurrent callers cannot exceed the cap.
	c.admissionMu.Lock()
	if !c.usable() {
		c.admissionMu.Unlock()
		return nil, ErrConnectionNotUsable
	}
	if c.opts.maxConcurrentStreams > 0 && c.inFlight.Load() >= c.opts.maxConcurrentStreams {
		c.admissionMu.Unlock()
		// Healthy but full (B2): distinct from a dead connection.
		return nil, ErrStreamSaturated
	}
	c.inFlight.Add(1)
	c.admissionMu.Unlock()

	// A slot is reserved; release it on every success/error/cancellation path and
	// wake pool capacity waiters (B2).
	released := false
	release := func() {
		if released {
			return
		}
		released = true
		c.inFlight.Add(-1)
		c.armIdleTimer()
		if fn := c.onCapacityReleased; fn != nil {
			fn()
		}
	}
	defer release()

	var authToken *AuthenticationToken
	if c.opts.tokenProvider != nil {
		tok, err := c.opts.tokenProvider.Token()
		if err != nil {
			return nil, err
		}
		authToken = tok
	}

	method := headers[":method"]
	path := headers[":path"]
	req := &http.Request{
		Method: method,
		URL:    &url.URL{Scheme: "https", Host: c.opts.host, Path: path},
		Host:   c.opts.host,
		Header: http.Header{},
		Proto:  "HTTP/2.0",
	}
	// Attach the caller's context so cancellation and deadlines abort the
	// round trip and the response-body read.
	req = req.WithContext(ctx)
	for k, v := range headers {
		if strings.HasPrefix(k, ":") {
			continue
		}
		req.Header.Set(k, v)
	}
	if authToken != nil {
		req.Header.Set("authorization", authToken.AuthorizationHeader())
	}
	if body != nil {
		req.Body = io.NopCloser(bytes.NewReader(body))
		req.ContentLength = int64(len(body))
	}

	c.clearIdleTimer()
	if onWritten != nil {
		onWritten()
	}

	resp, err := c.cc.RoundTrip(req)
	if err != nil {
		// Cancellation is the caller's decision, not a connection failure:
		// preserve it and leave the connection alone.
		if ctxErr := ctx.Err(); ctxErr != nil {
			return nil, ctxErr
		}
		var se http2.StreamError
		if errors.As(err, &se) && se.Code == http2.ErrCodeRefusedStream {
			// REFUSED_STREAM guarantees the server did not process the request.
			return nil, ErrRefusedStream
		}
		c.markClosed()
		if err.Error() == http2GotGoAwayMessage || strings.HasPrefix(err.Error(), http2GoAwayErrCodePrefix) {
			// GOAWAY: this stream's ID is above the peer's last-stream-ID, so
			// the request was not processed. Safe to retry elsewhere.
			return nil, ErrConnectionNotUsable
		}
		// Any other failure (I/O error, GOAWAY covering this stream, reset
		// after submission) may have happened after APNs processed the
		// request. The outcome is ambiguous; never replay automatically.
		return nil, fmt.Errorf("%w: %v", ErrDeliveryUnknown, err)
	}

	limit := c.opts.maxResponseBodyBytes
	if limit <= 0 {
		limit = DefaultMaxResponseBodySize
	}
	respBody, err := io.ReadAll(io.LimitReader(resp.Body, limit+1))
	resp.Body.Close()
	if err != nil {
		if ctxErr := ctx.Err(); ctxErr != nil {
			return nil, ctxErr
		}
		// Headers were received, so the request was processed; only the
		// reply body is missing.
		return nil, ErrStreamClosed
	}
	if int64(len(respBody)) > limit {
		return nil, ErrResponseTooLarge
	}

	raw := &rawResponse{statusCode: resp.StatusCode, headers: map[string]string{}, body: respBody}
	for k, v := range resp.Header {
		if len(v) > 0 {
			raw.headers[strings.ToLower(k)] = v[0]
		}
	}

	if authToken != nil && resp.StatusCode == 403 {
		if reason, _ := parseErrorBody(respBody); reason == "ExpiredProviderToken" {
			c.opts.logger.Warn("APNs reports the authentication token expired; closing connection")
			c.opts.tokenProvider.Invalidate(authToken)
			go c.close()
		}
	}
	return raw, nil
}

func (c *connection) close() {
	if c.closing.Swap(true) {
		return
	}
	c.clearIdleTimer()
	ctx := context.Background()
	if c.opts.gracefulShutdownTimeout > 0 {
		var cancel context.CancelFunc
		ctx, cancel = context.WithTimeout(ctx, c.opts.gracefulShutdownTimeout)
		defer cancel()
	}
	_ = c.cc.Shutdown(ctx)
	_ = c.tlsConn.Close()
	c.markClosed()
}

func (c *connection) armIdleTimer() {
	if c.opts.closeAfterIdle <= 0 || c.inFlight.Load() > 0 || c.closing.Load() {
		return
	}
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.idleTimer != nil {
		c.idleTimer.Stop()
	}
	c.idleTimer = time.AfterFunc(c.opts.closeAfterIdle, func() {
		c.opts.logger.Debug("closing idle APNs connection")
		c.close()
	})
}

func (c *connection) clearIdleTimer() {
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.idleTimer != nil {
		c.idleTimer.Stop()
		c.idleTimer = nil
	}
}
