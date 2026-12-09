package apnskit

import (
	"crypto/rand"
	"crypto/tls"
	"crypto/x509"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/url"
	"regexp"
	"strconv"
	"strings"
	"sync"
	"time"

	"golang.org/x/net/http2"
)

var (
	deviceTokenPattern = regexp.MustCompile(`^[0-9a-fA-F]{64}$`)
	uuidPattern        = regexp.MustCompile(`^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$`)
	base64Pattern      = regexp.MustCompile(`^[A-Za-z0-9+/]+={0,2}$`)
	digitsPattern      = regexp.MustCompile(`^\d+$`)
)

const (
	maxPayloadSize          = 4096
	maxVoIPPayloadSize      = 5120
	maxBroadcastPayloadSize = 5120
	maxCollapseIDSize       = 64
	authTokenExpiration     = time.Hour
)

var topicSuffixes = []string{
	".push-type.liveactivity", ".push-type.widgets", ".push-type.controls",
	".push-type.accessory", ".pushkit.fileprovider", ".location-query",
	".complication", ".voip-ptt", ".voip",
}

func baseTopic(topic string) string {
	for _, s := range topicSuffixes {
		if strings.HasSuffix(topic, s) {
			return strings.TrimSuffix(topic, s)
		}
	}
	return topic
}

func randomUUID() string {
	b := make([]byte, 16)
	_, _ = rand.Read(b)
	b[6] = (b[6] & 0x0f) | 0x40
	b[8] = (b[8] & 0x3f) | 0x80
	return fmt.Sprintf("%x-%x-%x-%x-%x", b[0:4], b[4:6], b[6:8], b[8:10], b[10:16])
}

// MockVerificationKey is a verification key and the topics it may send to.
type MockVerificationKey struct {
	Key    *VerificationKey
	Topics []string
}

// MockBroadcastChannel is a broadcast channel registered with the mock server.
type MockBroadcastChannel struct {
	BundleID             string
	ChannelID            string
	MessageStoragePolicy MessageStoragePolicy
}

// MockServerOptions configures a MockServer.
type MockServerOptions struct {
	ServerCertificate         tls.Certificate
	RequestClientCertificate  bool
	DeviceTokensByTopic       map[string][]string
	ExpirationTimestampsByDeviceToken map[string]time.Time
	VerificationKeys          []MockVerificationKey
	BroadcastChannels         []MockBroadcastChannel
	// OnRequest, when set, is called with the method, path, and headers of every
	// received request (test capture hook for wire-contract assertions).
	OnRequest func(method, path string, header http.Header)
	// AcceptAll accepts any well-formed notification without token-registration or
	// provider-token validation. Intended for demos/benchmarks, not conformance.
	AcceptAll bool
}

// MockServer is an HTTP/2 server that speaks the APNs protocol and validates
// notifications the way Apple does.
type MockServer struct {
	opts     MockServerOptions
	srv      *http.Server
	listener net.Listener

	mu       sync.Mutex
	channels map[string]map[string]MessageStoragePolicy // bundleID -> channelID -> policy
}

// NewMockServer creates a mock server.
func NewMockServer(opts MockServerOptions) *MockServer {
	channels := map[string]map[string]MessageStoragePolicy{}
	for _, ch := range opts.BroadcastChannels {
		if channels[ch.BundleID] == nil {
			channels[ch.BundleID] = map[string]MessageStoragePolicy{}
		}
		channels[ch.BundleID][ch.ChannelID] = ch.MessageStoragePolicy
	}
	return &MockServer{opts: opts, channels: channels}
}

// Start listens on a free loopback port and returns the address (host:port).
func (s *MockServer) Start() (string, error) {
	tlsCfg := &tls.Config{
		Certificates: []tls.Certificate{s.opts.ServerCertificate},
		NextProtos:   []string{"h2"},
		MinVersion:   tls.VersionTLS12,
	}
	if s.opts.RequestClientCertificate {
		tlsCfg.ClientAuth = tls.RequestClientCert
	}
	ln, err := tls.Listen("tcp", "127.0.0.1:0", tlsCfg)
	if err != nil {
		return "", err
	}
	s.listener = ln
	s.srv = &http.Server{Handler: http.HandlerFunc(s.handle)}
	if err := http2.ConfigureServer(s.srv, &http2.Server{}); err != nil {
		ln.Close()
		return "", err
	}
	go s.srv.Serve(ln)
	return ln.Addr().String(), nil
}

// Close stops the server.
func (s *MockServer) Close() {
	if s.srv != nil {
		s.srv.Close()
	}
}

type rejection struct {
	reason    string
	timestamp *time.Time
}

func (s *MockServer) handle(w http.ResponseWriter, r *http.Request) {
	body, _ := io.ReadAll(r.Body)
	path := r.URL.Path
	if s.opts.OnRequest != nil {
		s.opts.OnRequest(r.Method, path, r.Header)
	}

	if strings.HasPrefix(path, "/1/apps/") {
		s.handleChannel(w, r, body)
		return
	}

	var rej *rejection
	if strings.HasPrefix(path, broadcastPathPrefix) {
		rej = s.validateBroadcast(r, strings.TrimPrefix(path, broadcastPathPrefix), body)
	} else {
		rej = s.validateNotification(r, path, body)
	}

	isBroadcast := strings.HasPrefix(path, broadcastPathPrefix)
	if rej != nil {
		status := RejectionReason[rej.reason]
		if status == 0 {
			status = 400
		}
		if isBroadcast {
			w.Header().Set("apns-request-id", orUUID(r.Header.Get("apns-request-id")))
		} else {
			w.Header().Set("apns-id", orUUID(r.Header.Get("apns-id")))
		}
		errBody := map[string]any{"reason": rej.reason}
		if rej.timestamp != nil {
			errBody["timestamp"] = rej.timestamp.UnixMilli()
		}
		data, _ := json.Marshal(errBody)
		w.WriteHeader(status)
		w.Write(data)
		return
	}

	if isBroadcast {
		w.Header().Set("apns-request-id", orUUID(r.Header.Get("apns-request-id")))
		w.Header().Set("apns-unique-id", randomUUID())
	} else {
		w.Header().Set("apns-id", orUUID(r.Header.Get("apns-id")))
		w.Header().Set("apns-unique-id", randomUUID())
	}
	w.WriteHeader(200)
}

func orUUID(s string) string {
	if s != "" {
		return s
	}
	return randomUUID()
}

func (s *MockServer) verifyAuth(r *http.Request, topic string, topicMismatch string) *rejection {
	if r.TLS != nil && len(r.TLS.PeerCertificates) > 0 {
		certTopic := certUID(r.TLS.PeerCertificates[0])
		allowed := map[string]bool{certTopic: true, certTopic + ".voip": true, certTopic + ".complication": true}
		if !allowed[topic] {
			return &rejection{reason: orDefault(topicMismatch, "BadTopic")}
		}
		return nil
	}

	auth := r.Header.Get("authorization")
	if !strings.HasPrefix(auth, "bearer") {
		return &rejection{reason: "MissingProviderToken"}
	}
	encoded := strings.TrimSpace(strings.TrimPrefix(auth, "bearer"))
	if encoded == "" {
		return &rejection{reason: "MissingProviderToken"}
	}
	token, err := ParseAuthenticationToken(encoded)
	if err != nil {
		return &rejection{reason: "InvalidProviderToken"}
	}
	var vk *VerificationKey
	var allowedTopics []string
	for _, mvk := range s.opts.VerificationKeys {
		if mvk.Key.KeyID == token.KeyID {
			vk = mvk.Key
			allowedTopics = mvk.Topics
			break
		}
	}
	if vk == nil || !token.VerifySignature(vk) {
		return &rejection{reason: "InvalidProviderToken"}
	}
	if time.Now().After(token.IssuedAt.Add(authTokenExpiration)) {
		return &rejection{reason: "ExpiredProviderToken"}
	}
	allowed := false
	for _, t := range allowedTopics {
		if t == topic || t == baseTopic(topic) {
			allowed = true
			break
		}
	}
	if !allowed {
		return &rejection{reason: orDefault(topicMismatch, "InvalidProviderToken")}
	}
	return nil
}

func orDefault(s, def string) string {
	if s != "" {
		return s
	}
	return def
}

func (s *MockServer) validateNotification(r *http.Request, path string, body []byte) *rejection {
	if id := r.Header.Get("apns-id"); id != "" && !uuidPattern.MatchString(id) {
		return &rejection{reason: "BadMessageId"}
	}
	if r.Method != "POST" {
		return &rejection{reason: "MethodNotAllowed"}
	}
	topic := r.Header.Get("apns-topic")
	if topic == "" {
		return &rejection{reason: "MissingTopic"}
	}
	if cid := r.Header.Get("apns-collapse-id"); len(cid) > maxCollapseIDSize {
		return &rejection{reason: "BadCollapseId"}
	}
	if p := r.Header.Get("apns-priority"); p != "" {
		n, _ := strconv.Atoi(p)
		if !DeliveryPriority(n).Valid() {
			return &rejection{reason: "BadPriority"}
		}
	}
	pushType := r.Header.Get("apns-push-type")
	if pushType != "" && !PushType(pushType).Valid() {
		return &rejection{reason: "InvalidPushType"}
	}

	if path == apnsPathPrefix {
		return &rejection{reason: "MissingDeviceToken"}
	}
	if !strings.HasPrefix(path, apnsPathPrefix) {
		return &rejection{reason: "BadPath"}
	}
	deviceToken := strings.TrimPrefix(path, apnsPathPrefix)
	if !deviceTokenPattern.MatchString(deviceToken) {
		return &rejection{reason: "BadDeviceToken"}
	}
	if s.opts.AcceptAll {
		if len(body) == 0 {
			return &rejection{reason: "PayloadEmpty"}
		}
		max := maxPayloadSize
		if pushType == string(PushTypeVoIP) {
			max = maxVoIPPayloadSize
		}
		if len(body) > max {
			return &rejection{reason: "PayloadTooLarge"}
		}
		return nil
	}
	if ts, ok := s.opts.ExpirationTimestampsByDeviceToken[deviceToken]; ok {
		return &rejection{reason: "Unregistered", timestamp: &ts}
	}
	registered := false
	for _, t := range s.opts.DeviceTokensByTopic[topic] {
		if t == deviceToken {
			registered = true
		}
	}
	if !registered {
		for _, t := range s.opts.DeviceTokensByTopic[baseTopic(topic)] {
			if t == deviceToken {
				registered = true
			}
		}
	}
	if !registered {
		return &rejection{reason: "DeviceTokenNotForTopic"}
	}

	if rej := s.verifyAuth(r, topic, ""); rej != nil {
		return rej
	}
	if len(body) == 0 {
		return &rejection{reason: "PayloadEmpty"}
	}
	max := maxPayloadSize
	if pushType == string(PushTypeVoIP) {
		max = maxVoIPPayloadSize
	}
	if len(body) > max {
		return &rejection{reason: "PayloadTooLarge"}
	}
	return nil
}

func (s *MockServer) validateBroadcast(r *http.Request, bundleID string, body []byte) *rejection {
	if id := r.Header.Get("apns-request-id"); id != "" && !uuidPattern.MatchString(id) {
		return &rejection{reason: "BadMessageId"}
	}
	if r.Method != "POST" {
		return &rejection{reason: "MethodNotAllowed"}
	}
	if bundleID == "" || contains(bundleID, '/') {
		return &rejection{reason: "BadPath"}
	}
	if baseTopic(bundleID) != bundleID {
		return &rejection{reason: "TopicDisallowed"}
	}
	pushType := r.Header.Get("apns-push-type")
	if pushType == "" {
		return &rejection{reason: "MissingPushType"}
	}
	if strings.ToLower(pushType) != string(PushTypeLiveActivity) {
		return &rejection{reason: "InvalidPushType"}
	}
	channelID := r.Header.Get("apns-channel-id")
	if channelID == "" {
		return &rejection{reason: "MissingChannelId"}
	}
	if !base64Pattern.MatchString(channelID) {
		return &rejection{reason: "BadChannelId"}
	}
	expiration := r.Header.Get("apns-expiration")
	if expiration != "" && !digitsPattern.MatchString(expiration) {
		return &rejection{reason: "BadExpirationDate"}
	}
	if p := r.Header.Get("apns-priority"); p != "" {
		n, _ := strconv.Atoi(p)
		if !DeliveryPriority(n).Valid() {
			return &rejection{reason: "BadPriority"}
		}
	}
	if rej := s.verifyAuth(r, bundleID, "TopicMismatch"); rej != nil {
		return rej
	}
	s.mu.Lock()
	policy, ok := s.channels[bundleID][channelID]
	s.mu.Unlock()
	if !ok {
		return &rejection{reason: "ChannelNotRegistered"}
	}
	if policy == NoMessageStored && expiration != "" && expiration != "0" {
		return &rejection{reason: "BadExpirationDate"}
	}
	if len(body) == 0 {
		return &rejection{reason: "PayloadEmpty"}
	}
	if len(body) > maxBroadcastPayloadSize {
		return &rejection{reason: "PayloadTooLarge"}
	}
	return nil
}

var channelPathPattern = regexp.MustCompile(`^/1/apps/([^/]+)/(channels|all-channels)$`)

func (s *MockServer) handleChannel(w http.ResponseWriter, r *http.Request, body []byte) {
	requestID := orUUID(r.Header.Get("apns-request-id"))
	w.Header().Set("apns-request-id", requestID)

	m := channelPathPattern.FindStringSubmatch(r.URL.Path)
	if m == nil {
		writeChannelError(w, "BadPath")
		return
	}
	bundleID, _ := url.PathUnescape(m[1])
	resource := m[2]

	if rej := s.verifyAuth(r, bundleID, "TopicMismatch"); rej != nil {
		writeChannelError(w, rej.reason)
		return
	}

	s.mu.Lock()
	defer s.mu.Unlock()
	if s.channels[bundleID] == nil {
		s.channels[bundleID] = map[string]MessageStoragePolicy{}
	}
	channels := s.channels[bundleID]

	if resource == "all-channels" {
		if r.Method != "GET" {
			writeChannelError(w, "MethodNotAllowed")
			return
		}
		ids := make([]string, 0, len(channels))
		for id := range channels {
			ids = append(ids, id)
		}
		data, _ := json.Marshal(map[string]any{"channels": ids})
		w.WriteHeader(200)
		w.Write(data)
		return
	}

	switch r.Method {
	case "POST":
		var req struct {
			Policy int `json:"message-storage-policy"`
		}
		if err := json.Unmarshal(body, &req); err != nil || (req.Policy != 0 && req.Policy != 1) {
			writeChannelError(w, "BadRequestParams")
			return
		}
		raw := make([]byte, 24)
		rand.Read(raw)
		channelID := base64.StdEncoding.EncodeToString(raw)
		channels[channelID] = MessageStoragePolicy(req.Policy)
		w.Header().Set("apns-channel-id", channelID)
		w.WriteHeader(201)
	case "GET":
		channelID := r.Header.Get("apns-channel-id")
		policy, ok := channels[channelID]
		if !ok {
			writeChannelError(w, "ChannelNotRegistered")
			return
		}
		data, _ := json.Marshal(map[string]any{"message-storage-policy": int(policy), "push-type": channelPushType})
		w.WriteHeader(200)
		w.Write(data)
	case "DELETE":
		channelID := r.Header.Get("apns-channel-id")
		if _, ok := channels[channelID]; !ok {
			writeChannelError(w, "ChannelNotRegistered")
			return
		}
		delete(channels, channelID)
		w.WriteHeader(204)
	default:
		writeChannelError(w, "MethodNotAllowed")
	}
}

func writeChannelError(w http.ResponseWriter, reason string) {
	status := RejectionReason[reason]
	if status == 0 {
		status = 400
	}
	data, _ := json.Marshal(map[string]string{"reason": reason})
	w.WriteHeader(status)
	w.Write(data)
}

// certUID extracts the UID (0.9.2342.19200300.100.1.1) from a certificate subject.
func certUID(cert *x509.Certificate) string {
	for _, atv := range cert.Subject.Names {
		if atv.Type.String() == "0.9.2342.19200300.100.1.1" {
			if s, ok := atv.Value.(string); ok {
				return s
			}
		}
	}
	return ""
}
