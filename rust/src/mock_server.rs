//! A mock APNs server for tests: speaks the APNs HTTP/2 protocol over TLS.

use std::collections::HashMap;
use std::net::SocketAddr;
use std::sync::Arc;

use bytes::Bytes;
use base64::Engine;
use rand::RngCore;
use rustls::pki_types::{CertificateDer, PrivateKeyDer};
use rustls::server::WebPkiClientVerifier;
use rustls::{RootCertStore, ServerConfig};
use serde_json::{json, Value};
use tokio::net::TcpListener;
use tokio::sync::Mutex;
use tokio_rustls::TlsAcceptor;

use crate::auth::{AuthenticationToken, VerificationKey};
use crate::error::{rejection_status, Result};
use crate::notification::{APNS_PATH_PREFIX, BROADCAST_PATH_PREFIX};

/// A verification key and the topics it may send to.
#[derive(Clone)]
pub struct MockVerificationKey {
    pub key: VerificationKey,
    pub topics: Vec<String>,
}

/// A broadcast channel registered with the mock server.
#[derive(Clone)]
pub struct MockBroadcastChannel {
    pub bundle_id: String,
    pub channel_id: String,
    pub no_message_stored: bool,
}

/// Configures a [`MockServer`].
#[derive(Clone, Default)]
pub struct MockServerOptions {
    pub server_certificate_pem: Vec<u8>,
    pub server_private_key_pem: Vec<u8>,
    pub request_client_certificate: bool,
    /// CA roots used to verify client certificates (for TLS-based auth).
    pub client_ca_pem: Vec<Vec<u8>>,
    /// The topic allowed for TLS-authenticated connections (the cert's UID).
    pub tls_topic: Option<String>,
    pub device_tokens_by_topic: HashMap<String, Vec<String>>,
    pub expiration_timestamps_by_device_token: HashMap<String, i64>,
    pub verification_keys: Vec<MockVerificationKey>,
    pub broadcast_channels: Vec<MockBroadcastChannel>,
    /// Test capture hook: called with (method, path, headers) for every request.
    pub on_request: Option<RequestHook>,
    /// Accept any well-formed notification without token-registration or provider
    /// token validation. Intended for demos/benchmarks, not protocol conformance.
    pub accept_all: bool,
}

/// Capture hook invoked with (method, path, headers) for each received request.
pub type RequestHook = std::sync::Arc<dyn Fn(String, String, HashMap<String, String>) + Send + Sync>;

struct ServerState {
    opts: MockServerOptions,
    channels: Mutex<HashMap<String, HashMap<String, bool>>>,
}

/// An HTTP/2 server that speaks the APNs protocol and validates notifications
/// the way Apple does.
pub struct MockServer {
    addr: SocketAddr,
    task: tokio::task::JoinHandle<()>,
}

impl MockServer {
    /// Starts the server on a free loopback port.
    pub async fn start(opts: MockServerOptions) -> Result<MockServer> {
        let listener = TcpListener::bind("127.0.0.1:0").await?;
        let addr = listener.local_addr()?;
        let config = build_server_config(&opts)?;
        let acceptor = TlsAcceptor::from(Arc::new(config));

        let mut channels: HashMap<String, HashMap<String, bool>> = HashMap::new();
        for ch in &opts.broadcast_channels {
            channels.entry(ch.bundle_id.clone()).or_default()
                .insert(ch.channel_id.clone(), ch.no_message_stored);
        }
        let state = Arc::new(ServerState { opts, channels: Mutex::new(channels) });

        let task = tokio::spawn(async move {
            loop {
                let Ok((tcp, _)) = listener.accept().await else { break };
                let acceptor = acceptor.clone();
                let state = state.clone();
                tokio::spawn(async move {
                    let Ok(tls) = acceptor.accept(tcp).await else { return };
                    let has_client_cert = tls.get_ref().1.peer_certificates()
                        .map(|c| !c.is_empty()).unwrap_or(false);
                    let Ok(mut conn) = h2::server::handshake(tls).await else { return };
                    while let Some(Ok((request, send_response))) = conn.accept().await {
                        handle_request(request, send_response, &state, has_client_cert).await;
                    }
                });
            }
        });

        Ok(MockServer { addr, task })
    }

    /// The address the server listens on.
    pub fn addr(&self) -> SocketAddr {
        self.addr
    }

    /// Stops the server.
    pub fn stop(self) {
        self.task.abort();
    }
}

fn build_server_config(opts: &MockServerOptions) -> Result<ServerConfig> {
    let mut cert_cursor = std::io::Cursor::new(&opts.server_certificate_pem);
    let certs: Vec<CertificateDer<'static>> = rustls_pemfile::certs(&mut cert_cursor)
        .collect::<std::result::Result<_, _>>()
        .map_err(|e| crate::error::Error::InvalidArgument(format!("bad server cert: {e}")))?;
    let mut key_cursor = std::io::Cursor::new(&opts.server_private_key_pem);
    let key: PrivateKeyDer<'static> = rustls_pemfile::private_key(&mut key_cursor)
        .map_err(|e| crate::error::Error::InvalidArgument(format!("bad server key: {e}")))?
        .ok_or_else(|| crate::error::Error::InvalidArgument("no server key".into()))?;

    let builder = ServerConfig::builder_with_provider(crate::connection::ring_provider())
        .with_safe_default_protocol_versions()
        .expect("rustls safe default protocol versions");
    let mut config = if opts.request_client_certificate {
        let mut roots = RootCertStore::empty();
        for pem in &opts.client_ca_pem {
            let mut cursor = std::io::Cursor::new(pem);
            for cert in rustls_pemfile::certs(&mut cursor).flatten() {
                let _ = roots.add(cert);
            }
        }
        let verifier = WebPkiClientVerifier::builder_with_provider(Arc::new(roots), crate::connection::ring_provider())
            .allow_unauthenticated()
            .build()
            .map_err(|e| crate::error::Error::InvalidArgument(format!("client verifier: {e}")))?;
        builder.with_client_cert_verifier(verifier).with_single_cert(certs, key)
            .map_err(|e| crate::error::Error::InvalidArgument(format!("server cert: {e}")))?
    } else {
        builder.with_no_client_auth().with_single_cert(certs, key)
            .map_err(|e| crate::error::Error::InvalidArgument(format!("server cert: {e}")))?
    };
    config.alpn_protocols = vec![b"h2".to_vec()];
    Ok(config)
}

fn random_uuid() -> String {
    let mut b = [0u8; 16];
    rand::thread_rng().fill_bytes(&mut b);
    b[6] = (b[6] & 0x0f) | 0x40;
    b[8] = (b[8] & 0x3f) | 0x80;
    format!(
        "{}-{}-{}-{}-{}",
        hex(&b[0..4]), hex(&b[4..6]), hex(&b[6..8]), hex(&b[8..10]), hex(&b[10..16])
    )
}

fn hex(b: &[u8]) -> String {
    b.iter().map(|x| format!("{x:02x}")).collect()
}

fn base_topic(topic: &str) -> &str {
    const SUFFIXES: &[&str] = &[
        ".push-type.liveactivity", ".push-type.widgets", ".push-type.controls",
        ".push-type.accessory", ".pushkit.fileprovider", ".location-query",
        ".complication", ".voip-ptt", ".voip",
    ];
    for s in SUFFIXES {
        if let Some(stripped) = topic.strip_suffix(s) {
            return stripped;
        }
    }
    topic
}

async fn handle_request(
    request: http::Request<h2::RecvStream>,
    send_response: h2::server::SendResponse<Bytes>,
    state: &Arc<ServerState>,
    has_client_cert: bool,
) {
    let (parts, mut recv) = request.into_parts();
    let mut body = Vec::new();
    while let Some(chunk) = recv.data().await {
        if let Ok(chunk) = chunk {
            body.extend_from_slice(&chunk);
            let _ = recv.flow_control().release_capacity(chunk.len());
        }
    }
    let path = parts.uri.path().to_string();
    let headers: HashMap<String, String> = parts.headers.iter()
        .filter_map(|(k, v)| v.to_str().ok().map(|v| (k.as_str().to_lowercase(), v.to_string())))
        .collect();
    let method = parts.method.as_str().to_string();

    if let Some(hook) = &state.opts.on_request {
        hook(method.clone(), path.clone(), headers.clone());
    }

    if path.starts_with("/1/apps/") {
        handle_channel(&method, &path, &headers, &body, send_response, state, has_client_cert).await;
        return;
    }

    let is_broadcast = path.starts_with(BROADCAST_PATH_PREFIX);
    let rejection = if is_broadcast {
        validate_broadcast(state, &headers, &method, path.trim_start_matches(BROADCAST_PATH_PREFIX), &body, has_client_cert).await
    } else {
        validate_notification(state, &headers, &method, &path, &body, has_client_cert).await
    };

    match rejection {
        Some((reason, timestamp)) => {
            let status = rejection_status(&reason).unwrap_or(400);
            let mut err = json!({"reason": reason});
            if let Some(ts) = timestamp {
                err["timestamp"] = json!(ts);
            }
            let id_header = if is_broadcast { "apns-request-id" } else { "apns-id" };
            let id = headers.get(id_header).cloned().unwrap_or_else(random_uuid);
            send_json(send_response, status, &[(id_header, &id)], Some(err.to_string().as_bytes()));
        }
        None => {
            if is_broadcast {
                let id = headers.get("apns-request-id").cloned().unwrap_or_else(random_uuid);
                let unique = random_uuid();
                send_json(send_response, 200, &[("apns-request-id", &id), ("apns-unique-id", &unique)], None);
            } else {
                let id = headers.get("apns-id").cloned().unwrap_or_else(random_uuid);
                let unique = random_uuid();
                send_json(send_response, 200, &[("apns-id", &id), ("apns-unique-id", &unique)], None);
            }
        }
    }
}

fn send_json(
    mut send_response: h2::server::SendResponse<Bytes>,
    status: u16,
    headers: &[(&str, &str)],
    body: Option<&[u8]>,
) {
    let mut builder = http::Response::builder().status(status);
    for (k, v) in headers {
        builder = builder.header(*k, *v);
    }
    let end_stream = body.is_none();
    let Ok(response) = builder.body(()) else { return };
    let Ok(mut stream) = send_response.send_response(response, end_stream) else { return };
    if let Some(body) = body {
        let _ = stream.send_data(Bytes::copy_from_slice(body), true);
    }
}

async fn verify_auth(
    state: &Arc<ServerState>,
    headers: &HashMap<String, String>,
    topic: &str,
    topic_mismatch: &str,
    has_client_cert: bool,
) -> Option<String> {
    if has_client_cert {
        if let Some(cert_topic) = &state.opts.tls_topic {
            let allowed = [cert_topic.clone(), format!("{cert_topic}.voip"), format!("{cert_topic}.complication")];
            if !allowed.iter().any(|t| t == topic) {
                return Some(if topic_mismatch.is_empty() { "BadTopic".into() } else { topic_mismatch.into() });
            }
            return None;
        }
        return Some("BadTopic".into());
    }

    let auth = headers.get("authorization").map(|s| s.as_str()).unwrap_or("");
    let encoded = auth.strip_prefix("bearer").map(|s| s.trim()).unwrap_or("");
    if encoded.is_empty() {
        return Some("MissingProviderToken".into());
    }
    let Ok(token) = AuthenticationToken::parse(encoded) else {
        return Some("InvalidProviderToken".into());
    };
    let vk = state.opts.verification_keys.iter().find(|k| k.key.key_id == token.key_id);
    let Some(vk) = vk else { return Some("InvalidProviderToken".into()); };
    if !token.verify_signature(&vk.key) {
        return Some("InvalidProviderToken".into());
    }
    let now = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_secs() as i64;
    if now > token.issued_at + 3600 {
        return Some("ExpiredProviderToken".into());
    }
    let allowed = vk.topics.iter().any(|t| t == topic || t == base_topic(topic));
    if !allowed {
        return Some(if topic_mismatch.is_empty() { "InvalidProviderToken".into() } else { topic_mismatch.into() });
    }
    None
}

fn is_valid_priority(headers: &HashMap<String, String>) -> bool {
    match headers.get("apns-priority") {
        Some(p) => matches!(p.as_str(), "10" | "5" | "1"),
        None => true,
    }
}

async fn validate_notification(
    state: &Arc<ServerState>,
    headers: &HashMap<String, String>,
    method: &str,
    path: &str,
    body: &[u8],
    has_client_cert: bool,
) -> Option<(String, Option<i64>)> {
    if let Some(id) = headers.get("apns-id") {
        if !is_uuid(id) { return Some(("BadMessageId".into(), None)); }
    }
    if method != "POST" { return Some(("MethodNotAllowed".into(), None)); }
    let Some(topic) = headers.get("apns-topic") else { return Some(("MissingTopic".into(), None)); };
    if let Some(cid) = headers.get("apns-collapse-id") {
        if cid.len() > 64 { return Some(("BadCollapseId".into(), None)); }
    }
    if !is_valid_priority(headers) { return Some(("BadPriority".into(), None)); }
    if let Some(pt) = headers.get("apns-push-type") {
        if crate::notification::PushType::from_header_value(pt).is_none() {
            return Some(("InvalidPushType".into(), None));
        }
    }
    if path == APNS_PATH_PREFIX { return Some(("MissingDeviceToken".into(), None)); }
    let Some(device_token) = path.strip_prefix(APNS_PATH_PREFIX) else {
        return Some(("BadPath".into(), None));
    };
    if !is_device_token(device_token) { return Some(("BadDeviceToken".into(), None)); }
    if state.opts.accept_all {
        if body.is_empty() { return Some(("PayloadEmpty".into(), None)); }
        let max = if headers.get("apns-push-type").map(|s| s.as_str()) == Some("voip") { 5120 } else { 4096 };
        if body.len() > max { return Some(("PayloadTooLarge".into(), None)); }
        return None;
    }
    if let Some(ts) = state.opts.expiration_timestamps_by_device_token.get(device_token) {
        return Some(("Unregistered".into(), Some(*ts)));
    }
    let registered = state.opts.device_tokens_by_topic.get(topic.as_str())
        .map(|t| t.iter().any(|x| x == device_token)).unwrap_or(false)
        || state.opts.device_tokens_by_topic.get(base_topic(topic))
            .map(|t| t.iter().any(|x| x == device_token)).unwrap_or(false);
    if !registered { return Some(("DeviceTokenNotForTopic".into(), None)); }

    if let Some(reason) = verify_auth(state, headers, topic, "", has_client_cert).await {
        return Some((reason, None));
    }
    if body.is_empty() { return Some(("PayloadEmpty".into(), None)); }
    let max = if headers.get("apns-push-type").map(|s| s.as_str()) == Some("voip") { 5120 } else { 4096 };
    if body.len() > max { return Some(("PayloadTooLarge".into(), None)); }
    None
}

async fn validate_broadcast(
    state: &Arc<ServerState>,
    headers: &HashMap<String, String>,
    method: &str,
    bundle_id: &str,
    body: &[u8],
    has_client_cert: bool,
) -> Option<(String, Option<i64>)> {
    if let Some(id) = headers.get("apns-request-id") {
        if !is_uuid(id) { return Some(("BadMessageId".into(), None)); }
    }
    if method != "POST" { return Some(("MethodNotAllowed".into(), None)); }
    if bundle_id.is_empty() || bundle_id.contains('/') { return Some(("BadPath".into(), None)); }
    if base_topic(bundle_id) != bundle_id { return Some(("TopicDisallowed".into(), None)); }
    let Some(push_type) = headers.get("apns-push-type") else { return Some(("MissingPushType".into(), None)); };
    if push_type.to_lowercase() != "liveactivity" { return Some(("InvalidPushType".into(), None)); }
    let Some(channel_id) = headers.get("apns-channel-id") else { return Some(("MissingChannelId".into(), None)); };
    if !is_base64(channel_id) { return Some(("BadChannelId".into(), None)); }
    let expiration = headers.get("apns-expiration").map(|s| s.as_str());
    if let Some(exp) = expiration {
        if !exp.chars().all(|c| c.is_ascii_digit()) || exp.is_empty() {
            return Some(("BadExpirationDate".into(), None));
        }
    }
    if !is_valid_priority(headers) { return Some(("BadPriority".into(), None)); }
    if let Some(reason) = verify_auth(state, headers, bundle_id, "TopicMismatch", has_client_cert).await {
        return Some((reason, None));
    }
    let channels = state.channels.lock().await;
    let Some(no_store) = channels.get(bundle_id).and_then(|c| c.get(channel_id)) else {
        return Some(("ChannelNotRegistered".into(), None));
    };
    if *no_store {
        if let Some(exp) = expiration {
            if exp != "0" { return Some(("BadExpirationDate".into(), None)); }
        }
    }
    if body.is_empty() { return Some(("PayloadEmpty".into(), None)); }
    if body.len() > 5120 { return Some(("PayloadTooLarge".into(), None)); }
    None
}

async fn handle_channel(
    method: &str,
    path: &str,
    headers: &HashMap<String, String>,
    body: &[u8],
    send_response: h2::server::SendResponse<Bytes>,
    state: &Arc<ServerState>,
    has_client_cert: bool,
) {
    let request_id = headers.get("apns-request-id").cloned().unwrap_or_else(random_uuid);
    let parts: Vec<&str> = path.split('/').collect();
    // /1/apps/<bundleId>/<resource>
    if parts.len() != 5 || parts[1] != "1" || parts[2] != "apps" {
        channel_error(send_response, "BadPath", &request_id);
        return;
    }
    let bundle_id = parts[3];
    let resource = parts[4];
    if let Some(reason) = verify_auth(state, headers, bundle_id, "TopicMismatch", has_client_cert).await {
        channel_error(send_response, &reason, &request_id);
        return;
    }

    let mut channels = state.channels.lock().await;
    let entry = channels.entry(bundle_id.to_string()).or_default();

    if resource == "all-channels" {
        if method != "GET" { channel_error(send_response, "MethodNotAllowed", &request_id); return; }
        let ids: Vec<String> = entry.keys().cloned().collect();
        let body = json!({"channels": ids}).to_string();
        send_json(send_response, 200, &[("apns-request-id", &request_id)], Some(body.as_bytes()));
        return;
    }
    if resource != "channels" {
        channel_error(send_response, "BadPath", &request_id);
        return;
    }

    match method {
        "POST" => {
            let Ok(value) = serde_json::from_slice::<Value>(body) else {
                channel_error(send_response, "BadRequestParams", &request_id); return;
            };
            let policy = value.get("message-storage-policy").and_then(|v| v.as_u64());
            if !matches!(policy, Some(0) | Some(1)) {
                channel_error(send_response, "BadRequestParams", &request_id); return;
            }
            let mut raw = [0u8; 24];
            rand::thread_rng().fill_bytes(&mut raw);
            let channel_id = base64::engine::general_purpose::STANDARD.encode(raw);
            entry.insert(channel_id.clone(), policy == Some(0));
            send_json(send_response, 201, &[("apns-request-id", &request_id), ("apns-channel-id", &channel_id)], None);
        }
        "GET" => {
            let Some(channel_id) = headers.get("apns-channel-id") else {
                channel_error(send_response, "ChannelNotRegistered", &request_id); return;
            };
            let Some(no_store) = entry.get(channel_id) else {
                channel_error(send_response, "ChannelNotRegistered", &request_id); return;
            };
            let body = json!({"message-storage-policy": if *no_store {0} else {1}, "push-type": "LiveActivity"}).to_string();
            send_json(send_response, 200, &[("apns-request-id", &request_id)], Some(body.as_bytes()));
        }
        "DELETE" => {
            let Some(channel_id) = headers.get("apns-channel-id") else {
                channel_error(send_response, "ChannelNotRegistered", &request_id); return;
            };
            if entry.remove(channel_id).is_none() {
                channel_error(send_response, "ChannelNotRegistered", &request_id); return;
            }
            send_json(send_response, 204, &[("apns-request-id", &request_id)], None);
        }
        _ => channel_error(send_response, "MethodNotAllowed", &request_id),
    }
}

fn channel_error(send_response: h2::server::SendResponse<Bytes>, reason: &str, request_id: &str) {
    let status = rejection_status(reason).unwrap_or(400);
    let body = json!({"reason": reason}).to_string();
    send_json(send_response, status, &[("apns-request-id", request_id)], Some(body.as_bytes()));
}

fn is_uuid(s: &str) -> bool {
    let bytes = s.as_bytes();
    if bytes.len() != 36 { return false; }
    for (i, c) in bytes.iter().enumerate() {
        if matches!(i, 8 | 13 | 18 | 23) {
            if *c != b'-' { return false; }
        } else if !c.is_ascii_hexdigit() {
            return false;
        }
    }
    true
}

fn is_device_token(s: &str) -> bool {
    s.len() == 64 && s.chars().all(|c| c.is_ascii_hexdigit())
}

fn is_base64(s: &str) -> bool {
    !s.is_empty() && s.chars().all(|c| c.is_ascii_alphanumeric() || c == '+' || c == '/' || c == '=')
}
