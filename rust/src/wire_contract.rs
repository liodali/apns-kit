//! Cross-language wire contract test (endpoint review recommendation 4).
//!
//! Asserts Rust's wire output against the shared `spec/wire-contract.json`, so
//! divergence from the other ports is caught even when Rust's own mock agrees
//! with Rust. Lives in-crate because it exercises `pub(crate)` helpers.

use std::collections::{HashMap, HashSet};

use serde_json::{json, Value};

use crate::live_activity::LIVE_ACTIVITY_TOPIC_SUFFIX;
use crate::notification::{build_notification_headers, parse_error_body};
use crate::{DeliveryPriority, Expiration, Notification, PayloadBuilder, PushType};

/// Loads the shared cross-language fixture.
///
/// In the repository the `spec/` directory exists, so the fixture MUST be present
/// and valid — a missing or corrupt file fails the tests rather than silently
/// skipping. Only when `spec/` is absent (running tests from the published crate,
/// which does not ship the repository's `spec/` directory) do the tests skip.
fn contract() -> Option<Value> {
    if !std::path::Path::new("../spec").exists() {
        return None;
    }
    let data = std::fs::read_to_string("../spec/wire-contract.json")
        .expect("spec/wire-contract.json must exist when spec/ is present");
    Some(serde_json::from_str(&data).expect("spec/wire-contract.json must be valid JSON"))
}

#[test]
fn push_type_values_match_shared_contract() {
    let Some(c) = contract() else { return; };
    let expected: HashSet<String> = c["pushTypeValues"]
        .as_array()
        .unwrap()
        .iter()
        .map(|v| v.as_str().unwrap().to_string())
        .collect();
    let got: HashSet<String> = [
        PushType::Accessory,
        PushType::Alert,
        PushType::Background,
        PushType::Complication,
        PushType::Controls,
        PushType::FileProvider,
        PushType::LiveActivity,
        PushType::Location,
        PushType::Mdm,
        PushType::PushToTalk,
        PushType::Voip,
        PushType::Widgets,
    ]
    .iter()
    .map(|t| t.as_str().to_string())
    .collect();
    assert_eq!(got, expected);
}

#[test]
fn priority_values_match_shared_contract() {
    let Some(c) = contract() else { return; };
    let expected: HashSet<u8> = c["priorityValues"]
        .as_array()
        .unwrap()
        .iter()
        .map(|v| v.as_u64().unwrap() as u8)
        .collect();
    let got: HashSet<u8> = [
        DeliveryPriority::Immediate.value(),
        DeliveryPriority::ConservePower.value(),
        DeliveryPriority::DoNotAwaken.value(),
    ]
    .into_iter()
    .collect();
    assert_eq!(got, expected);
}

#[test]
fn topic_suffix_and_deliver_once_match_shared_contract() {
    let Some(c) = contract() else { return; };
    assert_eq!(LIVE_ACTIVITY_TOPIC_SUFFIX, c["liveActivityTopicSuffix"].as_str().unwrap());
    let n = Notification {
        token: "t".into(),
        topic: "x".into(),
        expiration: Some(Expiration::DeliverOnce),
        ..Default::default()
    };
    let h = build_notification_headers(&n);
    assert_eq!(h["apns-expiration"], c["expirationDeliverOnce"].as_str().unwrap());
}

#[test]
fn payload_facts_match_shared_contract() {
    let Some(c) = contract() else { return; };
    let f = &c["payloadFacts"];
    let aps = |b: PayloadBuilder| b.build_map()["aps"].clone();
    assert_eq!(aps(PayloadBuilder::new().badge(f["badge"].as_i64().unwrap()))["badge"], f["badge"]);
    assert_eq!(aps(PayloadBuilder::new().sound(f["sound"].as_str().unwrap()))["sound"], f["sound"]);
    assert_eq!(aps(PayloadBuilder::new().content_available(true))["content-available"], f["contentAvailable"]);
    assert_eq!(aps(PayloadBuilder::new().mutable_content(true))["mutable-content"], f["mutableContent"]);
    let custom = PayloadBuilder::new()
        .custom_property(f["customKey"].as_str().unwrap(), json!(f["customValue"].as_str().unwrap()))
        .unwrap()
        .build_map();
    assert_eq!(custom[f["customKey"].as_str().unwrap()], f["customValue"]);
}

#[test]
fn error_reason_parsing_matches_shared_contract() {
    let Some(c) = contract() else { return; };
    for e in c["errorResponses"].as_array().unwrap() {
        let reason = e["reason"].as_str().unwrap();
        let body = serde_json::to_vec(&json!({ "reason": reason })).unwrap();
        let (parsed, _) = parse_error_body(&body);
        assert_eq!(parsed.as_deref(), Some(reason));
    }
}

#[test]
fn endpoint_methods_paths_and_routing_headers_match_shared_contract() {
    use crate::channel::app_path;
    use crate::notification::{build_broadcast_headers, build_notification_headers};
    use crate::BroadcastNotification;

    let Some(c) = contract() else { return; };
    let e = &c["endpoints"];
    let bundle = "com.example.app";

    let nh = build_notification_headers(&Notification {
        token: "tok".into(),
        topic: bundle.into(),
        ..Default::default()
    });
    assert_eq!(nh[":method"], e["sendNotification"]["method"].as_str().unwrap());
    assert_eq!(nh[":path"], format!("{}tok", e["sendNotification"]["pathPrefix"].as_str().unwrap()));

    let bh = build_broadcast_headers(&BroadcastNotification {
        bundle_id: bundle.into(),
        channel_id: "chan".into(),
        payload: "{}".into(),
        expiration: None,
        priority: None,
        apns_request_id: None,
    })
    .unwrap();
    let b = &e["broadcast"];
    assert_eq!(bh[":method"], b["method"].as_str().unwrap());
    assert_eq!(bh[":path"], format!("{}{}", b["pathPrefix"].as_str().unwrap(), bundle));
    assert_eq!(bh[b["channelHeader"].as_str().unwrap()], "chan");
    assert_eq!(bh["apns-push-type"], b["pushType"].as_str().unwrap());

    let prefix = e["appPathPrefix"].as_str().unwrap();
    for op in ["createChannel", "readChannel", "deleteChannel", "listChannels"] {
        let resource = e[op]["appResource"].as_str().unwrap();
        assert_eq!(app_path(bundle, resource).unwrap(), format!("{prefix}{bundle}/{resource}"));
    }
}

#[tokio::test]
async fn captured_channel_requests_match_shared_contract() {
    use crate::auth::SigningKey;
    use crate::channel::{ChannelManagementClient, MessageStoragePolicy};
    use crate::client::ClientOptions;
    use crate::mock_server::{MockServer, MockServerOptions, MockVerificationKey};
    use std::sync::{Arc, Mutex};

    let Some(c) = contract() else { return; };
    let e = &c["endpoints"];
    let bundle = "com.example.app";

    let key = SigningKey::load_pkcs8_file("tests/certs/AuthKey_TESTKEY123.p8", "TEAMID1234", "TESTKEY123").unwrap();
    let ca = std::fs::read("tests/certs/ca.pem").unwrap();

    let captured: Arc<Mutex<Vec<(String, String, String)>>> = Arc::new(Mutex::new(Vec::new()));
    let cap = captured.clone();
    let server = MockServer::start(MockServerOptions {
        server_certificate_pem: std::fs::read("tests/certs/server.pem").unwrap(),
        server_private_key_pem: std::fs::read("tests/certs/server.key").unwrap(),
        request_client_certificate: false,
        client_ca_pem: vec![],
        tls_topic: None,
        device_tokens_by_topic: HashMap::new(),
        expiration_timestamps_by_device_token: HashMap::new(),
        verification_keys: vec![MockVerificationKey { key: key.verification_key(), topics: vec![bundle.into()] }],
        broadcast_channels: vec![],
        on_request: Some(Arc::new(move |method, path, headers| {
            cap.lock().unwrap().push((method, path, headers.get("apns-channel-id").cloned().unwrap_or_default()));
        })),
        accept_all: false,
    })
    .await
    .unwrap();

    let addr = server.addr();
    let cm = ChannelManagementClient::new(ClientOptions {
        host: addr.ip().to_string(),
        port: Some(addr.port()),
        signing_key: Some(key),
        trusted_server_certificates: vec![ca],
        close_after_idle: Some(std::time::Duration::ZERO),
        ..Default::default()
    })
    .unwrap();

    let created = cm.create_channel(bundle, MessageStoragePolicy::NoMessageStored, None).await.unwrap();
    cm.read_channel(bundle, &created.channel_id, None).await.unwrap();
    cm.delete_channel(bundle, &created.channel_id, None).await.unwrap();
    cm.list_channels(bundle, None).await.unwrap();
    cm.close().await;
    server.stop();

    let got = captured.lock().unwrap();
    let ops = ["createChannel", "readChannel", "deleteChannel", "listChannels"];
    assert_eq!(got.len(), ops.len());
    for (i, op) in ops.iter().enumerate() {
        let spec = &e[op];
        let (method, path, channel_id) = &got[i];
        assert_eq!(method, spec["method"].as_str().unwrap(), "{op}");
        assert_eq!(
            path,
            &format!("{}{}/{}", e["appPathPrefix"].as_str().unwrap(), bundle, spec["appResource"].as_str().unwrap()),
            "{op}"
        );
        if spec["channelHeader"].as_str().is_some() {
            assert!(!channel_id.is_empty(), "{op} missing channel header");
        }
    }
}

#[test]
fn response_parsing_matches_shared_contract() {
    use crate::notification::{parse_notification_response, RawResponse};
    let Some(c) = contract() else { return; };
    let r = &c["responses"];
    let n = Notification::default();

    let a = &r["accept"];
    let mut headers = HashMap::new();
    headers.insert("apns-id".into(), a["apnsId"].as_str().unwrap().to_string());
    headers.insert("apns-unique-id".into(), a["apnsUniqueId"].as_str().unwrap().to_string());
    let acc = parse_notification_response(&n, &RawResponse {
        status_code: a["status"].as_u64().unwrap() as u16,
        headers,
        body: vec![],
    });
    assert!(acc.accepted);
    assert_eq!(acc.apns_id.as_deref(), a["apnsId"].as_str());
    assert_eq!(acc.apns_unique_id.as_deref(), a["apnsUniqueId"].as_str());

    let u = &r["unregistered"];
    let body = serde_json::to_vec(&json!({ "reason": u["reason"], "timestamp": u["timestampMs"] })).unwrap();
    let unreg = parse_notification_response(&n, &RawResponse {
        status_code: u["status"].as_u64().unwrap() as u16,
        headers: HashMap::new(),
        body,
    });
    assert!(!unreg.accepted);
    assert_eq!(unreg.rejection_reason.as_deref(), u["reason"].as_str());
    assert_eq!(unreg.token_invalidation_timestamp, u["timestampMs"].as_i64());

    let b = &r["badDeviceToken"];
    let body2 = serde_json::to_vec(&json!({ "reason": b["reason"] })).unwrap();
    let bad = parse_notification_response(&n, &RawResponse {
        status_code: b["status"].as_u64().unwrap() as u16,
        headers: HashMap::new(),
        body: body2,
    });
    assert!(!bad.accepted);
    assert_eq!(bad.rejection_reason.as_deref(), b["reason"].as_str());
    assert_eq!(bad.token_invalidation_timestamp, None);
}
