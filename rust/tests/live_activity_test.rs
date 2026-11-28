use apns_kit::{AlertText, DeliveryPriority, LiveActivityEvent, LiveActivityNotification, LiveActivityPayloadBuilder};
use serde_json::{json, Value};
use std::time::{Duration, UNIX_EPOCH};

fn aps(payload: &str) -> Value {
    let v: Value = serde_json::from_str(payload).unwrap();
    v["aps"].clone()
}

fn start_builder() -> LiveActivityPayloadBuilder {
    LiveActivityPayloadBuilder::new()
        .event(LiveActivityEvent::Start)
        .attributes_type("MatchAttributes")
        .attributes(json!({"homeTeam": "Home"}).as_object().unwrap().clone())
        .content_state(json!({"homeScore": 0}).as_object().unwrap().clone())
        .alert_title(AlertText::Literal("Kick-off".into()))
}

#[test]
fn requires_event() {
    assert!(LiveActivityPayloadBuilder::new().build().is_err());
}

#[test]
fn start_requirements() {
    assert!(LiveActivityPayloadBuilder::new().event(LiveActivityEvent::Start).build().is_err());
    let payload = start_builder().build().unwrap();
    let a = aps(&payload);
    assert_eq!(a["event"], "start");
    assert_eq!(a["attributes-type"], "MatchAttributes");
}

#[test]
fn update_requires_content_state() {
    assert!(LiveActivityPayloadBuilder::new().event(LiveActivityEvent::Update).build().is_err());
    assert!(LiveActivityPayloadBuilder::new()
        .event(LiveActivityEvent::Update)
        .content_state(json!({}).as_object().unwrap().clone())
        .attributes_type("X")
        .build().is_err());
    assert!(LiveActivityPayloadBuilder::new()
        .event(LiveActivityEvent::Update)
        .content_state(json!({}).as_object().unwrap().clone())
        .input_push_token(true)
        .build().is_err());
}

#[test]
fn dismissal_date_only_on_end() {
    assert!(LiveActivityPayloadBuilder::new()
        .event(LiveActivityEvent::Update)
        .content_state(json!({}).as_object().unwrap().clone())
        .dismissal_date(UNIX_EPOCH + Duration::from_secs(1700000000))
        .build().is_err());
    let payload = LiveActivityPayloadBuilder::new()
        .event(LiveActivityEvent::End)
        .content_state(json!({"homeScore": 3}).as_object().unwrap().clone())
        .dismissal_date(UNIX_EPOCH + Duration::from_secs(1700003600))
        .build().unwrap();
    let a = aps(&payload);
    assert_eq!(a["event"], "end");
    assert_eq!(a["dismissal-date"], 1700003600);
}

#[test]
fn input_mutually_exclusive() {
    assert!(start_builder().input_push_token(true).input_push_channel("abc").build().is_err());
    let p1 = start_builder().input_push_token(true).build().unwrap();
    assert_eq!(aps(&p1)["input-push-token"], 1);
    let p2 = start_builder().input_push_channel("abc").build().unwrap();
    assert_eq!(aps(&p2)["input-push-channel"], "abc");
}

#[test]
fn localized_alert() {
    let payload = LiveActivityPayloadBuilder::new()
        .event(LiveActivityEvent::Update)
        .content_state(json!({"homeScore": 2}).as_object().unwrap().clone())
        .alert_title(AlertText::Localized("GOAL_%@".into(), vec!["Home".into()]))
        .alert_body(AlertText::Literal("2 – 1".into()))
        .alert_sound("goal.caf")
        .build().unwrap();
    let a = aps(&payload);
    assert_eq!(a["alert"]["title"]["loc-key"], "GOAL_%@");
    assert_eq!(a["alert"]["body"], "2 – 1");
    assert_eq!(a["alert"]["sound"], "goal.caf");
}

#[test]
fn notification_topic_and_priority() {
    let n = LiveActivityNotification::new("a".repeat(64), "com.example.app", "{}", DeliveryPriority::ConservePower).unwrap();
    assert_eq!(n.topic, "com.example.app.push-type.liveactivity");
    assert!(LiveActivityNotification::new("t", "com.example.app", "{}", DeliveryPriority::DoNotAwaken).is_err());
}

#[test]
fn topic_no_double_suffix() {
    assert_eq!(
        apns_kit::live_activity_topic("com.example.app.push-type.liveactivity"),
        "com.example.app.push-type.liveactivity"
    );
}
