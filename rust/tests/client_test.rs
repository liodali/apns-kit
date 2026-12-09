use apns_kit::*;
use std::collections::HashMap;
use std::time::Duration;

const TOPIC: &str = "com.example.app";

fn device_token() -> String { "a".repeat(64) }
fn unregistered_token() -> String { "b".repeat(64) }

struct Env {
    server: MockServer,
    host: String,
    port: u16,
    key: SigningKey,
    ca: Vec<u8>,
}

async fn env(request_client_cert: bool, channels: Vec<MockBroadcastChannel>) -> Env {
    let server_pem = std::fs::read("tests/certs/server.pem").unwrap();
    let server_key = std::fs::read("tests/certs/server.key").unwrap();
    let ca = std::fs::read("tests/certs/ca.pem").unwrap();
    let key = SigningKey::load_pkcs8_file("tests/certs/AuthKey_TESTKEY123.p8", "TEAMID1234", "TESTKEY123").unwrap();

    let mut device_tokens = HashMap::new();
    device_tokens.insert(TOPIC.to_string(), vec![device_token()]);
    let mut expired = HashMap::new();
    expired.insert(unregistered_token(), 1700000000000i64);

    let server = MockServer::start(MockServerOptions {
        server_certificate_pem: server_pem,
        server_private_key_pem: server_key,
        request_client_certificate: request_client_cert,
        client_ca_pem: vec![ca.clone()],
        tls_topic: Some(TOPIC.into()),
        device_tokens_by_topic: device_tokens,
        expiration_timestamps_by_device_token: expired,
        verification_keys: vec![MockVerificationKey { key: key.verification_key(), topics: vec![TOPIC.into()] }],
        broadcast_channels: channels,
        on_request: None,
        accept_all: false,
    }).await.unwrap();

    let addr = server.addr();
    Env { server, host: addr.ip().to_string(), port: addr.port(), key, ca }
}

impl Env {
    fn opts(&self) -> ClientOptions {
        ClientOptions {
            host: self.host.clone(),
            port: Some(self.port),
            signing_key: Some(self.key.clone()),
            trusted_server_certificates: vec![self.ca.clone()],
            close_after_idle: Some(Duration::ZERO),
            ..Default::default()
        }
    }
}

#[tokio::test]
async fn accepts() {
    let e = env(false, vec![]).await;
    let client = Client::new(e.opts()).unwrap();
    let resp = client.send_notification(&Notification {
        token: device_token(), topic: TOPIC.into(), push_type: Some(PushType::Alert),
        payload: PayloadBuilder::new().alert_body("Hello").build(),
        ..Default::default()
    }).await.unwrap();
    assert!(resp.accepted);
    assert_eq!(resp.status_code, 200);
    assert!(resp.apns_id.is_some());
    client.close().await;
    e.server.stop();
}

#[tokio::test]
async fn echoes_apns_id() {
    let e = env(false, vec![]).await;
    let client = Client::new(e.opts()).unwrap();
    let id = "123e4567-e89b-12d3-a456-4266554400a0";
    let resp = client.send_notification(&Notification {
        token: device_token(), topic: TOPIC.into(), payload: "{}".into(),
        apns_id: Some(id.into()), ..Default::default()
    }).await.unwrap();
    assert_eq!(resp.apns_id.as_deref(), Some(id));
    client.close().await;
    e.server.stop();
}

#[tokio::test]
async fn rejections() {
    let e = env(false, vec![]).await;
    let client = Client::new(e.opts()).unwrap();
    let resp = client.send_notification(&Notification {
        token: "c".repeat(64), topic: TOPIC.into(), payload: "{}".into(), ..Default::default()
    }).await.unwrap();
    assert!(!resp.accepted);
    assert_eq!(resp.rejection_reason.as_deref(), Some("DeviceTokenNotForTopic"));

    let resp = client.send_notification(&Notification {
        token: "not-a-token".into(), topic: TOPIC.into(), payload: "{}".into(), ..Default::default()
    }).await.unwrap();
    assert_eq!(resp.rejection_reason.as_deref(), Some("BadDeviceToken"));
    client.close().await;
    e.server.stop();
}

#[tokio::test]
async fn unregistered_timestamp() {
    let e = env(false, vec![]).await;
    let client = Client::new(e.opts()).unwrap();
    let resp = client.send_notification(&Notification {
        token: unregistered_token(), topic: TOPIC.into(), payload: "{}".into(), ..Default::default()
    }).await.unwrap();
    assert_eq!(resp.rejection_reason.as_deref(), Some("Unregistered"));
    assert_eq!(resp.status_code, 410);
    assert_eq!(resp.token_invalidation_timestamp, Some(1700000000000));
    client.close().await;
    e.server.stop();
}

#[tokio::test]
async fn payload_too_large() {
    let e = env(false, vec![]).await;
    let client = Client::new(e.opts()).unwrap();
    let payload = PayloadBuilder::new().custom_property("blob", serde_json::json!("x".repeat(5000))).unwrap().build();
    let resp = client.send_notification(&Notification {
        token: device_token(), topic: TOPIC.into(), payload, ..Default::default()
    }).await.unwrap();
    assert_eq!(resp.rejection_reason.as_deref(), Some("PayloadTooLarge"));
    assert_eq!(resp.status_code, 413);
    client.close().await;
    e.server.stop();
}

#[tokio::test]
async fn live_activity() {
    let e = env(false, vec![]).await;
    let client = Client::new(e.opts()).unwrap();
    let payload = LiveActivityPayloadBuilder::new()
        .event(LiveActivityEvent::Update)
        .content_state(serde_json::json!({"homeScore": 2}).as_object().unwrap().clone())
        .build().unwrap();
    let la = LiveActivityNotification::new(device_token(), TOPIC, payload, DeliveryPriority::ConservePower).unwrap();
    let resp = client.send_notification(&la.to_notification()).await.unwrap();
    assert!(resp.accepted);
    client.close().await;
    e.server.stop();
}

#[tokio::test]
async fn multiplexing() {
    let e = env(false, vec![]).await;
    let mut opts = e.opts();
    opts.concurrent_connections = 2;
    let client = std::sync::Arc::new(Client::new(opts).unwrap());
    let mut handles = vec![];
    for _ in 0..25 {
        let c = client.clone();
        handles.push(tokio::spawn(async move {
            c.send_notification(&Notification {
                token: device_token(), topic: TOPIC.into(), payload: "{}".into(), ..Default::default()
            }).await.unwrap().accepted
        }));
    }
    for h in handles {
        assert!(h.await.unwrap());
    }
    client.close().await;
    e.server.stop();
}

#[tokio::test]
async fn closed_client() {
    let e = env(false, vec![]).await;
    let client = Client::new(e.opts()).unwrap();
    client.close().await;
    let err = client.send_notification(&Notification {
        token: device_token(), topic: TOPIC.into(), payload: "{}".into(), ..Default::default()
    }).await.unwrap_err();
    assert!(matches!(err, Error::ClientClosed));
    e.server.stop();
}

#[tokio::test]
async fn certificate_auth() {
    let e = env(true, vec![]).await;
    let mut opts = e.opts();
    opts.signing_key = None;
    opts.client_credentials = Some(ClientCredentials {
        certificate_pem: std::fs::read("tests/certs/client.pem").unwrap(),
        private_key_pem: std::fs::read("tests/certs/client.key").unwrap(),
    });
    let client = Client::new(opts).unwrap();
    let resp = client.send_notification(&Notification {
        token: device_token(), topic: TOPIC.into(), payload: "{}".into(), ..Default::default()
    }).await.unwrap();
    assert!(resp.accepted, "expected accepted with client cert, got {resp:?}");
    client.close().await;
    e.server.stop();
}

#[tokio::test]
async fn broadcast() {
    let channel_id = "YWJjZGVmZ2hpamtsbW5vcA==".to_string();
    let e = env(false, vec![MockBroadcastChannel {
        bundle_id: TOPIC.into(), channel_id: channel_id.clone(), no_message_stored: true,
    }]).await;
    let client = Client::new(e.opts()).unwrap();
    let payload = LiveActivityPayloadBuilder::new()
        .event(LiveActivityEvent::Update)
        .content_state(serde_json::json!({"homeScore": 2}).as_object().unwrap().clone())
        .build().unwrap();

    let resp = client.send_broadcast_notification(&BroadcastNotification {
        bundle_id: TOPIC.into(), channel_id: channel_id.clone(), payload,
        expiration: None, priority: None, apns_request_id: None,
    }).await.unwrap();
    assert!(resp.accepted);
    assert!(resp.apns_unique_id.is_some());

    let resp = client.send_broadcast_notification(&BroadcastNotification {
        bundle_id: TOPIC.into(), channel_id: "dW5rbm93bg==".into(), payload: "{}".into(),
        expiration: None, priority: None, apns_request_id: None,
    }).await.unwrap();
    assert_eq!(resp.rejection_reason.as_deref(), Some("ChannelNotRegistered"));

    let resp = client.send_broadcast_notification(&BroadcastNotification {
        bundle_id: TOPIC.into(), channel_id, payload: "{}".into(),
        expiration: Some(Expiration::At(1700000000)), priority: None, apns_request_id: None,
    }).await.unwrap();
    assert_eq!(resp.rejection_reason.as_deref(), Some("BadExpirationDate"));
    client.close().await;
    e.server.stop();
}

#[tokio::test]
async fn channel_crud() {
    let e = env(false, vec![]).await;
    let cm = ChannelManagementClient::new(e.opts()).unwrap();
    let created = cm.create_channel(TOPIC, MessageStoragePolicy::NoMessageStored, None).await.unwrap();
    assert!(!created.channel_id.is_empty());

    let read = cm.read_channel(TOPIC, &created.channel_id, None).await.unwrap();
    assert_eq!(read.message_storage_policy, Some(MessageStoragePolicy::NoMessageStored));
    assert_eq!(read.push_type, "LiveActivity");

    let (list, _) = cm.list_channels(TOPIC, None).await.unwrap();
    assert!(list.contains(&created.channel_id));

    cm.delete_channel(TOPIC, &created.channel_id, None).await.unwrap();
    let err = cm.read_channel(TOPIC, &created.channel_id, None).await.unwrap_err();
    match err {
        Error::ChannelManagement { reason, .. } => assert_eq!(reason.as_deref(), Some("ChannelNotRegistered")),
        other => panic!("expected ChannelManagement error, got {other:?}"),
    }
    cm.close().await;
    e.server.stop();
}


#[tokio::test]
async fn socket_factory_is_used() {
    use std::sync::atomic::{AtomicUsize, Ordering};
    use std::sync::Arc;

    let e = env(false, vec![]).await;
    let calls = Arc::new(AtomicUsize::new(0));
    let calls_in_factory = calls.clone();

    let mut opts = e.opts();
    opts.socket_factory = Some(Arc::new(move |host: String, port: u16| {
        let calls = calls_in_factory.clone();
        Box::pin(async move {
            calls.fetch_add(1, Ordering::SeqCst);
            tokio::net::TcpStream::connect((host.as_str(), port)).await
        })
    }));

    let client = Client::new(opts).unwrap();
    let resp = client.send_notification(&Notification {
        token: device_token(), topic: TOPIC.into(), payload: "{}".into(), ..Default::default()
    }).await.unwrap();
    assert!(resp.accepted);
    assert!(calls.load(Ordering::SeqCst) >= 1, "socket factory was never called");
    client.close().await;
    e.server.stop();
}

// X6: an invalid port is rejected.
#[tokio::test]
async fn invalid_port_rejected() {
    let env = env(false, vec![]).await;
    let mut opts = env.opts();
    opts.port = Some(0);
    assert!(Client::new(opts).is_err());
}

// X4: the Rust client exposes a metrics surface (connection lifecycle + sends).
#[derive(Default)]
struct RecordingMetrics {
    added: std::sync::atomic::AtomicUsize,
    removed: std::sync::atomic::AtomicUsize,
    sent: std::sync::atomic::AtomicUsize,
    acknowledged: std::sync::atomic::AtomicUsize,
}
impl Metrics for RecordingMetrics {
    fn connection_added(&self) { self.added.fetch_add(1, std::sync::atomic::Ordering::SeqCst); }
    fn connection_removed(&self) { self.removed.fetch_add(1, std::sync::atomic::Ordering::SeqCst); }
    fn notification_sent(&self, _: &str) { self.sent.fetch_add(1, std::sync::atomic::Ordering::SeqCst); }
    fn notification_acknowledged(&self, _: u16, _: Duration) { self.acknowledged.fetch_add(1, std::sync::atomic::Ordering::SeqCst); }
}

#[tokio::test]
async fn metrics_report_lifecycle_and_sends() {
    let e = env(false, vec![]).await;
    let metrics = std::sync::Arc::new(RecordingMetrics::default());
    let mut opts = e.opts();
    opts.metrics = Some(metrics.clone());
    let client = Client::new(opts).unwrap();
    client.send_notification(&Notification {
        token: device_token(), topic: TOPIC.into(), push_type: Some(PushType::Alert),
        payload: PayloadBuilder::new().alert_body("Hello").build(),
        ..Default::default()
    }).await.unwrap();
    client.close().await;
    use std::sync::atomic::Ordering;
    assert_eq!(metrics.sent.load(Ordering::SeqCst), 1);
    assert_eq!(metrics.acknowledged.load(Ordering::SeqCst), 1);
    assert_eq!(metrics.added.load(Ordering::SeqCst), 1);
    assert_eq!(metrics.removed.load(Ordering::SeqCst), 1);
    e.server.stop();
}

// M4: validation catches invariants broken by mutating public fields.
#[test]
fn live_activity_validate_rejects_mutation() {
    let mut la = LiveActivityNotification::new("tok", "com.example.app", "{}", DeliveryPriority::Immediate).unwrap();
    assert!(la.validate().is_ok());
    la.priority = DeliveryPriority::DoNotAwaken; // invalid for Live Activity
    assert!(la.validate().is_err());
    la.priority = DeliveryPriority::Immediate;
    la.topic = "com.example.app".into(); // suffix removed
    assert!(la.validate().is_err());
}

// X1: a reply body exceeding max_response_body_size is rejected.
#[tokio::test]
async fn response_body_size_limit() {
    let e = env(false, vec![]).await;
    let mut opts = e.opts();
    opts.max_response_body_size = Some(5);
    let client = Client::new(opts).unwrap();
    let err = client.send_notification(&Notification {
        token: unregistered_token(), topic: TOPIC.into(), push_type: Some(PushType::Alert),
        payload: PayloadBuilder::new().alert_body("hi").build(),
        ..Default::default()
    }).await.unwrap_err();
    assert!(matches!(err, Error::ResponseTooLarge), "got {err:?}");
    client.close().await;
    e.server.stop();
}

// B5: the full Live Activity invariants (priority AND topic suffix) are enforced
// at the send boundary and by the checked conversion, even after mutation.
#[tokio::test]
async fn live_activity_send_boundary_full_invariants() {
    let e = env(false, vec![]).await;
    let client = Client::new(e.opts()).unwrap();
    let mut la = LiveActivityNotification::new(device_token(), TOPIC, "{}", DeliveryPriority::Immediate).unwrap();

    la.topic = "com.example.app".into(); // suffix removed
    assert!(la.to_notification_checked().is_err());
    assert!(client.send_notification(&la.to_notification()).await.is_err());

    la.topic = live_activity_topic(TOPIC);
    la.priority = DeliveryPriority::DoNotAwaken; // invalid for Live Activity
    assert!(la.to_notification_checked().is_err());
    assert!(client.send_notification(&la.to_notification()).await.is_err());

    client.close().await;
    e.server.stop();
}

// accept_all is an additive demo/benchmark option: it accepts any well-formed
// notification without token-registration or provider-token validation, while
// keeping structural checks. It defaults to false (strict validation).
#[tokio::test]
async fn mock_accept_all_accepts_unregistered_token() {
    let server_pem = std::fs::read("tests/certs/server.pem").unwrap();
    let server_key = std::fs::read("tests/certs/server.key").unwrap();
    let ca = std::fs::read("tests/certs/ca.pem").unwrap();
    let key = SigningKey::load_pkcs8_file("tests/certs/AuthKey_TESTKEY123.p8", "TEAMID1234", "TESTKEY123").unwrap();
    let server = MockServer::start(MockServerOptions {
        server_certificate_pem: server_pem,
        server_private_key_pem: server_key,
        accept_all: true,
        ..Default::default()
    })
    .await
    .unwrap();
    let addr = server.addr();
    let client = Client::new(ClientOptions {
        host: addr.ip().to_string(),
        port: Some(addr.port()),
        signing_key: Some(key),
        trusted_server_certificates: vec![ca],
        close_after_idle: Some(Duration::ZERO),
        ..Default::default()
    })
    .unwrap();
    let n = Notification {
        token: "f".repeat(64),
        topic: TOPIC.into(),
        push_type: Some(PushType::Alert),
        payload: r#"{"aps":{"alert":"hi"}}"#.into(),
        ..Default::default()
    };
    let resp = client.send_notification(&n).await.unwrap();
    assert!(resp.accepted, "accept_all should accept an arbitrary token: {:?}", resp.rejection_reason);
    client.close().await;
    server.stop();
}
