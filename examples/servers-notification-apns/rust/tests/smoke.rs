use apns_kit_demo_server_rust::{Config, DemoServer};
use serde_json::{json, Value};
use std::path::PathBuf;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::TcpStream;

const SECRET: &str = "test-secret";

fn token() -> String {
    "a".repeat(64)
}

fn fixtures() -> PathBuf {
    PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../../../rust/tests/certs")
}

fn ensure_fixtures() {
    if !fixtures().join("server.pem").exists() {
        let script = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../../../scripts/generate-test-fixtures.sh");
        let out = std::process::Command::new(script).output().expect("run fixture script");
        assert!(out.status.success(), "generate fixtures failed: {}", String::from_utf8_lossy(&out.stderr));
    }
}

async fn start() -> DemoServer {
    ensure_fixtures();
    DemoServer::start(Config {
        host: "127.0.0.1".into(),
        port: 0,
        demo_secret: SECRET.into(),
        mock: true,
        mock_fixtures: fixtures().to_string_lossy().into_owned(),
        topic: "com.example.app".into(),
        ..Default::default()
    })
    .await
    .expect("start server")
}

async fn call(port: u16, method: &str, path: &str, body: Option<Value>, auth: bool) -> (u16, Value) {
    let mut stream = TcpStream::connect(("127.0.0.1", port)).await.unwrap();
    let body_str = body.map(|b| b.to_string()).unwrap_or_default();
    let mut req = format!(
        "{method} {path} HTTP/1.1\r\nHost: localhost\r\nContent-Type: application/json\r\nContent-Length: {}\r\n",
        body_str.len()
    );
    if auth {
        req.push_str(&format!("Authorization: Bearer {SECRET}\r\n"));
    }
    req.push_str("\r\n");
    req.push_str(&body_str);
    stream.write_all(req.as_bytes()).await.unwrap();
    let mut resp = Vec::new();
    stream.read_to_end(&mut resp).await.unwrap();
    let text = String::from_utf8_lossy(&resp).to_string();
    let status: u16 = text.split_whitespace().nth(1).unwrap().parse().unwrap();
    let body = text.split("\r\n\r\n").nth(1).unwrap_or("");
    let json = if body.is_empty() { Value::Null } else { serde_json::from_str(body).unwrap() };
    (status, json)
}

#[tokio::test]
async fn health_is_open() {
    let server = start().await;
    let (status, json) = call(server.port(), "GET", "/health", None, false).await;
    assert_eq!(status, 200);
    assert_eq!(json["language"], "rust");
    assert_eq!(json["mock"], true);
    server.stop().await;
}

#[tokio::test]
async fn protected_routes_require_secret() {
    let server = start().await;
    let (status, json) = call(server.port(), "POST", "/v1/registrations", Some(json!({"kind":"device","token":token()})), false).await;
    assert_eq!(status, 401);
    assert_eq!(json["error"]["code"], "unauthorized");
    server.stop().await;
}

#[tokio::test]
async fn register_alert_activity_delete() {
    let server = start().await;
    let port = server.port();
    let (status, dev) = call(port, "POST", "/v1/registrations", Some(json!({"kind":"device","token":token()})), true).await;
    assert_eq!(status, 201);
    let device_id = dev["id"].as_str().unwrap().to_string();

    let (status, alert) = call(port, "POST", "/v1/notifications", Some(json!({"registrationId":device_id,"title":"t","body":"b"})), true).await;
    assert_eq!(status, 200);
    assert_eq!(alert["accepted"], true);
    assert!(alert["apnsId"].as_str().is_some());

    let (_, act) = call(port, "POST", "/v1/registrations", Some(json!({"kind":"activity","token":token()})), true).await;
    let activity_id = act["id"].as_str().unwrap().to_string();
    let (status, upd) = call(port, "POST", &format!("/v1/live-activities/{activity_id}/updates"), Some(json!({"contentState":{"progress":0.5}})), true).await;
    assert_eq!(status, 200);
    assert_eq!(upd["accepted"], true);
    let (status, end) = call(port, "POST", &format!("/v1/live-activities/{activity_id}/end"), Some(json!({"contentState":{"progress":1}})), true).await;
    assert_eq!(status, 200);
    assert_eq!(end["accepted"], true);

    let (status, _) = call(port, "DELETE", &format!("/v1/registrations/{device_id}"), None, true).await;
    assert_eq!(status, 204);
    let (status, _) = call(port, "POST", "/v1/notifications", Some(json!({"registrationId":device_id,"title":"t","body":"b"})), true).await;
    assert_eq!(status, 404);
    server.stop().await;
}

#[tokio::test]
async fn wrong_token_kind() {
    let server = start().await;
    let port = server.port();
    let (_, dev) = call(port, "POST", "/v1/registrations", Some(json!({"kind":"device","token":token()})), true).await;
    let id = dev["id"].as_str().unwrap();
    let (status, json) = call(port, "POST", &format!("/v1/live-activities/{id}/updates"), Some(json!({"contentState":{}})), true).await;
    assert_eq!(status, 400);
    assert_eq!(json["error"]["code"], "wrong_token_kind");
    server.stop().await;
}

#[tokio::test]
async fn body_limit() {
    let server = start().await;
    let big = json!({"kind":"device","token":token(),"padding":"x".repeat(70000)});
    let (status, _) = call(server.port(), "POST", "/v1/registrations", Some(big), true).await;
    assert_eq!(status, 413);
    server.stop().await;
}
