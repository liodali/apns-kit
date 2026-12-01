package apnskit

import (
	"bytes"
	"context"
	"crypto/tls"
	"errors"
	"io"
	"net"
	"os"
	"strconv"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"golang.org/x/net/http2"
	"golang.org/x/net/http2/hpack"
)

// stallServer accepts many concurrent streams on one connection and holds each
// reply until release is closed. It records the peak number of simultaneously
// active streams so tests can assert the client-side admission cap (B1/B2).
type stallServer struct {
	ln       net.Listener
	active   atomic.Int64
	peak     atomic.Int64
	requests atomic.Int64
	release  chan struct{}
	releaseOnce sync.Once
}

func (s *stallServer) releaseAll() { s.releaseOnce.Do(func() { close(s.release) }) }

func startStallServer(t *testing.T) *stallServer {
	t.Helper()
	cert, err := tls.LoadX509KeyPair("testdata/server.pem", "testdata/server.key")
	if err != nil {
		t.Fatal(err)
	}
	ln, err := tls.Listen("tcp", "127.0.0.1:0", &tls.Config{
		Certificates: []tls.Certificate{cert},
		NextProtos:   []string{"h2"},
		MinVersion:   tls.VersionTLS12,
	})
	if err != nil {
		t.Fatal(err)
	}
	s := &stallServer{ln: ln, release: make(chan struct{})}
	t.Cleanup(func() { s.releaseAll(); ln.Close() })
	go func() {
		for {
			conn, err := ln.Accept()
			if err != nil {
				return
			}
			go s.serve(conn)
		}
	}()
	return s
}

func (s *stallServer) serve(conn net.Conn) {
	defer conn.Close()
	preface := make([]byte, len(http2.ClientPreface))
	if _, err := io.ReadFull(conn, preface); err != nil {
		return
	}
	fr := http2.NewFramer(conn, conn)
	var wmu sync.Mutex
	var buf bytes.Buffer
	enc := hpack.NewEncoder(&buf)
	_ = fr.WriteSettings()
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	open := map[uint32]bool{}
	admit := func(id uint32) {
		s.requests.Add(1)
		cur := s.active.Add(1)
		for {
			p := s.peak.Load()
			if cur <= p || s.peak.CompareAndSwap(p, cur) {
				break
			}
		}
		go func() {
			select {
			case <-s.release:
			case <-ctx.Done():
				return
			}
			wmu.Lock()
			buf.Reset()
			_ = enc.WriteField(hpack.HeaderField{Name: ":status", Value: "200"})
			_ = fr.WriteHeaders(http2.HeadersFrameParam{
				StreamID: id, BlockFragment: buf.Bytes(), EndHeaders: true, EndStream: true,
			})
			wmu.Unlock()
			s.active.Add(-1)
		}()
	}
	for {
		f, err := fr.ReadFrame()
		if err != nil {
			return
		}
		switch f := f.(type) {
		case *http2.SettingsFrame:
			if !f.IsAck() {
				wmu.Lock()
				_ = fr.WriteSettingsAck()
				wmu.Unlock()
			}
		case *http2.HeadersFrame:
			open[f.StreamID] = true
			if f.StreamEnded() {
				admit(f.StreamID)
			}
		case *http2.DataFrame:
			if f.StreamEnded() && open[f.StreamID] {
				delete(open, f.StreamID)
				admit(f.StreamID)
			}
		case *http2.RSTStreamFrame:
			delete(open, f.StreamID)
		}
	}
}

func (s *stallServer) opts(t *testing.T) ClientOptions {
	t.Helper()
	caPEM, err := os.ReadFile("testdata/ca.pem")
	if err != nil {
		t.Fatal(err)
	}
	key, err := LoadSigningKeyPKCS8File("testdata/AuthKey_TESTKEY123.p8", "TEAMID1234", "TESTKEY123")
	if err != nil {
		t.Fatal(err)
	}
	host, portStr, _ := net.SplitHostPort(s.ln.Addr().String())
	port, _ := strconv.Atoi(portStr)
	return ClientOptions{
		Host:                      host,
		Port:                      port,
		SigningKey:                key,
		TrustedServerCertificates: [][]byte{caPEM},
		CloseAfterIdle:            -1,
	}
}

// waitRequests polls until the server has received n requests.
func (s *stallServer) waitRequests(t *testing.T, n int64) {
	t.Helper()
	deadline := time.Now().Add(3 * time.Second)
	for time.Now().Before(deadline) {
		if s.requests.Load() >= n {
			return
		}
		time.Sleep(time.Millisecond)
	}
	t.Fatalf("timed out waiting for %d requests (got %d)", n, s.requests.Load())
}

func testNotification() *Notification {
	return &Notification{Token: testDeviceToken, Topic: testTopic, Payload: "{}"}
}

// B1: concurrent admission must never exceed the configured per-connection cap.
// With the old check-then-increment race, many goroutines could all observe a
// below-cap count and then all increment, overshooting the limit.
func TestStreamAdmissionAtomic(t *testing.T) {
	s := startStallServer(t)
	opts := s.opts(t)
	opts.ConcurrentConnections = 1
	opts.MaxConcurrentStreams = 3
	c, err := NewClient(opts)
	if err != nil {
		t.Fatal(err)
	}
	defer c.Close()

	const n = 16
	var wg sync.WaitGroup
	for i := 0; i < n; i++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
			defer cancel()
			_, _ = c.SendNotification(ctx, testNotification())
		}()
	}
	// Exactly cap streams may be active at once; the rest wait for capacity.
	s.waitRequests(t, 3)
	if got := s.peak.Load(); got > 3 {
		t.Fatalf("peak concurrent streams = %d, want <= 3", got)
	}
	s.releaseAll()
	wg.Wait()
	if got := s.peak.Load(); got > 3 {
		t.Fatalf("peak concurrent streams = %d after drain, want <= 3", got)
	}
}

// B2: a single saturated connection must make the next request wait for capacity
// and then succeed — not fail with a not-usable error or exhaust retries.
func TestSaturatedConnectionWaitsForCapacity(t *testing.T) {
	s := startStallServer(t)
	opts := s.opts(t)
	opts.ConcurrentConnections = 1
	opts.MaxConcurrentStreams = 1
	c, err := NewClient(opts)
	if err != nil {
		t.Fatal(err)
	}
	defer c.Close()

	first := make(chan error, 1)
	go func() {
		_, err := c.SendNotification(context.Background(), testNotification())
		first <- err
	}()
	s.waitRequests(t, 1)

	second := make(chan error, 1)
	go func() {
		ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancel()
		_, err := c.SendNotification(ctx, testNotification())
		second <- err
	}()
	// The second request must still be pending (waiting), not failed.
	select {
	case err := <-second:
		t.Fatalf("second request settled while connection saturated: %v", err)
	case <-time.After(100 * time.Millisecond):
	}
	s.releaseAll()
	if err := <-first; err != nil {
		t.Fatalf("first request: %v", err)
	}
	if err := <-second; err != nil {
		t.Fatalf("second request should succeed after capacity release: %v", err)
	}
}

// B2: with spare capacity on another connection, the pool uses it instead of
// queueing behind a saturated connection.
func TestSpareCapacityOnSecondConnection(t *testing.T) {
	s := startStallServer(t)
	opts := s.opts(t)
	opts.ConcurrentConnections = 2
	opts.MaxConcurrentStreams = 1
	c, err := NewClient(opts)
	if err != nil {
		t.Fatal(err)
	}
	defer c.Close()

	errs := make(chan error, 3)
	for i := 0; i < 2; i++ {
		go func() { errs <- sendErr(c) }()
	}
	// Two connections each hold one stream.
	s.waitRequests(t, 2)
	go func() { errs <- sendErr(c) }()
	// Third waits (both connections full, at connection capacity).
	select {
	case err := <-errs:
		t.Fatalf("a request settled while both connections saturated: %v", err)
	case <-time.After(100 * time.Millisecond):
	}
	s.releaseAll()
	for i := 0; i < 3; i++ {
		if err := <-errs; err != nil {
			t.Fatalf("request %d: %v", i, err)
		}
	}
}

func sendErr(c *Client) error {
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	_, err := c.SendNotification(ctx, testNotification())
	return err
}

// B2: an all-full pool with a bounded queue returns an explicit overload result
// rather than growing without limit or busy-looping on a saturated connection.
func TestAllFullPoolOverload(t *testing.T) {
	s := startStallServer(t)
	opts := s.opts(t)
	opts.ConcurrentConnections = 1
	opts.MaxConcurrentStreams = 1
	opts.MaxQueuedRequests = 1
	c, err := NewClient(opts)
	if err != nil {
		t.Fatal(err)
	}
	defer c.Close()

	go func() { _, _ = c.SendNotification(context.Background(), testNotification()) }()
	s.waitRequests(t, 1)

	// Two more acquisitions race for the single queue slot: one waits, one is
	// rejected with ErrOverload.
	results := make(chan error, 2)
	for i := 0; i < 2; i++ {
		go func() { results <- sendErr(c) }()
	}
	var overload, waiting int
	for i := 0; i < 2; i++ {
		// Collect the immediate overload rejection; the waiter stays pending.
		select {
		case err := <-results:
			if errors.Is(err, ErrOverload) {
				overload++
			} else if err != nil {
				t.Fatalf("unexpected error: %v", err)
			} else {
				waiting++
			}
		case <-time.After(300 * time.Millisecond):
			waiting++
		}
	}
	if overload != 1 {
		t.Fatalf("expected exactly one ErrOverload, got %d", overload)
	}
	s.releaseAll()
	// The queued acquisition completes after capacity is released.
	deadline := time.After(3 * time.Second)
	for {
		select {
		case err := <-results:
			if err != nil {
				t.Fatalf("queued request: %v", err)
			}
			return
		case <-deadline:
			t.Fatal("queued request never completed after release")
		}
	}
}

// B2: cancelling a waiting acquisition settles it promptly with the context
// error and releases its queue slot.
func TestWaitingAcquisitionCancellation(t *testing.T) {
	s := startStallServer(t)
	opts := s.opts(t)
	opts.ConcurrentConnections = 1
	opts.MaxConcurrentStreams = 1
	c, err := NewClient(opts)
	if err != nil {
		t.Fatal(err)
	}
	defer c.Close()

	go func() { _, _ = c.SendNotification(context.Background(), testNotification()) }()
	s.waitRequests(t, 1)

	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan error, 1)
	go func() { _, err := c.SendNotification(ctx, testNotification()); done <- err }()
	time.Sleep(50 * time.Millisecond) // let it queue
	cancel()
	select {
	case err := <-done:
		if !errors.Is(err, context.Canceled) {
			t.Fatalf("expected context.Canceled, got %v", err)
		}
	case <-time.After(2 * time.Second):
		t.Fatal("cancelled waiting acquisition did not settle")
	}
	s.releaseAll()
}

// B2: closing the client settles waiting acquisitions with ErrClientClosed.
func TestWaitingAcquisitionClose(t *testing.T) {
	s := startStallServer(t)
	opts := s.opts(t)
	opts.ConcurrentConnections = 1
	opts.MaxConcurrentStreams = 1
	// Bound graceful shutdown so Close aborts the stalled in-flight request
	// instead of waiting for it forever.
	opts.GracefulShutdownTimeout = 200 * time.Millisecond
	c, err := NewClient(opts)
	if err != nil {
		t.Fatal(err)
	}

	go func() { _, _ = c.SendNotification(context.Background(), testNotification()) }()
	s.waitRequests(t, 1)

	done := make(chan error, 1)
	go func() { _, err := c.SendNotification(context.Background(), testNotification()); done <- err }()
	time.Sleep(50 * time.Millisecond) // let it queue
	c.Close()
	select {
	case err := <-done:
		if !errors.Is(err, ErrClientClosed) {
			t.Fatalf("expected ErrClientClosed, got %v", err)
		}
	case <-time.After(2 * time.Second):
		t.Fatal("waiting acquisition did not settle on close")
	}
	s.releaseAll()
}

// B7: a refused first attempt (known-unprocessed) is retried; the retry stalls,
// and the ORIGINAL request deadline must still cancel it. A controlled
// first-attempt delay creates a known gap so the test distinguishes the original
// expiry (~deadline) from a deadline restarted on retry (~deadline + delay).
func TestRefusedFirstAttemptStalledRetryUsesOriginalDeadline(t *testing.T) {
	const delay = 600 * time.Millisecond
	const deadline = 2 * time.Second
	var attempts int32
	stall := make(chan struct{})
	defer close(stall)
	s := startRawH2Server(t, func(t *testing.T, conn net.Conn, connIdx int, fr *http2.Framer, streamID uint32) {
		n := atomic.AddInt32(&attempts, 1)
		if n == 1 {
			// Controlled delay, then REFUSED_STREAM (never processed; client
			// retries on the same still-usable connection).
			time.Sleep(delay)
			_ = fr.WriteRSTStream(streamID, http2.ErrCodeRefusedStream)
			return
		}
		// Retry: stall until the test releases (longer than the deadline).
		<-stall
	})
	opts := s.opts(t)
	opts.ConcurrentConnections = 1
	c, err := NewClient(opts)
	if err != nil {
		t.Fatal(err)
	}
	defer c.Close()

	ctx, cancel := context.WithTimeout(context.Background(), deadline)
	defer cancel()
	start := time.Now()
	_, err = c.SendNotification(ctx, testNotification())
	elapsed := time.Since(start)
	if !errors.Is(err, context.DeadlineExceeded) {
		t.Fatalf("expected the original deadline to cancel the stalled retry, got %v", err)
	}
	if got := atomic.LoadInt32(&attempts); got != 2 {
		t.Fatalf("expected exactly one refused attempt + one retry, got %d", got)
	}
	// Original expiry is ~deadline; a restarted deadline would be ~deadline+delay.
	// The threshold sits between them (load shifts both, but the gap is the delay).
	if elapsed >= deadline+delay/2 {
		t.Fatalf("expiry %v suggests a restarted deadline, want ~%v", elapsed, deadline)
	}
}
