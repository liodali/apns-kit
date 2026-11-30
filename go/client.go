package apnskit

import (
	"context"
	"crypto/tls"
	"crypto/x509"
	"errors"
	"fmt"
	"strings"
	"sync"
	"time"
)

// ClientCredentials holds PEM certificate and key for certificate-based auth.
// Convert a PKCS#12 bundle with:
//
//	openssl pkcs12 -in push-cert.p12 -clcerts -nokeys -out cert.pem
//	openssl pkcs12 -in push-cert.p12 -nocerts -nodes -out key.pem
type ClientCredentials struct {
	CertificatePEM []byte
	PrivateKeyPEM  []byte
	// Passphrase is unsupported: encrypted private keys are not accepted.
	// Decrypt the key first (for example `openssl pkcs12 -in push-cert.p12
	// -nocerts -nodes -out key.pem`) and leave Passphrase empty. Setting a
	// non-empty Passphrase returns an error rather than silently ignoring it.
	//
	// Deprecated: encrypted keys are not supported; provide a decrypted key.
	Passphrase string
}

// ClientOptions configures a client. Provide exactly one of SigningKey or
// ClientCredentials.
type ClientOptions struct {
	Host string
	Port int // 0 uses the client's default

	SigningKey      *SigningKey
	TokenExpiration time.Duration // 0 uses DefaultTokenExpiration

	ClientCredentials *ClientCredentials

	// TrustedServerCertificates are PEM CA roots used to verify the server. When
	// set, they REPLACE the system trust store (only these roots are trusted);
	// when empty, the system roots are used. This is trust-store configuration,
	// not certificate/public-key pinning: adding a CA trusts any certificate it
	// signs. For true pinning, use TLSConfig with a custom verification callback.
	TrustedServerCertificates [][]byte
	// TLSConfig, when set, builds the tls.Config for each new connection
	// (e.g. to rotate certificates). It takes precedence over the credential fields.
	TLSConfig func() *tls.Config

	ConcurrentConnections   int // 0 uses 1
	ConnectionTimeout       time.Duration
	CloseAfterIdle          time.Duration // negative disables; 0 uses DefaultCloseAfterIdle
	GracefulShutdownTimeout time.Duration

	// MaxQueuedRequests bounds how many acquisitions may wait for a connection at
	// once (X1). 0 means unbounded. When the queue is full, acquire returns
	// ErrOverload instead of growing an unbounded hidden queue.
	MaxQueuedRequests int
	// AcquireTimeout bounds how long an acquisition waits for a connection (X1),
	// including queue time and dialing. 0 means no deadline; on expiry the
	// acquisition returns context.DeadlineExceeded.
	AcquireTimeout time.Duration

	// MaxResponseBodySize caps the reply body read into memory (X1). 0 uses
	// DefaultMaxResponseBodySize.
	MaxResponseBodySize int64

	// MaxConcurrentStreams caps concurrent in-flight streams per connection (X1).
	// 0 relies on the peer's stream limit only.
	MaxConcurrentStreams int64

	SocketFactory SocketFactory
	Logger        Logger
	Metrics       Metrics
}

const maxRetriesForUnprocessed = 3

// Client is an HTTP/2 client for APNs. Clients are long-lived and safe to share.
type Client struct {
	pool    *pool
	logger  Logger
	metrics Metrics

	mu     sync.Mutex
	closed bool
}

// NewClient builds a client for the notification gateway (default port 443).
func NewClient(opts ClientOptions) (*Client, error) {
	return newClient(opts, DefaultAPNSPort)
}

func newClient(opts ClientOptions, defaultPort int) (*Client, error) {
	if opts.Host == "" {
		return nil, fmt.Errorf("apnskit: no APNs server address specified")
	}
	if opts.Port < 0 || opts.Port > 65535 {
		return nil, fmt.Errorf("apnskit: Port must be between 1 and 65535 (0 uses the default)")
	}
	if opts.SigningKey == nil && opts.ClientCredentials == nil {
		return nil, fmt.Errorf("apnskit: provide a signing key or TLS credentials")
	}
	if opts.SigningKey != nil && opts.ClientCredentials != nil {
		return nil, fmt.Errorf("apnskit: provide a signing key or TLS credentials, not both")
	}
	capacity := opts.ConcurrentConnections
	if capacity == 0 {
		capacity = 1
	}
	if capacity < 1 {
		return nil, fmt.Errorf("apnskit: ConcurrentConnections must be positive")
	}
	logger := opts.Logger
	if logger == nil {
		logger = noopLogger{}
	}
	metrics := opts.Metrics
	if metrics == nil {
		metrics = NoopMetrics{}
	}
	port := opts.Port
	if port == 0 {
		port = defaultPort
	}
	closeAfterIdle := opts.CloseAfterIdle
	if closeAfterIdle == 0 {
		closeAfterIdle = DefaultCloseAfterIdle
	}
	tokenExpiration := opts.TokenExpiration
	if tokenExpiration == 0 {
		tokenExpiration = DefaultTokenExpiration
	}

	var tokenProvider *TokenProvider
	if opts.SigningKey != nil {
		tokenProvider = NewTokenProvider(opts.SigningKey, tokenExpiration)
	}

	tlsConfig := opts.TLSConfig
	if tlsConfig == nil {
		built, err := buildTLSConfig(opts)
		if err != nil {
			return nil, err
		}
		tlsConfig = func() *tls.Config { return built.Clone() }
	}

	connOpts := connectionOptions{
		host:                    opts.Host,
		port:                    port,
		tlsConfig:               tlsConfig,
		connectionTimeout:       opts.ConnectionTimeout,
		closeAfterIdle:          closeAfterIdle,
		gracefulShutdownTimeout: opts.GracefulShutdownTimeout,
		tokenProvider:           tokenProvider,
		socketFactory:           opts.SocketFactory,
		logger:                  logger,
		maxResponseBodyBytes:    opts.MaxResponseBodySize,
		maxConcurrentStreams:    opts.MaxConcurrentStreams,
	}

	p := newPool(func(ctx context.Context) (*connection, error) {
		c, err := dialConnection(ctx, connOpts)
		if err != nil {
			metrics.ConnectionCreationFailed()
			return nil, err
		}
		metrics.ConnectionAdded()
		// Balance every addition with exactly one removal, including shutdown
		// and rejected late connections (G4).
		c.onClose(func() { metrics.ConnectionRemoved() })
		return c, nil
	}, capacity, logger)
	p.maxQueued = opts.MaxQueuedRequests
	p.acquireTimeout = opts.AcquireTimeout

	return &Client{pool: p, logger: logger, metrics: metrics}, nil
}

func buildTLSConfig(opts ClientOptions) (*tls.Config, error) {
	cfg := &tls.Config{
		MinVersion: tls.VersionTLS12,
		NextProtos: []string{"h2"},
		ServerName: opts.Host,
	}
	if len(opts.TrustedServerCertificates) > 0 {
		pool := x509.NewCertPool()
		for _, pem := range opts.TrustedServerCertificates {
			if !pool.AppendCertsFromPEM(pem) {
				return nil, fmt.Errorf("apnskit: could not parse a trusted certificate")
			}
		}
		cfg.RootCAs = pool
	}
	if opts.ClientCredentials != nil {
		if opts.ClientCredentials.Passphrase != "" {
			return nil, fmt.Errorf("apnskit: encrypted private keys are not supported; decrypt the key first (openssl pkcs12 ... -nodes) and leave Passphrase empty")
		}
		cert, err := tls.X509KeyPair(opts.ClientCredentials.CertificatePEM, opts.ClientCredentials.PrivateKeyPEM)
		if err != nil {
			return nil, fmt.Errorf("apnskit: could not load client credentials: %w", err)
		}
		cfg.Certificates = []tls.Certificate{cert}
	}
	return cfg, nil
}

// Close gracefully shuts down the client, closing all connections.
func (c *Client) Close() {
	c.mu.Lock()
	if c.closed {
		c.mu.Unlock()
		return
	}
	c.closed = true
	c.mu.Unlock()
	c.logger.Info("shutting down APNs client")
	c.pool.close()
}

// IsClosed reports whether Close has been called.
func (c *Client) IsClosed() bool {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.closed
}

func (c *Client) request(ctx context.Context, headers map[string]string, body []byte, onWritten func()) (*rawResponse, error) {
	if c.IsClosed() {
		return nil, ErrClientClosed
	}
	for attempt := 0; ; attempt++ {
		conn, err := c.pool.acquire(ctx)
		if err != nil {
			if errors.Is(err, ErrOverload) {
				c.metrics.AcquisitionOverload()
			}
			if c.IsClosed() && (errors.Is(err, ErrPoolClosed) || errors.Is(err, ErrConnectionNotUsable)) {
				return nil, ErrClientClosed
			}
			return nil, err
		}
		resp, err := conn.request(ctx, headers, body, onWritten)
		if err == nil {
			return resp, nil
		}
		if errors.Is(err, ErrStreamSaturated) {
			// Healthy connection at its stream cap (B2): re-acquire so the pool
			// can wait for capacity or use another connection. This does not
			// consume the unprocessed-retry budget, mark the connection dead, or
			// replay the request; it is bounded by the caller's context and the
			// pool's acquisition deadline.
			attempt--
			if ctxErr := ctx.Err(); ctxErr != nil {
				return nil, ctxErr
			}
			continue
		}
		// Retry only failures that prove the request was not processed
		// (refused stream, GOAWAY above last-stream-ID, connection closing
		// before submission). Ambiguous outcomes (ErrDeliveryUnknown) and
		// cancellation are returned to the caller untouched.
		unprocessed := errors.Is(err, ErrRefusedStream) || errors.Is(err, ErrConnectionNotUsable)
		if unprocessed && !c.IsClosed() && attempt < maxRetriesForUnprocessed {
			c.logger.Debug("request not processed; retrying", "error", err)
			continue
		}
		if c.IsClosed() && (errors.Is(err, ErrConnectionNotUsable) || errors.Is(err, ErrPoolClosed)) {
			return nil, ErrClientClosed
		}
		return nil, err
	}
}

// SendNotification sends a push notification. It resolves with the gateway's
// accept/reject decision. Rejection handling depends on the status: 400/404/
// 405/410/413 rejections are permanent for the unchanged notification; 403
// calls for fixing authentication (an expired provider token is refreshed
// automatically); 429 means throttling (back off, then retry); 500 and 503 are
// transient (retry later).
//
// An error means the request did not complete. ErrRefusedStream and
// ErrConnectionNotUsable are known-unprocessed and retried automatically;
// ErrDeliveryUnknown means APNs may have processed the request, so resending
// may duplicate delivery.
func (c *Client) SendNotification(ctx context.Context, n *Notification) (*Response, error) {
	if c.IsClosed() {
		return nil, ErrClientClosed
	}
	// Send-boundary validation: mutable fields must not yield an invalid Live
	// Activity. Enforce the full supported invariants — priority and topic suffix
	// — before network submission (M4, B5).
	if n.PushType == PushTypeLiveActivity {
		if n.Priority != Immediate && n.Priority != ConservePower {
			return nil, fmt.Errorf("apnskit: Live Activity notifications must use priority 5 or 10")
		}
		if !strings.HasSuffix(n.Topic, LiveActivityTopicSuffix) {
			return nil, fmt.Errorf("apnskit: Live Activity topic must end with %q", LiveActivityTopicSuffix)
		}
	}
	start := time.Now()
	raw, err := c.request(ctx, buildNotificationHeaders(n), []byte(n.Payload), func() {
		c.metrics.NotificationSent(n.Topic)
	})
	if err != nil {
		c.metrics.WriteFailure(n.Topic)
		return nil, err
	}
	resp := parseNotificationResponse(n, raw)
	c.metrics.NotificationAcknowledged(resp, time.Since(start).Milliseconds())
	if !resp.Accepted {
		c.metrics.NotificationRejected(resp.StatusCode, resp.RejectionReason)
	}
	return resp, nil
}

// SendBroadcastNotification broadcasts a Live Activity update to a channel (iOS 18+).
func (c *Client) SendBroadcastNotification(ctx context.Context, n *BroadcastNotification) (*BroadcastResponse, error) {
	if c.IsClosed() {
		return nil, ErrClientClosed
	}
	headers, err := buildBroadcastHeaders(n)
	if err != nil {
		return nil, err
	}
	start := time.Now()
	raw, err := c.request(ctx, headers, []byte(n.Payload), func() {
		c.metrics.NotificationSent(n.BundleID)
	})
	if err != nil {
		c.metrics.WriteFailure(n.BundleID)
		return nil, err
	}
	resp := parseBroadcastResponse(n, raw)
	c.metrics.BroadcastAcknowledged(resp, time.Since(start).Milliseconds())
	return resp, nil
}
