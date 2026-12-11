package main

import (
	"bytes"
	"encoding/json"
	"io"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

const secret = "test-secret"

var token = strings.Repeat("a", 64)

func testServer(t *testing.T) (*server, string) {
	t.Helper()
	fixtures := defaultFixtures()
	if _, err := os.Stat(filepath.Join(fixtures, "server.pem")); err != nil {
		script := filepath.Join(filepath.Dir(filepath.Dir(fixtures)), "scripts/generate-test-fixtures.sh")
		if out, err := exec.Command(script).CombinedOutput(); err != nil {
			t.Fatalf("generate fixtures: %v\n%s", err, out)
		}
	}
	s := &server{
		cfg: config{
			host: "127.0.0.1", port: "0", demoSecret: secret, mock: true,
			mockFixtures: fixtures, topic: "com.example.app",
			maxBodyBytes: 65536, registrationTTL: time.Hour, maxRegistrations: 1000,
		},
		registrations: map[string]registration{},
	}
	addr, err := s.start()
	if err != nil {
		t.Fatalf("start: %v", err)
	}
	t.Cleanup(s.stop)
	return s, "http://" + addr
}

func call(t *testing.T, base, method, path string, body any, auth bool) (int, map[string]any) {
	t.Helper()
	var rdr io.Reader
	if body != nil {
		b, _ := json.Marshal(body)
		rdr = bytes.NewReader(b)
	}
	req, err := http.NewRequest(method, base+path, rdr)
	if err != nil {
		t.Fatal(err)
	}
	req.Header.Set("Content-Type", "application/json")
	if auth {
		req.Header.Set("Authorization", "Bearer "+secret)
	}
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	defer resp.Body.Close()
	data, _ := io.ReadAll(resp.Body)
	var out map[string]any
	if len(data) > 0 {
		json.Unmarshal(data, &out)
	}
	return resp.StatusCode, out
}

func TestHealth(t *testing.T) {
	_, base := testServer(t)
	status, out := call(t, base, "GET", "/health", nil, false)
	if status != 200 || out["language"] != "go" || out["mock"] != true {
		t.Fatalf("health: %d %v", status, out)
	}
}

func TestUnauthorized(t *testing.T) {
	_, base := testServer(t)
	status, out := call(t, base, "POST", "/v1/registrations", map[string]any{"kind": "device", "token": token}, false)
	if status != 401 || out["error"].(map[string]any)["code"] != "unauthorized" {
		t.Fatalf("unauthorized: %d %v", status, out)
	}
}

func TestRegisterAlertActivityDelete(t *testing.T) {
	_, base := testServer(t)
	status, dev := call(t, base, "POST", "/v1/registrations", map[string]any{"kind": "device", "token": token}, true)
	if status != 201 {
		t.Fatalf("register: %d %v", status, dev)
	}
	deviceID := dev["id"].(string)
	status, alert := call(t, base, "POST", "/v1/notifications", map[string]any{"registrationId": deviceID, "title": "t", "body": "b"}, true)
	if status != 200 || alert["accepted"] != true {
		t.Fatalf("alert: %d %v", status, alert)
	}
	_, act := call(t, base, "POST", "/v1/registrations", map[string]any{"kind": "activity", "token": token}, true)
	activityID := act["id"].(string)
	status, upd := call(t, base, "POST", "/v1/live-activities/"+activityID+"/updates", map[string]any{"contentState": map[string]any{"progress": 0.5}}, true)
	if status != 200 || upd["accepted"] != true {
		t.Fatalf("update: %d %v", status, upd)
	}
	status, end := call(t, base, "POST", "/v1/live-activities/"+activityID+"/end", map[string]any{"contentState": map[string]any{"progress": 1}}, true)
	if status != 200 || end["accepted"] != true {
		t.Fatalf("end: %d %v", status, end)
	}
	status, _ = call(t, base, "DELETE", "/v1/registrations/"+deviceID, nil, true)
	if status != 204 {
		t.Fatalf("delete: %d", status)
	}
	status, _ = call(t, base, "POST", "/v1/notifications", map[string]any{"registrationId": deviceID, "title": "t", "body": "b"}, true)
	if status != 404 {
		t.Fatalf("gone: %d", status)
	}
}

func TestWrongTokenKind(t *testing.T) {
	_, base := testServer(t)
	_, dev := call(t, base, "POST", "/v1/registrations", map[string]any{"kind": "device", "token": token}, true)
	status, out := call(t, base, "POST", "/v1/live-activities/"+dev["id"].(string)+"/updates", map[string]any{"contentState": map[string]any{}}, true)
	if status != 400 || out["error"].(map[string]any)["code"] != "wrong_token_kind" {
		t.Fatalf("wrong kind: %d %v", status, out)
	}
}

func TestBodyLimit(t *testing.T) {
	_, base := testServer(t)
	big := map[string]any{"kind": "device", "token": token, "padding": strings.Repeat("x", 70000)}
	status, _ := call(t, base, "POST", "/v1/registrations", big, true)
	if status != 413 {
		t.Fatalf("body limit: %d", status)
	}
}
