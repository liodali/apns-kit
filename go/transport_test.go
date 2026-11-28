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
	"sync/atomic"
	"testing"
	"time"

	"golang.org/x/net/http2"
	"golang.org/x/net/http2/hpack"
)

// rawH2Server is a TLS HTTP/2 server built on raw frames so tests can control
// exactly what happens after a request is received: abrupt disconnects,
// GOAWAY with a chosen last-stream-ID, stalled replies, or silence.
type rawH2Server struct {
	ln       net.Listener
	requests atomic.Int64
	conns    atomic.Int64
}

// onRequest runs once per fully received request. connIdx is the zero-based
// connection index; streamID is the request's stream. The behavior may write
// frames and/or close conn. If conn stays open, the server keeps reading.
type rawBehavior func(t *testing.T, conn net.Conn, connIdx int, fr *http2.Framer, streamID uint32)

func startRawH2Server(t *testing.T, behavior rawBehavior) *rawH2Server {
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
	s := &rawH2Server{ln: ln}
	t.Cleanup(func() { ln.Close() })
	go func() {
		for {
			conn, err := ln.Accept()
			if err != nil {
				return
			}
			connIdx := int(s.conns.Add(1)) - 1
			go s.serve(t, conn, connIdx, behavior)
		}
	}()
	return s
}

func (s *rawH2Server) serve(t *testing.T, conn net.Conn, connIdx int, behavior rawBehavior) {
	defer conn.Close()
	preface := make([]byte, len(http2.ClientPreface))
	if _, err := io.ReadFull(conn, preface); err != nil {
		return
	}
	fr := http2.NewFramer(conn, conn)
	if err := fr.WriteSettings(); err != nil {
		return
	}
	openStreams := map[uint32]bool{}
	for {
		f, err := fr.ReadFrame()
		if err != nil {
			return
		}
		switch f := f.(type) {
		case *http2.SettingsFrame:
			if !f.IsAck() {
				if err := fr.WriteSettingsAck(); err != nil {
					return
				}
			}
		case *http2.HeadersFrame:
			openStreams[f.StreamID] = true
			if f.StreamEnded() {
				s.requests.Add(1)
				behavior(t, conn, connIdx, fr, f.StreamID)
			}
		case *http2.DataFrame:
			if f.StreamEnded() && openStreams[f.StreamID] {
				delete(openStreams, f.StreamID)
				s.requests.Add(1)
				behavior(t, conn, connIdx, fr, f.StreamID)
			}
		}
	}
}

func (s *rawH2Server) opts(t *testing.T) ClientOptions {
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

// writeRawResponse sends a complete reply (HEADERS with END_STREAM).
func writeRawResponse(fr *http2.Framer, streamID uint32, status string, extra [][2]string) error {
	var buf bytes.Buffer
	enc := hpack.NewEncoder(&buf)
	_ = enc.WriteField(hpack.HeaderField{Name: ":status", Value: status})
	for _, kv := range extra {
		_ = enc.WriteField(hpack.HeaderField{Name: kv[0], Value: kv[1]})
	}
	return fr.WriteHeaders(http2.HeadersFrameParam{
		StreamID:      streamID,
		BlockFragment: buf.Bytes(),
		EndHeaders:    true,
		EndStream:     true,
	})
}

// F1: a disconnect after the server processed a channel creation must surface
// an ambiguous outcome and must NOT replay the creation on a new connection.
func TestDisconnectAfterProcessingIsNotReplayed(t *testing.T) {
	s := startRawH2Server(t, func(t *testing.T, conn net.Conn, connIdx int, fr *http2.Framer, streamID uint32) {
		// The request was fully received (processed); drop the connection
		// without replying.
		conn.Close()
	})
	cm, err := NewChannelManagementClient(s.opts(t))
	if err != nil {
		t.Fatal(err)
	}
	defer cm.Close()

	_, err = cm.CreateChannel(context.Background(), testTopic, NoMessageStored, "")
	if !errors.Is(err, ErrDeliveryUnknown) {
		t.Fatalf("expected ErrDeliveryUnknown, got %v", err)
	}
	time.Sleep(300 * time.Millisecond)
	if n := s.requests.Load(); n != 1 {
		t.Fatalf("creation was replayed: server saw %d requests, want 1", n)
	}
}

// F1: GOAWAY whose last-stream-ID is below the request's stream ID proves the
// request was not processed; the client retries it on a new connection.
func TestGoAwayUnprocessedStreamIsRetried(t *testing.T) {
	s := startRawH2Server(t, func(t *testing.T, conn net.Conn, connIdx int, fr *http2.Framer, streamID uint32) {
		if connIdx == 0 {
			// last-stream-ID 0: stream 1 was not processed.
			_ = fr.WriteGoAway(0, http2.ErrCodeNo, nil)
			conn.Close()
			return
		}
		if err := writeRawResponse(fr, streamID, "201", [][2]string{
			{"apns-channel-id", "channel-123"},
			{"apns-request-id", "123e4567-e89b-12d3-a456-4266554400a0"},
		}); err != nil {
			t.Errorf("writing response: %v", err)
		}
	})
	cm, err := NewChannelManagementClient(s.opts(t))
	if err != nil {
		t.Fatal(err)
	}
	defer cm.Close()

	created, err := cm.CreateChannel(context.Background(), testTopic, NoMessageStored, "")
	if err != nil {
		t.Fatalf("expected retry to succeed, got %v", err)
	}
	if created.ChannelID != "channel-123" {
		t.Fatalf("unexpected channel ID %q", created.ChannelID)
	}
	if n := s.requests.Load(); n != 2 {
		t.Fatalf("expected exactly 2 requests (original + retry), saw %d", n)
	}
}

// F1: GOAWAY whose last-stream-ID covers the request does NOT prove it was
// unprocessed; a subsequent disconnect is an ambiguous outcome, not a retry.
func TestGoAwayCoveringStreamIsAmbiguous(t *testing.T) {
	s := startRawH2Server(t, func(t *testing.T, conn net.Conn, connIdx int, fr *http2.Framer, streamID uint32) {
		// last-stream-ID 1 covers stream 1: it may have been processed.
		_ = fr.WriteGoAway(streamID, http2.ErrCodeNo, nil)
		conn.Close()
	})
	cm, err := NewChannelManagementClient(s.opts(t))
	if err != nil {
		t.Fatal(err)
	}
	defer cm.Close()

	_, err = cm.CreateChannel(context.Background(), testTopic, NoMessageStored, "")
	if !errors.Is(err, ErrDeliveryUnknown) {
		t.Fatalf("expected ErrDeliveryUnknown, got %v", err)
	}
	time.Sleep(300 * time.Millisecond)
	if n := s.requests.Load(); n != 1 {
		t.Fatalf("ambiguous creation was replayed: server saw %d requests, want 1", n)
	}
}

// F3: cancelling while waiting for response headers aborts promptly, surfaces
// the cancellation error, and does not replay the request.
func TestCancelWhileAwaitingHeaders(t *testing.T) {
	received := make(chan struct{}, 1)
	s := startRawH2Server(t, func(t *testing.T, conn net.Conn, connIdx int, fr *http2.Framer, streamID uint32) {
		// Stay silent: no reply, connection stays open.
		select {
		case received <- struct{}{}:
		default:
		}
	})
	c, err := NewClient(s.opts(t))
	if err != nil {
		t.Fatal(err)
	}
	defer c.Close()

	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	errCh := make(chan error, 1)
	go func() {
		_, err := c.SendNotification(ctx, &Notification{Token: testDeviceToken, Topic: testTopic, Payload: "{}"})
		errCh <- err
	}()
	select {
	case <-received:
	case <-time.After(5 * time.Second):
		t.Fatal("server never received the request")
	}
	cancel()
	select {
	case err := <-errCh:
		if !errors.Is(err, context.Canceled) {
			t.Fatalf("expected context.Canceled, got %v", err)
		}
	case <-time.After(2 * time.Second):
		t.Fatal("cancellation did not abort the round trip promptly")
	}
	time.Sleep(200 * time.Millisecond)
	if n := s.requests.Load(); n != 1 {
		t.Fatalf("cancelled request was replayed: server saw %d requests, want 1", n)
	}
}

// F3: cancelling while reading a stalled response body aborts promptly and
// surfaces the cancellation error.
func TestCancelWhileReadingBody(t *testing.T) {
	received := make(chan struct{}, 1)
	s := startRawH2Server(t, func(t *testing.T, conn net.Conn, connIdx int, fr *http2.Framer, streamID uint32) {
		// Send headers promising a body, then stall: no DATA, no END_STREAM.
		var buf bytes.Buffer
		enc := hpack.NewEncoder(&buf)
		_ = enc.WriteField(hpack.HeaderField{Name: ":status", Value: "200"})
		_ = enc.WriteField(hpack.HeaderField{Name: "content-length", Value: "100"})
		if err := fr.WriteHeaders(http2.HeadersFrameParam{
			StreamID:      streamID,
			BlockFragment: buf.Bytes(),
			EndHeaders:    true,
		}); err != nil {
			t.Errorf("writing headers: %v", err)
		}
		select {
		case received <- struct{}{}:
		default:
		}
	})
	c, err := NewClient(s.opts(t))
	if err != nil {
		t.Fatal(err)
	}
	defer c.Close()

	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	errCh := make(chan error, 1)
	go func() {
		_, err := c.SendNotification(ctx, &Notification{Token: testDeviceToken, Topic: testTopic, Payload: "{}"})
		errCh <- err
	}()
	select {
	case <-received:
	case <-time.After(5 * time.Second):
		t.Fatal("server never received the request")
	}
	cancel()
	select {
	case err := <-errCh:
		if !errors.Is(err, context.Canceled) {
			t.Fatalf("expected context.Canceled, got %v", err)
		}
	case <-time.After(2 * time.Second):
		t.Fatal("cancellation did not abort the body read promptly")
	}
}
