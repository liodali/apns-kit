package apnskit

import (
	"crypto/ecdsa"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"os"
	"strings"
	"testing"
	"time"
)

func loadTestKey(t *testing.T) *SigningKey {
	t.Helper()
	k, err := LoadSigningKeyPKCS8File("testdata/AuthKey_TESTKEY123.p8", "TEAMID1234", "TESTKEY123")
	if err != nil {
		t.Fatal(err)
	}
	return k
}

func TestSigningKeyLoad(t *testing.T) {
	k := loadTestKey(t)
	if k.KeyID != "TESTKEY123" || k.TeamID != "TEAMID1234" {
		t.Fatal("bad key metadata")
	}
	pem, _ := os.ReadFile("testdata/AuthKey_TESTKEY123.p8")
	escaped := strings.ReplaceAll(string(pem), "\n", `\n`)
	k2, err := LoadSigningKeyPKCS8([]byte(escaped), "T", "K")
	if err != nil || k2.PrivateKey.D.Cmp(k.PrivateKey.D) != 0 {
		t.Fatal("escaped-newline load failed")
	}
	bare := strings.Join(strings.Fields(string(pem)), "")
	bare = strings.TrimPrefix(bare, "-----BEGINPRIVATEKEY-----")
	bare = strings.TrimSuffix(bare, "-----ENDPRIVATEKEY-----")
	if _, err := LoadSigningKeyPKCS8([]byte(bare), "T", "K"); err != nil {
		t.Fatalf("bare base64 load failed: %v", err)
	}
}

func TestTokenRoundTrip(t *testing.T) {
	k := loadTestKey(t)
	tok, err := NewAuthenticationToken(k, time.Now())
	if err != nil {
		t.Fatal(err)
	}
	parts := strings.Split(tok.Encoded, ".")
	if len(parts) != 3 {
		t.Fatal("expected three segments")
	}
	headerJSON, _ := base64.RawURLEncoding.DecodeString(parts[0])
	var header map[string]string
	json.Unmarshal(headerJSON, &header)
	if header["alg"] != "ES256" || header["kid"] != "TESTKEY123" {
		t.Fatalf("bad header: %v", header)
	}
	parsed, err := ParseAuthenticationToken(tok.Encoded)
	if err != nil {
		t.Fatal(err)
	}
	if !parsed.VerifySignature(VerificationKeyFromSigningKey(k)) {
		t.Fatal("signature should verify")
	}
	if tok.AuthorizationHeader() != "bearer "+tok.Encoded {
		t.Fatal("bad authorization header")
	}
}

func TestTokenWrongKey(t *testing.T) {
	k := loadTestKey(t)
	tok, _ := NewAuthenticationToken(k, time.Now())
	wrong := &VerificationKey{KeyID: "OTHER", TeamID: "TEAMID1234", PublicKey: &k.PrivateKey.PublicKey}
	if tok.VerifySignature(wrong) {
		t.Fatal("should not verify with wrong key ID")
	}
}

func TestTokenDERInterop(t *testing.T) {
	k := loadTestKey(t)
	tok, _ := NewAuthenticationToken(k, time.Now())
	signingInput := tok.Encoded[:strings.LastIndex(tok.Encoded, ".")]
	digest := sha256.Sum256([]byte(signingInput))
	r, s, _ := ecdsa.Sign(rand.Reader, k.PrivateKey, digest[:])
	der := marshalDER(r, s)
	derEncoded := signingInput + "." + base64.RawURLEncoding.EncodeToString(der)
	parsed, err := ParseAuthenticationToken(derEncoded)
	if err != nil {
		t.Fatal(err)
	}
	if !parsed.VerifySignature(VerificationKeyFromSigningKey(k)) {
		t.Fatal("DER signature should verify")
	}
}

func TestTokenMalformed(t *testing.T) {
	if _, err := ParseAuthenticationToken("a.b"); err == nil {
		t.Fatal("expected error for two segments")
	}
	if _, err := ParseAuthenticationToken("a.b.c"); err == nil {
		t.Fatal("expected error for malformed token")
	}
}

func TestTokenProviderCaching(t *testing.T) {
	k := loadTestKey(t)
	now := time.Date(2026, 1, 1, 0, 0, 0, 0, time.UTC)
	p := NewTokenProvider(k, 50*time.Minute)
	p.now = func() time.Time { return now }
	first, _ := p.Token()
	again, _ := p.Token()
	if first != again {
		t.Fatal("expected cached token")
	}
	now = now.Add(51 * time.Minute)
	second, _ := p.Token()
	if second == first {
		t.Fatal("expected refreshed token")
	}
	p.Invalidate(second)
	third, _ := p.Token()
	if third == second {
		t.Fatal("expected fresh token after invalidate")
	}
}
