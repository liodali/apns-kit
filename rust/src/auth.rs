//! Token-based ("p8") authentication: signing keys, ES256 JWTs, token provider.

use std::sync::Mutex;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use base64::engine::general_purpose::URL_SAFE_NO_PAD;
use base64::Engine;
use p256::ecdsa::signature::{Signer, Verifier};
use p256::ecdsa::{Signature, SigningKey as P256SigningKey, VerifyingKey};
use p256::pkcs8::DecodePrivateKey;
use serde_json::{json, Value};

use crate::error::{Error, Result};

/// A private key used to sign provider tokens for token-based authentication.
#[derive(Clone)]
pub struct SigningKey {
    pub key_id: String,
    pub team_id: String,
    pub(crate) key: P256SigningKey,
}

impl SigningKey {
    /// Loads a signing key from a `.p8` file.
    pub fn load_pkcs8_file(path: &str, team_id: &str, key_id: &str) -> Result<SigningKey> {
        let data = std::fs::read(path)?;
        SigningKey::load_pkcs8(&data, team_id, key_id)
    }

    /// Loads a signing key from PKCS#8 content: PEM, escaped-newline PEM, bare
    /// base64, or DER bytes.
    pub fn load_pkcs8(data: &[u8], team_id: &str, key_id: &str) -> Result<SigningKey> {
        let der = key_der(data)?;
        let key = P256SigningKey::from_pkcs8_der(&der)
            .map_err(|e| Error::InvalidArgument(format!("could not parse PKCS#8 key: {e}")))?;
        Ok(SigningKey { key_id: key_id.to_string(), team_id: team_id.to_string(), key })
    }

    /// Derives the matching verification key.
    pub fn verification_key(&self) -> VerificationKey {
        VerificationKey {
            key_id: self.key_id.clone(),
            team_id: self.team_id.clone(),
            key: VerifyingKey::from(&self.key),
        }
    }
}

fn key_der(data: &[u8]) -> Result<Vec<u8>> {
    if !data.is_empty() && data[0] == 0x30 {
        return Ok(data.to_vec());
    }
    let text = String::from_utf8_lossy(data).replace("\\n", "\n");
    let text = text.trim();
    if text.contains("-----BEGIN") {
        let mut cursor = std::io::Cursor::new(text.as_bytes());
        let item = rustls_pemfile::read_one(&mut cursor)
            .map_err(|e| Error::InvalidArgument(format!("invalid PEM: {e}")))?;
        match item {
            Some(rustls_pemfile::Item::Pkcs8Key(key)) => Ok(key.secret_pkcs8_der().to_vec()),
            Some(rustls_pemfile::Item::Sec1Key(key)) => Ok(key.secret_sec1_der().to_vec()),
            _ => Err(Error::InvalidArgument("PEM does not contain a private key".into())),
        }
    } else {
        let clean: String = text.chars().filter(|c| !c.is_whitespace()).collect();
        URL_SAFE_NO_PAD
            .decode(clean.as_bytes())
            .or_else(|_| base64::engine::general_purpose::STANDARD.decode(clean.as_bytes()))
            .map_err(|e| Error::InvalidArgument(format!("key is not valid base64: {e}")))
    }
}

/// A public key used to verify provider tokens (e.g. in a mock server).
#[derive(Clone)]
pub struct VerificationKey {
    pub key_id: String,
    pub team_id: String,
    pub(crate) key: VerifyingKey,
}

/// An ES256 JWT that authenticates a provider to APNs. Uses standard JWS
/// (IEEE P1363, r||s) signatures; verification also accepts DER (Java Pushy).
#[derive(Clone)]
pub struct AuthenticationToken {
    pub key_id: String,
    pub team_id: String,
    pub issued_at: i64,
    pub encoded: String,
    signature: Vec<u8>,
}

impl AuthenticationToken {
    /// Creates and signs a token.
    pub fn create(key: &SigningKey, issued_at: SystemTime) -> Result<AuthenticationToken> {
        let iat = issued_at.duration_since(UNIX_EPOCH).map(|d| d.as_secs() as i64).unwrap_or(0);
        let header = json!({"alg": "ES256", "typ": "JWT", "kid": key.key_id});
        let claims = json!({"iss": key.team_id, "iat": iat});
        let signing_input = format!(
            "{}.{}",
            URL_SAFE_NO_PAD.encode(header.to_string().as_bytes()),
            URL_SAFE_NO_PAD.encode(claims.to_string().as_bytes())
        );
        let signature: Signature = key.key.sign(signing_input.as_bytes());
        let sig_bytes = signature.to_bytes();
        let encoded = format!("{signing_input}.{}", URL_SAFE_NO_PAD.encode(sig_bytes));
        Ok(AuthenticationToken {
            key_id: key.key_id.clone(),
            team_id: key.team_id.clone(),
            issued_at: iat,
            encoded,
            signature: sig_bytes.to_vec(),
        })
    }

    /// Parses an encoded token without verifying it.
    pub fn parse(encoded: &str) -> Result<AuthenticationToken> {
        let parts: Vec<&str> = encoded.split('.').collect();
        if parts.len() != 3 {
            return Err(Error::InvalidArgument("authentication tokens must have three segments".into()));
        }
        let header_bytes = URL_SAFE_NO_PAD.decode(parts[0])
            .map_err(|_| Error::InvalidArgument("invalid token header".into()))?;
        let claims_bytes = URL_SAFE_NO_PAD.decode(parts[1])
            .map_err(|_| Error::InvalidArgument("invalid token claims".into()))?;
        let signature = URL_SAFE_NO_PAD.decode(parts[2])
            .map_err(|_| Error::InvalidArgument("invalid token signature".into()))?;
        let header: Value = serde_json::from_slice(&header_bytes)
            .map_err(|_| Error::InvalidArgument("invalid token header JSON".into()))?;
        let claims: Value = serde_json::from_slice(&claims_bytes)
            .map_err(|_| Error::InvalidArgument("invalid token claims JSON".into()))?;
        let kid = header.get("kid").and_then(|v| v.as_str())
            .ok_or_else(|| Error::InvalidArgument("token header must carry a kid".into()))?;
        let iss = claims.get("iss").and_then(|v| v.as_str())
            .ok_or_else(|| Error::InvalidArgument("token claims must carry iss".into()))?;
        let iat = claims.get("iat").and_then(|v| v.as_i64())
            .ok_or_else(|| Error::InvalidArgument("token claims must carry iat".into()))?;
        Ok(AuthenticationToken {
            key_id: kid.to_string(),
            team_id: iss.to_string(),
            issued_at: iat,
            encoded: encoded.to_string(),
            signature,
        })
    }

    /// The value of the `authorization` header.
    pub fn authorization_header(&self) -> String {
        format!("bearer {}", self.encoded)
    }

    /// Checks the token was issued for the key's key/team and that its signature
    /// is valid. Accepts both P1363 and DER signatures.
    pub fn verify_signature(&self, key: &VerificationKey) -> bool {
        if self.key_id != key.key_id || self.team_id != key.team_id {
            return false;
        }
        let signing_input = &self.encoded[..self.encoded.rfind('.').unwrap()];
        let signature = if self.signature.len() == 64 {
            match Signature::from_slice(&self.signature) {
                Ok(s) => s,
                Err(_) => return false,
            }
        } else {
            match Signature::from_der(&self.signature) {
                Ok(s) => s,
                Err(_) => return false,
            }
        };
        key.key.verify(signing_input.as_bytes(), &signature).is_ok()
    }
}

/// Hands out the current token, minting a new one when it is older than the
/// configured lifetime or was rejected as expired. One token is shared across a
/// client's connections.
pub struct TokenProvider {
    key: SigningKey,
    expiration: Duration,
    state: Mutex<TokenState>,
}

struct TokenState {
    current: Option<AuthenticationToken>,
    minted_at: Option<SystemTime>,
}

impl TokenProvider {
    pub fn new(key: SigningKey, expiration: Duration) -> TokenProvider {
        TokenProvider { key, expiration, state: Mutex::new(TokenState { current: None, minted_at: None }) }
    }

    /// Returns the current token, minting a fresh one if needed.
    pub fn token(&self) -> Result<AuthenticationToken> {
        let mut state = self.state.lock().unwrap();
        let now = SystemTime::now();
        let stale = match state.minted_at {
            Some(minted) => now.duration_since(minted).map(|d| d >= self.expiration).unwrap_or(true),
            None => true,
        };
        if state.current.is_none() || stale {
            let tok = AuthenticationToken::create(&self.key, now)?;
            state.current = Some(tok.clone());
            state.minted_at = Some(now);
        }
        Ok(state.current.clone().unwrap())
    }

    /// Discards the token if it is still current, so the next call mints fresh.
    pub fn invalidate(&self, token: &AuthenticationToken) {
        let mut state = self.state.lock().unwrap();
        if let Some(current) = &state.current {
            if current.encoded == token.encoded {
                state.current = None;
            }
        }
    }
}

