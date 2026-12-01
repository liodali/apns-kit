//! Cross-language wire contract test (endpoint review recommendation 4).
//!
//! Asserts Rust's wire output against the shared `spec/wire-contract.json`, so
//! divergence from the other ports is caught even when Rust's own mock agrees
//! with Rust. Lives in-crate because it exercises `pub(crate)` helpers.

use std::collections::HashSet;

use serde_json::{json, Value};

use crate::live_activity::LIVE_ACTIVITY_TOPIC_SUFFIX;
use crate::notification::{build_notification_headers, parse_error_body};
use crate::{DeliveryPriority, Expiration, Notification, PayloadBuilder, PushType};

fn contract() -> Value {
    let data = std::fs::read_to_string("../spec/wire-contract.json").unwrap();
    serde_json::from_str(&data).unwrap()
}

#[test]
fn push_type_values_match_shared_contract() {
    let c = contract();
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
    let c = contract();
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
    let c = contract();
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
    let c = contract();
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
    let c = contract();
    for e in c["errorResponses"].as_array().unwrap() {
        let reason = e["reason"].as_str().unwrap();
        let body = serde_json::to_vec(&json!({ "reason": reason })).unwrap();
        let (parsed, _) = parse_error_body(&body);
        assert_eq!(parsed.as_deref(), Some(reason));
    }
}
