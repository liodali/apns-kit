package apnskit

import (
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/sha256"
	"crypto/x509"
	"encoding/asn1"
	"encoding/base64"
	"encoding/json"
	"encoding/pem"
	"fmt"
	"math/big"
	"os"
	"strings"
	"sync"
	"time"
)

// SigningKey is a private key used to sign provider tokens for token-based
// ("p8") authentication.
type SigningKey struct {
	KeyID      string
	TeamID     string
	PrivateKey *ecdsa.PrivateKey
}

// LoadSigningKeyPKCS8File loads a signing key from a .p8 file.
func LoadSigningKeyPKCS8File(path, teamID, keyID string) (*SigningKey, error) {
	data, err := os.ReadFile(path)
	if err != nil {
		return nil, err
	}
	return LoadSigningKeyPKCS8(data, teamID, keyID)
}

// LoadSigningKeyPKCS8 loads a signing key from PKCS#8 content: PEM text, PEM
// with escaped "\n" newlines, the bare base64 body, or DER bytes.
func LoadSigningKeyPKCS8(data []byte, teamID, keyID string) (*SigningKey, error) {
	der, err := keyDER(data)
	if err != nil {
		return nil, err
	}
	parsed, err := x509.ParsePKCS8PrivateKey(der)
	if err != nil {
		return nil, fmt.Errorf("apnskit: could not parse PKCS#8 key: %w", err)
	}
	key, ok := parsed.(*ecdsa.PrivateKey)
	if !ok {
		return nil, fmt.Errorf("apnskit: APNs keys must be elliptic-curve keys")
	}
	if key.Curve != elliptic.P256() {
		return nil, fmt.Errorf("apnskit: APNs keys must use the P-256 curve")
	}
	return &SigningKey{KeyID: keyID, TeamID: teamID, PrivateKey: key}, nil
}

func keyDER(data []byte) ([]byte, error) {
	if len(data) > 0 && data[0] == 0x30 {
		return data, nil // already DER
	}
	text := strings.ReplaceAll(string(data), `\n`, "\n")
	text = strings.TrimSpace(text)
	if strings.Contains(text, "-----BEGIN") {
		block, _ := pem.Decode([]byte(text))
		if block == nil {
			return nil, fmt.Errorf("apnskit: invalid PEM key")
		}
		return block.Bytes, nil
	}
	clean := strings.Join(strings.Fields(text), "")
	der, err := base64.StdEncoding.DecodeString(clean)
	if err != nil {
		return nil, fmt.Errorf("apnskit: key is not valid base64: %w", err)
	}
	return der, nil
}

// VerificationKey is a public key used to verify provider tokens (e.g. in a
// mock server).
type VerificationKey struct {
	KeyID     string
	TeamID    string
	PublicKey *ecdsa.PublicKey
}

// VerificationKeyFromSigningKey derives the verification key matching a signing key.
func VerificationKeyFromSigningKey(k *SigningKey) *VerificationKey {
	return &VerificationKey{KeyID: k.KeyID, TeamID: k.TeamID, PublicKey: &k.PrivateKey.PublicKey}
}

func b64url(b []byte) string { return base64.RawURLEncoding.EncodeToString(b) }

// AuthenticationToken is an ES256 JWT that authenticates a provider to APNs.
// Tokens use standard JWS (IEEE P1363, r||s) signatures; verification also
// accepts DER signatures (as Java Pushy produces).
type AuthenticationToken struct {
	KeyID     string
	TeamID    string
	IssuedAt  time.Time
	Encoded   string
	signature []byte
}

// NewAuthenticationToken creates and signs a token.
func NewAuthenticationToken(k *SigningKey, issuedAt time.Time) (*AuthenticationToken, error) {
	iat := issuedAt.Unix()
	headerJSON, _ := json.Marshal(map[string]string{"alg": "ES256", "typ": "JWT", "kid": k.KeyID})
	claimsJSON, _ := json.Marshal(map[string]any{"iss": k.TeamID, "iat": iat})
	signingInput := b64url(headerJSON) + "." + b64url(claimsJSON)

	digest := sha256.Sum256([]byte(signingInput))
	r, s, err := ecdsa.Sign(rand.Reader, k.PrivateKey, digest[:])
	if err != nil {
		return nil, err
	}
	sig := make([]byte, 64)
	r.FillBytes(sig[:32])
	s.FillBytes(sig[32:])

	return &AuthenticationToken{
		KeyID:     k.KeyID,
		TeamID:    k.TeamID,
		IssuedAt:  time.Unix(iat, 0),
		Encoded:   signingInput + "." + b64url(sig),
		signature: sig,
	}, nil
}

// ParseAuthenticationToken parses an encoded token without verifying it.
func ParseAuthenticationToken(encoded string) (*AuthenticationToken, error) {
	parts := strings.Split(encoded, ".")
	if len(parts) != 3 {
		return nil, fmt.Errorf("apnskit: authentication tokens must have three segments")
	}
	headerBytes, err := base64.RawURLEncoding.DecodeString(parts[0])
	if err != nil {
		return nil, fmt.Errorf("apnskit: invalid token header: %w", err)
	}
	claimsBytes, err := base64.RawURLEncoding.DecodeString(parts[1])
	if err != nil {
		return nil, fmt.Errorf("apnskit: invalid token claims: %w", err)
	}
	sig, err := base64.RawURLEncoding.DecodeString(parts[2])
	if err != nil {
		return nil, fmt.Errorf("apnskit: invalid token signature: %w", err)
	}
	var header struct {
		Kid string `json:"kid"`
	}
	var claims struct {
		Iss string `json:"iss"`
		Iat int64  `json:"iat"`
	}
	if err := json.Unmarshal(headerBytes, &header); err != nil || header.Kid == "" {
		return nil, fmt.Errorf("apnskit: token header must carry a kid")
	}
	if err := json.Unmarshal(claimsBytes, &claims); err != nil || claims.Iss == "" {
		return nil, fmt.Errorf("apnskit: token claims must carry iss and iat")
	}
	return &AuthenticationToken{
		KeyID:     header.Kid,
		TeamID:    claims.Iss,
		IssuedAt:  time.Unix(claims.Iat, 0),
		Encoded:   encoded,
		signature: sig,
	}, nil
}

// AuthorizationHeader returns the value of the authorization header.
func (t *AuthenticationToken) AuthorizationHeader() string { return "bearer " + t.Encoded }

// VerifySignature checks the token was issued for the key's key/team and that
// its signature is valid. Accepts both P1363 and DER signatures.
func (t *AuthenticationToken) VerifySignature(k *VerificationKey) bool {
	if t.KeyID != k.KeyID || t.TeamID != k.TeamID {
		return false
	}
	signingInput := t.Encoded[:strings.LastIndex(t.Encoded, ".")]
	digest := sha256.Sum256([]byte(signingInput))

	if len(t.signature) == 64 {
		r := new(big.Int).SetBytes(t.signature[:32])
		s := new(big.Int).SetBytes(t.signature[32:])
		return ecdsa.Verify(k.PublicKey, digest[:], r, s)
	}
	return ecdsa.VerifyASN1(k.PublicKey, digest[:], t.signature)
}

// derSignature is used only to test DER interop.
type derSignature struct{ R, S *big.Int }

func marshalDER(r, s *big.Int) []byte {
	b, _ := asn1.Marshal(derSignature{r, s})
	return b
}

// TokenProvider hands out the current token, minting a new one when the current
// token is older than the configured lifetime or was rejected as expired. One
// token is shared across a client's connections.
type TokenProvider struct {
	key        *SigningKey
	expiration time.Duration
	now        func() time.Time

	mu       sync.Mutex
	current  *AuthenticationToken
	mintedAt time.Time
}

// NewTokenProvider creates a provider with the given token lifetime.
func NewTokenProvider(k *SigningKey, expiration time.Duration) *TokenProvider {
	return &TokenProvider{key: k, expiration: expiration, now: time.Now}
}

// Token returns the current token, minting a fresh one if needed.
func (p *TokenProvider) Token() (*AuthenticationToken, error) {
	p.mu.Lock()
	defer p.mu.Unlock()
	now := p.now()
	if p.current == nil || now.Sub(p.mintedAt) >= p.expiration {
		tok, err := NewAuthenticationToken(p.key, now)
		if err != nil {
			return nil, err
		}
		p.current = tok
		p.mintedAt = now
	}
	return p.current, nil
}

// Invalidate discards tok if it is still current, so the next Token mints fresh.
func (p *TokenProvider) Invalidate(tok *AuthenticationToken) {
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.current == tok {
		p.current = nil
	}
}
