// Command server is the Go demo notification backend for apns-kit. It implements
// the shared contract (../contract/README.md) and imports the local apns-kit Go
// package for APNs transport and JWT signing.
package main

import (
	"context"
	"crypto/rand"
	"crypto/tls"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"net"
	"net/http"
	"os"
	"os/signal"
	"path/filepath"
	"regexp"
	"runtime"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"time"

	apns "github.com/liodali/apns-kit/go"
)

const language = "go"
const version = "0.1.0"

type config struct {
	host, port            string
	demoSecret            string
	mock                  bool
	mockFixtures          string
	keyPath, keyID, teamID, topic string
	production            bool
	maxBodyBytes          int64
	registrationTTL       time.Duration
	maxRegistrations      int
}

func envInt(name string, def int) int {
	if v := os.Getenv(name); v != "" {
		if n, err := strconv.Atoi(v); err == nil && n >= 0 {
			return n
		}
	}
	return def
}

func loadConfig() config {
	return config{
		host:             orDefault(os.Getenv("HOST"), "127.0.0.1"),
		port:             orDefault(os.Getenv("PORT"), "8080"),
		demoSecret:       os.Getenv("DEMO_SECRET"),
		mock:             os.Getenv("APNS_MOCK") == "1",
		mockFixtures:     orDefault(os.Getenv("APNS_MOCK_FIXTURES"), defaultFixtures()),
		keyPath:          os.Getenv("APNS_KEY_PATH"),
		keyID:            os.Getenv("APNS_KEY_ID"),
		teamID:           os.Getenv("APNS_TEAM_ID"),
		topic:            os.Getenv("APNS_TOPIC"),
		production:       os.Getenv("APNS_PRODUCTION") == "1",
		maxBodyBytes:     int64(envInt("MAX_BODY_BYTES", 65536)),
		registrationTTL:  time.Duration(envInt("REGISTRATION_TTL_SECONDS", 3600)) * time.Second,
		maxRegistrations: envInt("MAX_REGISTRATIONS", 1000),
	}
}

func orDefault(v, def string) string {
	if v == "" {
		return def
	}
	return v
}

// defaultFixtures resolves the repo's Go test fixtures relative to this source file.
func defaultFixtures() string {
	_, file, _, _ := runtime.Caller(0)
	return filepath.Join(filepath.Dir(file), "../../../go/testdata")
}

func newID() string {
	var b [16]byte
	_, _ = rand.Read(b[:])
	return hex.EncodeToString(b[:])
}

type registration struct {
	Kind      string    `json:"kind"`
	Token     string    `json:"-"`
	ExpiresAt time.Time `json:"expiresAt"`
}

type server struct {
	cfg          config
	mu           sync.Mutex
	registrations map[string]registration
	client       *apns.Client
	mock         *apns.MockServer
	httpSrv      *http.Server
}

var hexToken = regexp.MustCompile(`^[0-9a-fA-F]{64,}$`)

func writeJSON(w http.ResponseWriter, status int, v any) {
	body, _ := json.Marshal(v)
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	w.Write(body)
}

func writeErr(w http.ResponseWriter, status int, code, msg string) {
	writeJSON(w, status, map[string]any{"error": map[string]string{"code": code, "message": msg}})
}

func (s *server) prune() {
	now := time.Now()
	for id, r := range s.registrations {
		if !r.ExpiresAt.After(now) {
			delete(s.registrations, id)
		}
	}
}

func (s *server) getRegistration(id string) (registration, bool) {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.prune()
	r, ok := s.registrations[id]
	return r, ok
}

func (s *server) setupAPNs() error {
	if s.cfg.mock {
		fx := func(name string) string { return s.cfg.mockFixtures + "/" + name }
		cert, err := tls.LoadX509KeyPair(fx("server.pem"), fx("server.key"))
		if err != nil {
			return err
		}
		keyData, err := os.ReadFile(fx("AuthKey_TESTKEY123.p8"))
		if err != nil {
			return err
		}
		key, err := apns.LoadSigningKeyPKCS8(keyData, "TEAMID1234", "TESTKEY123")
		if err != nil {
			return err
		}
		s.mock = apns.NewMockServer(apns.MockServerOptions{
			ServerCertificate: cert,
			AcceptAll:         true,
		})
		addr, err := s.mock.Start()
		if err != nil {
			return err
		}
		_, portStr, _ := net.SplitHostPort(addr)
		port, _ := strconv.Atoi(portStr)
		caPem, err := os.ReadFile(fx("ca.pem"))
		if err != nil {
			return err
		}
		s.client, err = apns.NewClient(apns.ClientOptions{
			Host:                      "localhost",
			Port:                      port,
			SigningKey:                key,
			TrustedServerCertificates: [][]byte{caPem},
			ConnectionTimeout:         10 * time.Second,
		})
		return err
	}
	if s.cfg.keyPath == "" || s.cfg.teamID == "" || s.cfg.keyID == "" || s.cfg.topic == "" {
		return fmt.Errorf("real mode requires APNS_KEY_PATH/KEY_ID/TEAM_ID/TOPIC")
	}
	key, err := apns.LoadSigningKeyPKCS8File(s.cfg.keyPath, s.cfg.teamID, s.cfg.keyID)
	if err != nil {
		return err
	}
	host := apns.DevelopmentAPNSHost
	if s.cfg.production {
		host = apns.ProductionAPNSHost
	}
	s.client, err = apns.NewClient(apns.ClientOptions{Host: host, SigningKey: key, ConnectionTimeout: 10 * time.Second})
	return err
}

func (s *server) authorized(r *http.Request) bool {
	return s.cfg.demoSecret != "" && r.Header.Get("Authorization") == "Bearer "+s.cfg.demoSecret
}

func deliveryResult(resp *apns.Response) map[string]any {
	out := map[string]any{"accepted": resp.Accepted, "apnsId": resp.ApnsID}
	if !resp.Accepted {
		out["rejectionReason"] = resp.RejectionReason
		if resp.TokenInvalidationTimestamp != nil {
			out["tokenInvalidationTimestamp"] = resp.TokenInvalidationTimestamp.Format(time.RFC3339)
		}
	}
	return out
}

func deliveryError(w http.ResponseWriter, err error) {
	if errors.Is(err, context.DeadlineExceeded) || errors.Is(err, context.Canceled) {
		writeErr(w, 504, "deadline_exceeded", "request deadline exceeded or cancelled")
		return
	}
	writeErr(w, 502, "apns_unavailable", "APNs transport error")
}

func (s *server) readBody(w http.ResponseWriter, r *http.Request) ([]byte, bool) {
	body, err := io.ReadAll(io.LimitReader(r.Body, s.cfg.maxBodyBytes+1))
	if err != nil {
		writeErr(w, 400, "invalid_body", "could not read body")
		return nil, false
	}
	if int64(len(body)) > s.cfg.maxBodyBytes {
		writeErr(w, 413, "payload_too_large", "request body too large")
		return nil, false
	}
	return body, true
}

func (s *server) handleHealth(w http.ResponseWriter, r *http.Request) {
	s.mu.Lock()
	s.prune()
	n := len(s.registrations)
	s.mu.Unlock()
	writeJSON(w, 200, map[string]any{"status": "ok", "language": language, "version": version, "mock": s.cfg.mock, "registrations": n})
}

func (s *server) handleRegister(w http.ResponseWriter, r *http.Request) {
	body, ok := s.readBody(w, r)
	if !ok {
		return
	}
	var req struct{ Kind, Token string }
	if err := json.Unmarshal(body, &req); err != nil {
		writeErr(w, 400, "invalid_body", "malformed JSON body")
		return
	}
	if (req.Kind != "device" && req.Kind != "activity") || !hexToken.MatchString(req.Token) {
		writeErr(w, 400, "invalid_registration", "kind must be device|activity and token a hex string")
		return
	}
	s.mu.Lock()
	s.prune()
	if len(s.registrations) >= s.cfg.maxRegistrations {
		s.mu.Unlock()
		writeErr(w, 429, "registration_limit", "registration limit reached")
		return
	}
	id := newID()
	expires := time.Now().Add(s.cfg.registrationTTL)
	s.registrations[id] = registration{Kind: req.Kind, Token: strings.ToLower(req.Token), ExpiresAt: expires}
	s.mu.Unlock()
	writeJSON(w, 201, map[string]any{"id": id, "kind": req.Kind, "expiresAt": expires.Format(time.RFC3339)})
}

func (s *server) handleDelete(w http.ResponseWriter, r *http.Request, id string) {
	s.mu.Lock()
	delete(s.registrations, id)
	s.mu.Unlock()
	w.WriteHeader(204)
}

func (s *server) handleAlert(w http.ResponseWriter, r *http.Request) {
	body, ok := s.readBody(w, r)
	if !ok {
		return
	}
	var req struct{ RegistrationID, Title, Body, Sound string }
	if err := json.Unmarshal(body, &req); err != nil {
		writeErr(w, 400, "invalid_body", "malformed JSON body")
		return
	}
	reg, ok := s.getRegistration(req.RegistrationID)
	if !ok {
		writeErr(w, 404, "unknown_registration", "unknown or expired registration")
		return
	}
	if reg.Kind != "device" {
		writeErr(w, 400, "wrong_token_kind", "registration is not a device token")
		return
	}
	if req.Title == "" || req.Body == "" {
		writeErr(w, 400, "invalid_body", "title and body are required strings")
		return
	}
	builder := apns.NewPayloadBuilder().SetAlertTitle(req.Title).SetAlertBody(req.Body)
	if req.Sound != "" {
		builder.SetSound(req.Sound)
	}
	n := apns.NewSimpleNotification(reg.Token, s.cfg.topic, builder.Build())
	n.PushType = apns.PushTypeAlert
	resp, err := s.client.SendNotification(r.Context(), n)
	if err != nil {
		deliveryError(w, err)
		return
	}
	writeJSON(w, 200, deliveryResult(resp))
}

func (s *server) handleActivity(w http.ResponseWriter, r *http.Request, id string, ending bool) {
	body, ok := s.readBody(w, r)
	if !ok {
		return
	}
	var req struct {
		ContentState  map[string]any `json:"contentState"`
		Alert         *struct{ Title, Body string } `json:"alert"`
		StaleDate     string         `json:"staleDate"`
		DismissalDate string         `json:"dismissalDate"`
	}
	if err := json.Unmarshal(body, &req); err != nil {
		writeErr(w, 400, "invalid_body", "malformed JSON body")
		return
	}
	reg, ok := s.getRegistration(id)
	if !ok {
		writeErr(w, 404, "unknown_registration", "unknown or expired registration")
		return
	}
	if reg.Kind != "activity" {
		writeErr(w, 400, "wrong_token_kind", "registration is not an activity token")
		return
	}
	if req.ContentState == nil {
		writeErr(w, 400, "invalid_body", "contentState object is required")
		return
	}
	event := apns.EventUpdate
	if ending {
		event = apns.EventEnd
	}
	builder := apns.NewLiveActivityPayloadBuilder().SetEvent(event).SetContentState(req.ContentState)
	if req.Alert != nil && (req.Alert.Title != "" || req.Alert.Body != "") {
		title, body := apns.Literal(req.Alert.Title), apns.Literal(req.Alert.Body)
		builder.SetAlert(&title, &body, "default")
	}
	if !ending && req.StaleDate != "" {
		if t, err := time.Parse(time.RFC3339, req.StaleDate); err == nil {
			builder.SetStaleDate(t)
		}
	}
	if ending {
		dismiss := time.Now().Add(time.Hour)
		if req.DismissalDate != "" {
			if t, err := time.Parse(time.RFC3339, req.DismissalDate); err == nil {
				dismiss = t
			}
		}
		builder.SetDismissalDate(dismiss)
	}
	payload, err := builder.Build()
	if err != nil {
		writeErr(w, 400, "invalid_body", err.Error())
		return
	}
	la, err := apns.NewLiveActivityNotification(reg.Token, s.cfg.topic, payload, apns.Immediate)
	if err != nil {
		writeErr(w, 400, "invalid_body", err.Error())
		return
	}
	resp, err := s.client.SendNotification(r.Context(), la.ToNotification())
	if err != nil {
		deliveryError(w, err)
		return
	}
	writeJSON(w, 200, deliveryResult(resp))
}

func (s *server) routes() http.Handler {
	mux := http.NewServeMux()
	mux.HandleFunc("GET /health", s.handleHealth)
	mux.HandleFunc("GET /v1/registrations", func(w http.ResponseWriter, r *http.Request) {
		if !s.authorized(r) {
			writeErr(w, 401, "unauthorized", "missing or invalid demo access secret")
			return
		}
		s.mu.Lock()
		s.prune()
		list := make([]map[string]any, 0, len(s.registrations))
		for id, reg := range s.registrations {
			prefix := reg.Token
			if len(prefix) > 10 {
				prefix = prefix[:10]
			}
			list = append(list, map[string]any{"id": id, "kind": reg.Kind, "tokenPrefix": prefix, "expiresAt": reg.ExpiresAt.Format(time.RFC3339)})
		}
		s.mu.Unlock()
		writeJSON(w, 200, map[string]any{"registrations": list})
	})
	mux.HandleFunc("POST /v1/registrations", func(w http.ResponseWriter, r *http.Request) {
		if !s.authorized(r) {
			if s.cfg.demoSecret == "" {
				writeErr(w, 503, "not_configured", "DEMO_SECRET is not configured")
			} else {
				writeErr(w, 401, "unauthorized", "missing or invalid demo access secret")
			}
			return
		}
		s.handleRegister(w, r)
	})
	mux.HandleFunc("DELETE /v1/registrations/{id}", func(w http.ResponseWriter, r *http.Request) {
		if !s.authorized(r) {
			writeErr(w, 401, "unauthorized", "missing or invalid demo access secret")
			return
		}
		s.handleDelete(w, r, r.PathValue("id"))
	})
	mux.HandleFunc("POST /v1/notifications", func(w http.ResponseWriter, r *http.Request) {
		if !s.authorized(r) {
			writeErr(w, 401, "unauthorized", "missing or invalid demo access secret")
			return
		}
		s.handleAlert(w, r)
	})
	mux.HandleFunc("POST /v1/live-activities/{id}/{action}", func(w http.ResponseWriter, r *http.Request) {
		if !s.authorized(r) {
			writeErr(w, 401, "unauthorized", "missing or invalid demo access secret")
			return
		}
		action := r.PathValue("action")
		if action != "updates" && action != "end" {
			writeErr(w, 404, "not_found", "no such route")
			return
		}
		s.handleActivity(w, r, r.PathValue("id"), action == "end")
	})
	return mux
}

func (s *server) start() (string, error) {
	if err := s.setupAPNs(); err != nil {
		return "", err
	}
	addr := net.JoinHostPort(s.cfg.host, s.cfg.port)
	s.httpSrv = &http.Server{Addr: addr, Handler: s.routes()}
	ln, err := net.Listen("tcp", addr)
	if err != nil {
		return "", err
	}
	go s.httpSrv.Serve(ln)
	return ln.Addr().String(), nil
}

func (s *server) stop() {
	if s.httpSrv != nil {
		ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancel()
		s.httpSrv.Shutdown(ctx)
	}
	if s.client != nil {
		s.client.Close()
	}
	if s.mock != nil {
		s.mock.Close()
	}
}

func main() {
	s := &server{cfg: loadConfig(), registrations: map[string]registration{}}
	addr, err := s.start()
	if err != nil {
		log.Fatalf("start: %v", err)
	}
	fmt.Printf("[go] apns-kit demo server on http://%s (mock=%v)\n", addr, s.cfg.mock)
	sig := make(chan os.Signal, 1)
	signal.Notify(sig, syscall.SIGINT, syscall.SIGTERM)
	<-sig
	s.stop()
}
