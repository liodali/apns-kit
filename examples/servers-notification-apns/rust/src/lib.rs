//! Dart-free Rust demo notification backend for apns-kit. Implements the shared
//! contract (../contract/README.md) and imports the local apns-kit crate for APNs
//! transport and JWT signing. The HTTP API is a minimal HTTP/1.1 server on tokio.

use apns_kit::*;
use serde_json::{json, Map, Value};
use std::collections::HashMap;
use std::sync::Arc;
use std::time::{Duration, SystemTime, UNIX_EPOCH};
use tokio::io::{AsyncReadExt, AsyncWriteExt, BufReader};
use tokio::net::{TcpListener, TcpStream};
use tokio::sync::Mutex;

const LANGUAGE: &str = "rust";
const VERSION: &str = "0.1.0";

#[derive(Clone)]
pub struct Config {
    pub host: String,
    pub port: u16,
    pub demo_secret: String,
    pub mock: bool,
    pub mock_fixtures: String,
    pub key_path: String,
    pub key_id: String,
    pub team_id: String,
    pub topic: String,
    pub production: bool,
    pub max_body_bytes: usize,
    pub registration_ttl: Duration,
    pub max_registrations: usize,
}

impl Default for Config {
    fn default() -> Self {
        Config {
            host: "127.0.0.1".into(),
            port: 8080,
            demo_secret: String::new(),
            mock: false,
            mock_fixtures: "../../../rust/tests/certs".into(),
            key_path: String::new(),
            key_id: String::new(),
            team_id: String::new(),
            topic: String::new(),
            production: false,
            max_body_bytes: 65536,
            registration_ttl: Duration::from_secs(3600),
            max_registrations: 1000,
        }
    }
}

fn env_int(name: &str, def: u64) -> u64 {
    std::env::var(name).ok().and_then(|v| v.parse().ok()).unwrap_or(def)
}

impl Config {
    pub fn from_env() -> Config {
        let v = |n: &str| std::env::var(n).unwrap_or_default();
        Config {
            host: if v("HOST").is_empty() { "127.0.0.1".into() } else { v("HOST") },
            port: env_int("PORT", 8080) as u16,
            demo_secret: v("DEMO_SECRET"),
            mock: v("APNS_MOCK") == "1",
            mock_fixtures: if v("APNS_MOCK_FIXTURES").is_empty() { "../../../rust/tests/certs".into() } else { v("APNS_MOCK_FIXTURES") },
            key_path: v("APNS_KEY_PATH"),
            key_id: v("APNS_KEY_ID"),
            team_id: v("APNS_TEAM_ID"),
            topic: v("APNS_TOPIC"),
            production: v("APNS_PRODUCTION") == "1",
            max_body_bytes: env_int("MAX_BODY_BYTES", 65536) as usize,
            registration_ttl: Duration::from_secs(env_int("REGISTRATION_TTL_SECONDS", 3600)),
            max_registrations: env_int("MAX_REGISTRATIONS", 1000) as usize,
        }
    }
}

struct Registration {
    kind: String,
    token: String,
    expires_at: SystemTime,
}

struct State {
    config: Config,
    registrations: Mutex<HashMap<String, Registration>>,
    client: Client,
    // Held to keep the in-process mock alive for the server's lifetime.
    #[allow(dead_code)]
    mock: Option<MockServer>,
}

pub struct DemoServer {
    state: Arc<State>,
    port: u16,
    task: tokio::task::JoinHandle<()>,
}

fn format_iso(t: SystemTime) -> String {
    let secs = t.duration_since(UNIX_EPOCH).unwrap().as_secs();
    let days = (secs / 86400) as i64;
    let rem = secs % 86400;
    let (y, m, d) = civil_from_days(days);
    format!("{:04}-{:02}-{:02}T{:02}:{:02}:{:02}Z", y, m, d, rem / 3600, (rem % 3600) / 60, rem % 60)
}

fn civil_from_days(z: i64) -> (i64, u32, u32) {
    let z = z + 719468;
    let era = if z >= 0 { z } else { z - 146096 } / 146097;
    let doe = z - era * 146097;
    let yoe = (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365;
    let y = yoe + era * 400;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let d = (doy - (153 * mp + 2) / 5 + 1) as u32;
    let m = if mp < 10 { mp + 3 } else { mp - 9 } as u32;
    (if m <= 2 { y + 1 } else { y }, m, d)
}

fn new_id() -> String {
    use rand::Rng;
    let mut b = [0u8; 16];
    rand::thread_rng().fill(&mut b);
    b.iter().map(|x| format!("{x:02x}")).collect()
}

fn is_hex_token(t: &str) -> bool {
    t.len() >= 64 && t.chars().all(|c| c.is_ascii_hexdigit())
}

fn err_body(code: &str, message: &str) -> Value {
    json!({ "error": { "code": code, "message": message } })
}

fn delivery_result(resp: &Response) -> Value {
    let mut m = Map::new();
    m.insert("accepted".into(), json!(resp.accepted));
    m.insert("apnsId".into(), json!(resp.apns_id));
    if !resp.accepted {
        m.insert("rejectionReason".into(), json!(resp.rejection_reason));
        m.insert("tokenInvalidationTimestamp".into(), json!(resp.token_invalidation_timestamp));
    }
    Value::Object(m)
}

fn delivery_error(err: &Error) -> (u16, Value) {
    match err {
        Error::AcquireTimeout(_) | Error::ConnectionTimeout(_) => {
            (504, err_body("deadline_exceeded", "request deadline exceeded or cancelled"))
        }
        Error::DeliveryUnknown => (502, err_body("delivery_unknown", "delivery outcome unknown; not retried")),
        _ => (502, err_body("apns_unavailable", "APNs transport error")),
    }
}

impl State {
    async fn prune(&self) {
        let now = SystemTime::now();
        self.registrations.lock().await.retain(|_, r| r.expires_at > now);
    }

    async fn get(&self, id: &str) -> Option<(String, String)> {
        self.prune().await;
        self.registrations.lock().await.get(id).map(|r| (r.kind.clone(), r.token.clone()))
    }

    async fn route(&self, method: &str, path: &str, body: &[u8]) -> (u16, Value) {
        if method == "GET" && path == "/health" {
            self.prune().await;
            let n = self.registrations.lock().await.len();
            return (200, json!({ "status": "ok", "language": LANGUAGE, "version": VERSION, "mock": self.config.mock, "registrations": n }));
        }
        // Auth is checked by the caller (handle_connection) via the Authorization header.
        if method == "GET" && path == "/v1/registrations" {
            self.prune().await;
            let regs = self.registrations.lock().await;
            let list: Vec<Value> = regs
                .iter()
                .map(|(id, r)| {
                    let prefix: String = r.token.chars().take(10).collect();
                    json!({ "id": id, "kind": r.kind, "tokenPrefix": prefix, "expiresAt": format_iso(r.expires_at) })
                })
                .collect();
            return (200, json!({ "registrations": list }));
        }
        if method == "POST" && path == "/v1/registrations" {
            return self.register(body).await;
        }
        if let Some(id) = path.strip_prefix("/v1/registrations/") {
            if method == "DELETE" && !id.is_empty() && !id.contains('/') {
                self.registrations.lock().await.remove(id);
                return (204, Value::Null);
            }
        }
        if method == "POST" && path == "/v1/notifications" {
            return self.alert(body).await;
        }
        if let Some(rest) = path.strip_prefix("/v1/live-activities/") {
            if let Some((id, action)) = rest.rsplit_once('/') {
                if method == "POST" && (action == "updates" || action == "end") && !id.is_empty() {
                    return self.activity(id, action == "end", body).await;
                }
            }
        }
        (404, err_body("not_found", "no such route"))
    }

    async fn register(&self, body: &[u8]) -> (u16, Value) {
        let Ok(v) = serde_json::from_slice::<Value>(body) else {
            return (400, err_body("invalid_body", "malformed JSON body"));
        };
        let kind = v["kind"].as_str().unwrap_or("");
        let token = v["token"].as_str().unwrap_or("");
        if (kind != "device" && kind != "activity") || !is_hex_token(token) {
            return (400, err_body("invalid_registration", "kind must be device|activity and token a hex string"));
        }
        self.prune().await;
        let mut regs = self.registrations.lock().await;
        if regs.len() >= self.config.max_registrations {
            return (429, err_body("registration_limit", "registration limit reached"));
        }
        let id = new_id();
        let expires_at = SystemTime::now() + self.config.registration_ttl;
        regs.insert(id.clone(), Registration { kind: kind.into(), token: token.to_lowercase(), expires_at });
        (201, json!({ "id": id, "kind": kind, "expiresAt": format_iso(expires_at) }))
    }

    async fn alert(&self, body: &[u8]) -> (u16, Value) {
        let Ok(v) = serde_json::from_slice::<Value>(body) else {
            return (400, err_body("invalid_body", "malformed JSON body"));
        };
        let id = v["registrationId"].as_str().unwrap_or("");
        let Some((kind, token)) = self.get(id).await else {
            return (404, err_body("unknown_registration", "unknown or expired registration"));
        };
        if kind != "device" {
            return (400, err_body("wrong_token_kind", "registration is not a device token"));
        }
        let title = v["title"].as_str().unwrap_or("");
        let alert_body = v["body"].as_str().unwrap_or("");
        if title.is_empty() || alert_body.is_empty() {
            return (400, err_body("invalid_body", "title and body are required strings"));
        }
        let mut builder = PayloadBuilder::new().alert_title(title).alert_body(alert_body);
        if let Some(sound) = v["sound"].as_str() {
            builder = builder.sound(sound);
        }
        let n = Notification { token, topic: self.config.topic.clone(), push_type: Some(PushType::Alert), payload: builder.build(), ..Default::default() };
        match self.client.send_notification(&n).await {
            Ok(resp) => (200, delivery_result(&resp)),
            Err(e) => delivery_error(&e),
        }
    }

    async fn activity(&self, id: &str, ending: bool, body: &[u8]) -> (u16, Value) {
        let Ok(v) = serde_json::from_slice::<Value>(body) else {
            return (400, err_body("invalid_body", "malformed JSON body"));
        };
        let Some((kind, token)) = self.get(id).await else {
            return (404, err_body("unknown_registration", "unknown or expired registration"));
        };
        if kind != "activity" {
            return (400, err_body("wrong_token_kind", "registration is not an activity token"));
        }
        let Some(content_state) = v["contentState"].as_object() else {
            return (400, err_body("invalid_body", "contentState object is required"));
        };
        let mut builder = LiveActivityPayloadBuilder::new()
            .event(if ending { LiveActivityEvent::End } else { LiveActivityEvent::Update })
            .content_state(content_state.clone());
        if let Some(alert) = v["alert"].as_object() {
            let title = alert["title"].as_str().unwrap_or("");
            let abody = alert["body"].as_str().unwrap_or("");
            if !title.is_empty() || !abody.is_empty() {
                builder = builder.alert_title(AlertText::Literal(title.into())).alert_body(AlertText::Literal(abody.into()));
            }
        }
        if !ending {
            if let Some(t) = v["staleDate"].as_str().and_then(parse_iso) {
                builder = builder.stale_date(t);
            }
        }
        if ending {
            let dismiss = v["dismissalDate"].as_str().and_then(parse_iso).unwrap_or(SystemTime::now() + Duration::from_secs(3600));
            builder = builder.dismissal_date(dismiss);
        }
        let payload = match builder.build() {
            Ok(p) => p,
            Err(e) => return (400, err_body("invalid_body", &e.to_string())),
        };
        let la = match LiveActivityNotification::new(token, &self.config.topic, payload, DeliveryPriority::Immediate) {
            Ok(la) => la,
            Err(e) => return (400, err_body("invalid_body", &e.to_string())),
        };
        match self.client.send_notification(&la.to_notification()).await {
            Ok(resp) => (200, delivery_result(&resp)),
            Err(e) => delivery_error(&e),
        }
    }
}

fn parse_iso(s: &str) -> Option<SystemTime> {
    // Minimal RFC3339 (UTC "Z") parser: YYYY-MM-DDTHH:MM:SSZ.
    let s = s.strip_suffix('Z')?;
    let bytes = s.as_bytes();
    if bytes.len() < 19 {
        return None;
    }
    let num = |a: usize, b: usize| -> Option<u64> { s.get(a..b)?.parse().ok() };
    let year = num(0, 4)? as i64;
    let month = num(5, 7)? as u32;
    let day = num(8, 10)? as u32;
    let hour = num(11, 13)?;
    let min = num(14, 16)?;
    let sec = num(17, 19)?;
    let days = days_from_civil(year, month, day);
    Some(UNIX_EPOCH + Duration::from_secs((days as u64) * 86400 + hour * 3600 + min * 60 + sec))
}

fn days_from_civil(y: i64, m: u32, d: u32) -> i64 {
    let y = if m <= 2 { y - 1 } else { y };
    let era = if y >= 0 { y } else { y - 399 } / 400;
    let yoe = y - era * 400;
    let mp = (m as i64 + 9) % 12;
    let doy = (153 * mp + 2) / 5 + d as i64 - 1;
    let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy;
    era * 146097 + doe - 719468
}

async fn setup_apns(config: &Config) -> Result<(Client, Option<MockServer>)> {
    if config.mock {
        let fx = |name: &str| std::fs::read(format!("{}/{}", config.mock_fixtures, name));
        let mock = MockServer::start(MockServerOptions {
            server_certificate_pem: fx("server.pem")?,
            server_private_key_pem: fx("server.key")?,
            accept_all: true,
            ..Default::default()
        })
        .await?;
        let port = mock.addr().port();
        let key = SigningKey::load_pkcs8(&fx("AuthKey_TESTKEY123.p8")?, "TEAMID1234", "TESTKEY123")?;
        let client = Client::new(ClientOptions {
            host: "localhost".into(),
            port: Some(port),
            signing_key: Some(key),
            trusted_server_certificates: vec![fx("ca.pem")?],
            connection_timeout: Some(Duration::from_secs(10)),
            ..Default::default()
        })?;
        Ok((client, Some(mock)))
    } else {
        if config.key_path.is_empty() || config.team_id.is_empty() || config.key_id.is_empty() || config.topic.is_empty() {
            return Err(Error::InvalidArgument("real mode requires APNS_KEY_PATH/KEY_ID/TEAM_ID/TOPIC".into()));
        }
        let key = SigningKey::load_pkcs8_file(&config.key_path, &config.team_id, &config.key_id)?;
        let host = if config.production { PRODUCTION_APNS_HOST } else { DEVELOPMENT_APNS_HOST };
        let client = Client::new(ClientOptions {
            host: host.into(),
            signing_key: Some(key),
            connection_timeout: Some(Duration::from_secs(10)),
            ..Default::default()
        })?;
        Ok((client, None))
    }
}

async fn handle_connection(stream: TcpStream, state: Arc<State>) {
    let _ = handle_connection_inner(stream, state).await;
}

async fn handle_connection_inner(stream: TcpStream, state: Arc<State>) -> std::io::Result<()> {
    let mut reader = BufReader::new(stream);
    let mut request = Vec::new();
    let mut buf = [0u8; 8192];
    // Read until end of headers.
    let header_end = loop {
        if let Some(pos) = find_subslice(&request, b"\r\n\r\n") {
            break pos;
        }
        let n = reader.read(&mut buf).await?;
        if n == 0 {
            return Ok(());
        }
        request.extend_from_slice(&buf[..n]);
        if request.len() > 65536 {
            return Ok(());
        }
    };
    let header_text = String::from_utf8_lossy(&request[..header_end]).to_string();
    let mut lines = header_text.split("\r\n");
    let request_line = lines.next().unwrap_or("");
    let mut parts = request_line.split_whitespace();
    let method = parts.next().unwrap_or("").to_string();
    let path = parts.next().unwrap_or("").to_string();
    let mut content_length = 0usize;
    let mut authorization = String::new();
    for line in lines {
        if let Some((name, value)) = line.split_once(':') {
            let name = name.trim().to_ascii_lowercase();
            let value = value.trim();
            if name == "content-length" {
                content_length = value.parse().unwrap_or(0);
            } else if name == "authorization" {
                authorization = value.to_string();
            }
        }
    }
    let mut body = request[header_end + 4..].to_vec();
    if content_length > state.config.max_body_bytes {
        // Drain the oversized body (bounded) so the peer is not reset mid-upload.
        let hard_cap = state.config.max_body_bytes.saturating_mul(4).max(1 << 20);
        let mut drained = body.len();
        while drained < content_length.min(hard_cap) {
            let n = reader.read(&mut buf).await?;
            if n == 0 {
                break;
            }
            drained += n;
        }
        return write_response(&mut reader, 413, &err_body("payload_too_large", "request body too large")).await;
    }
    while body.len() < content_length {
        let n = reader.read(&mut buf).await?;
        if n == 0 {
            break;
        }
        body.extend_from_slice(&buf[..n]);
    }
    body.truncate(content_length);

    let needs_auth = !(method == "GET" && path == "/health");
    if needs_auth {
        if state.config.demo_secret.is_empty() {
            return write_response(&mut reader, 503, &err_body("not_configured", "DEMO_SECRET is not configured")).await;
        }
        if authorization != format!("Bearer {}", state.config.demo_secret) {
            return write_response(&mut reader, 401, &err_body("unauthorized", "missing or invalid demo access secret")).await;
        }
    }
    let (status, value) = state.route(&method, &path, &body).await;
    write_response(&mut reader, status, &value).await
}

fn find_subslice(haystack: &[u8], needle: &[u8]) -> Option<usize> {
    haystack.windows(needle.len()).position(|w| w == needle)
}

async fn write_response(reader: &mut BufReader<TcpStream>, status: u16, value: &Value) -> std::io::Result<()> {
    let body = if status == 204 || value.is_null() { String::new() } else { serde_json::to_string(value).unwrap_or_default() };
    let reason = match status {
        200 => "OK", 201 => "Created", 204 => "No Content", 400 => "Bad Request", 401 => "Unauthorized",
        404 => "Not Found", 413 => "Payload Too Large", 429 => "Too Many Requests", 502 => "Bad Gateway",
        503 => "Service Unavailable", 504 => "Gateway Timeout", _ => "Internal Server Error",
    };
    let head = format!(
        "HTTP/1.1 {status} {reason}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
        body.len()
    );
    let stream = reader.get_mut();
    stream.write_all(head.as_bytes()).await?;
    stream.write_all(body.as_bytes()).await?;
    stream.flush().await
}

impl DemoServer {
    pub async fn start(config: Config) -> Result<DemoServer> {
        let (client, mock) = setup_apns(&config).await?;
        let state = Arc::new(State { config: config.clone(), registrations: Mutex::new(HashMap::new()), client, mock });
        let listener = TcpListener::bind(format!("{}:{}", config.host, config.port)).await?;
        let port = listener.local_addr()?.port();
        let task_state = state.clone();
        let task = tokio::spawn(async move {
            while let Ok((stream, _)) = listener.accept().await {
                let state = task_state.clone();
                tokio::spawn(handle_connection(stream, state));
            }
        });
        Ok(DemoServer { state, port, task })
    }

    pub fn port(&self) -> u16 {
        self.port
    }

    pub async fn registration_count(&self) -> usize {
        self.state.prune().await;
        self.state.registrations.lock().await.len()
    }

    pub async fn stop(self) {
        self.task.abort();
        self.state.client.close().await;
    }
}
