use apns_kit::{AuthenticationToken, SigningKey, TokenProvider};
use base64::engine::general_purpose::URL_SAFE_NO_PAD;
use base64::Engine;
use std::time::{Duration, SystemTime};

const KEY_PATH: &str = "tests/certs/AuthKey_TESTKEY123.p8";

fn load_key() -> SigningKey {
    SigningKey::load_pkcs8_file(KEY_PATH, "TEAMID1234", "TESTKEY123").unwrap()
}

#[test]
fn loads_p8() {
    let k = load_key();
    assert_eq!(k.key_id, "TESTKEY123");
    assert_eq!(k.team_id, "TEAMID1234");
}

#[test]
fn loads_escaped_and_bare() {
    let pem = std::fs::read_to_string(KEY_PATH).unwrap();
    let escaped = pem.replace('\n', "\\n");
    assert!(SigningKey::load_pkcs8(escaped.as_bytes(), "T", "K").is_ok());
    let bare: String = pem.lines().filter(|l| !l.starts_with("-----") && !l.is_empty()).collect();
    assert!(SigningKey::load_pkcs8(bare.as_bytes(), "T", "K").is_ok());
}

#[test]
fn token_round_trip() {
    let k = load_key();
    let tok = AuthenticationToken::create(&k, SystemTime::now()).unwrap();
    let parts: Vec<&str> = tok.encoded.split('.').collect();
    assert_eq!(parts.len(), 3);
    let header: serde_json::Value =
        serde_json::from_slice(&URL_SAFE_NO_PAD.decode(parts[0]).unwrap()).unwrap();
    assert_eq!(header["alg"], "ES256");
    assert_eq!(header["kid"], "TESTKEY123");
    let parsed = AuthenticationToken::parse(&tok.encoded).unwrap();
    assert!(parsed.verify_signature(&k.verification_key()));
    assert_eq!(tok.authorization_header(), format!("bearer {}", tok.encoded));
}

#[test]
fn wrong_key_fails() {
    let k = load_key();
    let tok = AuthenticationToken::create(&k, SystemTime::now()).unwrap();
    let mut wrong = k.verification_key();
    wrong.key_id = "OTHER".into();
    assert!(!tok.verify_signature(&wrong));
}

#[test]
fn der_interop() {
    // Produce a DER signature (as Java Pushy does) and confirm it verifies.
    use p256::ecdsa::signature::Signer;
    use p256::ecdsa::DerSignature;
    use p256::pkcs8::DecodePrivateKey;

    let pem = std::fs::read_to_string(KEY_PATH).unwrap();
    let der = {
        let mut cursor = std::io::Cursor::new(pem.as_bytes());
        match rustls_pemfile::read_one(&mut cursor).unwrap().unwrap() {
            rustls_pemfile::Item::Pkcs8Key(k) => k.secret_pkcs8_der().to_vec(),
            _ => panic!("expected pkcs8"),
        }
    };
    let raw_key = p256::ecdsa::SigningKey::from_pkcs8_der(&der).unwrap();

    let k = load_key();
    let tok = AuthenticationToken::create(&k, SystemTime::now()).unwrap();
    let signing_input = &tok.encoded[..tok.encoded.rfind('.').unwrap()];
    let der_sig: DerSignature = raw_key.sign(signing_input.as_bytes());
    let der_encoded = format!(
        "{signing_input}.{}",
        URL_SAFE_NO_PAD.encode(der_sig.to_bytes())
    );
    let parsed = AuthenticationToken::parse(&der_encoded).unwrap();
    assert!(parsed.verify_signature(&k.verification_key()));
}

#[test]
fn malformed_tokens() {
    assert!(AuthenticationToken::parse("a.b").is_err());
    assert!(AuthenticationToken::parse("a.b.c").is_err());
}

#[test]
fn provider_caching() {
    let k = load_key();
    let p = TokenProvider::new(k, Duration::from_secs(50 * 60));
    let first = p.token().unwrap();
    let again = p.token().unwrap();
    assert_eq!(first.encoded, again.encoded);
    p.invalidate(&first);
    // ECDSA is deterministic (RFC 6979), so advance past the current second to
    // get a fresh `iat` and confirm a genuinely new token is minted.
    std::thread::sleep(Duration::from_millis(1100));
    let third = p.token().unwrap();
    assert_ne!(first.encoded, third.encoded);
    assert!(third.verify_signature(&load_key().verification_key()));
}
