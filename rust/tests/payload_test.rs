use apns_kit::{InterruptionLevel, LiveActivityEvent, PayloadBuilder};
use serde_json::Value;

fn aps(payload: &str) -> Value {
    let v: Value = serde_json::from_str(payload).unwrap();
    v["aps"].clone()
}

#[test]
fn empty_by_default() {
    assert_eq!(aps(&PayloadBuilder::new().build()), serde_json::json!({}));
}

#[test]
fn alert_badge_sound() {
    let payload = PayloadBuilder::new()
        .alert_title("Order shipped")
        .alert_body("On its way")
        .badge(3)
        .sound("default")
        .thread_id("orders")
        .build();
    let a = aps(&payload);
    assert_eq!(a["alert"]["title"], "Order shipped");
    assert_eq!(a["alert"]["body"], "On its way");
    assert_eq!(a["badge"], 3);
    assert_eq!(a["sound"], "default");
    assert_eq!(a["thread-id"], "orders");
}

#[test]
fn string_alert() {
    let payload = PayloadBuilder::new().prefer_string_alerts(true).alert_body("Hello").build();
    assert_eq!(aps(&payload)["alert"], "Hello");
}

#[test]
fn localized_alert() {
    let payload = PayloadBuilder::new()
        .localized_alert_message("GAME_INVITE", vec!["Alice".into()])
        .localized_alert_title("INVITE_TITLE", vec!["Bob".into()])
        .build();
    let a = aps(&payload);
    assert_eq!(a["alert"]["loc-key"], "GAME_INVITE");
    assert_eq!(a["alert"]["title-loc-key"], "INVITE_TITLE");
}

#[test]
fn critical_sound() {
    let payload = PayloadBuilder::new().critical_alert_sound("alarm.caf", true, 0.8).unwrap().build();
    let sound = &aps(&payload)["sound"];
    assert_eq!(sound["critical"], 1);
    assert_eq!(sound["name"], "alarm.caf");
    assert_eq!(sound["volume"], 0.8);
    assert!(PayloadBuilder::new().critical_alert_sound("a.caf", true, 1.5).is_err());
}

#[test]
fn filter_criteria() {
    let payload = PayloadBuilder::new().filter_criteria("work-related").build();
    assert_eq!(aps(&payload)["filter-criteria"], "work-related");
}

#[test]
fn flags_and_interruption() {
    let payload = PayloadBuilder::new()
        .content_available(true)
        .mutable_content(true)
        .interruption_level(InterruptionLevel::TimeSensitive)
        .relevance_score(0.9).unwrap()
        .url_args(vec!["a".into(), "b".into()])
        .build();
    let a = aps(&payload);
    assert_eq!(a["content-available"], 1);
    assert_eq!(a["mutable-content"], 1);
    assert_eq!(a["interruption-level"], "time-sensitive");
    assert_eq!(a["relevance-score"], 0.9);
    assert_eq!(a["url-args"][0], "a");
}

#[test]
fn live_activity_payload() {
    let payload = PayloadBuilder::new()
        .event(LiveActivityEvent::Update)
        .content_state(serde_json::json!({"homeScore": 2}).as_object().unwrap().clone())
        .sound("goal.caf")
        .localized_alert_title("GOAL_TITLE", vec!["Home".into()])
        .timestamp(1700000000)
        .build();
    let a = aps(&payload);
    assert!(a.get("sound").is_none());
    assert_eq!(a["event"], "update");
    assert_eq!(a["timestamp"], 1700000000);
    assert_eq!(a["alert"]["sound"], "goal.caf");
    assert_eq!(a["alert"]["title"]["loc-key"], "GOAL_TITLE");
}

#[test]
fn custom_property() {
    let payload = PayloadBuilder::new().custom_property("orderId", serde_json::json!(1234)).unwrap().build();
    let v: Value = serde_json::from_str(&payload).unwrap();
    assert_eq!(v["orderId"], 1234);
    assert!(PayloadBuilder::new().custom_property("aps", serde_json::json!(1)).is_err());
}

#[test]
fn mdm_payload() {
    let v: Value = serde_json::from_str(&apns_kit::mdm_payload("magic")).unwrap();
    assert_eq!(v["mdm"], "magic");
}
