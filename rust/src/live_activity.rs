//! Live Activity notifications: push-to-start, updates, endings and broadcasts.

use std::time::{SystemTime, UNIX_EPOCH};

use serde_json::{json, Map, Value};

use crate::error::{Error, Result};
use crate::notification::{DeliveryPriority, Notification, PushType};
use crate::payload::LiveActivityEvent;

/// The `apns-topic` suffix for Live Activity notifications.
pub const LIVE_ACTIVITY_TOPIC_SUFFIX: &str = ".push-type.liveactivity";

/// Returns `<bundle_id>.push-type.liveactivity`.
pub fn live_activity_topic(bundle_id: &str) -> String {
    if bundle_id.ends_with(LIVE_ACTIVITY_TOPIC_SUFFIX) {
        bundle_id.to_string()
    } else {
        format!("{bundle_id}{LIVE_ACTIVITY_TOPIC_SUFFIX}")
    }
}

/// Live Activity alert text: a literal string or a localized key with arguments.
#[derive(Debug, Clone)]
pub enum AlertText {
    Literal(String),
    Localized(String, Vec<String>),
}

impl AlertText {
    fn to_json(&self) -> Value {
        match self {
            AlertText::Literal(s) => json!(s),
            AlertText::Localized(key, args) => {
                let mut m = Map::new();
                m.insert("loc-key".into(), json!(key));
                if !args.is_empty() {
                    m.insert("loc-args".into(), json!(args));
                }
                Value::Object(m)
            }
        }
    }
}

/// A Live Activity notification sent to a push token (or push-to-start token).
/// Sets `apns-push-type: liveactivity` and the topic suffix; only priority 5/10.
#[derive(Debug, Clone)]
pub struct LiveActivityNotification {
    pub token: String,
    pub topic: String,
    pub payload: String,
    pub priority: DeliveryPriority,
    pub expiration: Option<crate::notification::Expiration>,
    pub collapse_id: Option<String>,
    pub apns_id: Option<String>,
}

impl LiveActivityNotification {
    /// Builds a Live Activity notification; the topic suffix is added automatically.
    pub fn new(
        token: impl Into<String>,
        bundle_id: &str,
        payload: impl Into<String>,
        priority: DeliveryPriority,
    ) -> Result<LiveActivityNotification> {
        if priority != DeliveryPriority::Immediate && priority != DeliveryPriority::ConservePower {
            return Err(Error::InvalidArgument("Live Activity notifications must use priority 5 or 10".into()));
        }
        Ok(LiveActivityNotification {
            token: token.into(),
            topic: live_activity_topic(bundle_id),
            payload: payload.into(),
            priority,
            expiration: None,
            collapse_id: None,
            apns_id: None,
        })
    }

    /// Converts to a generic Notification for sending. This is a low-level
    /// escape hatch: it does NOT re-validate the Live Activity invariants, so
    /// mutated fields can produce an invalid notification. The send path enforces
    /// priority and topic regardless; use [`Self::to_notification_checked`] to
    /// validate at conversion time (B5).
    pub fn to_notification(&self) -> Notification {
        Notification {
            token: self.token.clone(),
            topic: self.topic.clone(),
            payload: self.payload.clone(),
            push_type: Some(PushType::LiveActivity),
            priority: Some(self.priority),
            expiration: self.expiration,
            collapse_id: self.collapse_id.clone(),
            apns_id: self.apns_id.clone(),
        }
    }

    /// Validates the Live Activity invariants (priority and topic suffix) before
    /// converting (B5). Use it when fields may have been mutated after
    /// construction.
    pub fn to_notification_checked(&self) -> Result<Notification> {
        self.validate()?;
        Ok(self.to_notification())
    }

    /// Checks the invariants public fields could break after construction (M4):
    /// priority 5 or 10 and the Live Activity topic suffix. The send path also
    /// enforces priority.
    pub fn validate(&self) -> Result<()> {
        if self.priority != DeliveryPriority::Immediate && self.priority != DeliveryPriority::ConservePower {
            return Err(Error::InvalidArgument("Live Activity notifications must use priority 5 or 10".into()));
        }
        if !self.topic.ends_with(LIVE_ACTIVITY_TOPIC_SUFFIX) {
            return Err(Error::InvalidArgument("Live Activity topic must carry the liveactivity suffix".into()));
        }
        Ok(())
    }
}

/// Builds ActivityKit payloads that start, update or end Live Activities,
/// enforcing Apple's rules. `build` returns an error if a rule is broken.
#[derive(Debug, Clone, Default)]
pub struct LiveActivityPayloadBuilder {
    event: Option<LiveActivityEvent>,
    timestamp: Option<i64>,
    content_state: Option<Map<String, Value>>,
    stale_date: Option<i64>,
    dismissal_date: Option<i64>,
    relevance_score: Option<f64>,
    alert_title: Option<AlertText>,
    alert_body: Option<AlertText>,
    alert_sound: Option<String>,
    attributes_type: Option<String>,
    attributes: Option<Map<String, Value>>,
    input_push_token: bool,
    input_push_channel: Option<String>,
    custom: Map<String, Value>,
}

impl LiveActivityPayloadBuilder {
    pub fn new() -> Self { Self::default() }

    pub fn event(mut self, e: LiveActivityEvent) -> Self { self.event = Some(e); self }
    pub fn timestamp(mut self, t: SystemTime) -> Self {
        self.timestamp = Some(t.duration_since(UNIX_EPOCH).map(|d| d.as_secs() as i64).unwrap_or(0)); self
    }
    pub fn content_state(mut self, v: Map<String, Value>) -> Self { self.content_state = Some(v); self }
    pub fn stale_date(mut self, t: SystemTime) -> Self {
        self.stale_date = Some(t.duration_since(UNIX_EPOCH).map(|d| d.as_secs() as i64).unwrap_or(0)); self
    }
    pub fn dismissal_date(mut self, t: SystemTime) -> Self {
        self.dismissal_date = Some(t.duration_since(UNIX_EPOCH).map(|d| d.as_secs() as i64).unwrap_or(0)); self
    }
    pub fn relevance_score(mut self, v: f64) -> Result<Self> {
        if !v.is_finite() {
            return Err(Error::InvalidArgument("relevance score must be finite".into()));
        }
        self.relevance_score = Some(v); Ok(self)
    }
    pub fn alert(mut self, title: Option<AlertText>, body: Option<AlertText>, sound: Option<String>) -> Self {
        self.alert_title = title; self.alert_body = body; self.alert_sound = sound; self
    }
    pub fn alert_title(mut self, t: AlertText) -> Self { self.alert_title = Some(t); self }
    pub fn alert_body(mut self, t: AlertText) -> Self { self.alert_body = Some(t); self }
    pub fn alert_sound(mut self, s: impl Into<String>) -> Self { self.alert_sound = Some(s.into()); self }
    pub fn attributes_type(mut self, v: impl Into<String>) -> Self { self.attributes_type = Some(v.into()); self }
    pub fn attributes(mut self, v: Map<String, Value>) -> Self { self.attributes = Some(v); self }
    pub fn input_push_token(mut self, v: bool) -> Self { self.input_push_token = v; self }
    pub fn input_push_channel(mut self, v: impl Into<String>) -> Self { self.input_push_channel = Some(v.into()); self }
    pub fn custom_property(mut self, key: impl Into<String>, value: Value) -> Result<Self> {
        let key = key.into();
        if key == "aps" { return Err(Error::InvalidArgument("custom property key must not be aps".into())); }
        self.custom.insert(key, value); Ok(self)
    }

    /// Builds the payload map, enforcing Apple's rules.
    pub fn build_map(&self) -> Result<Map<String, Value>> {
        let event = self.event.ok_or_else(|| Error::InvalidArgument("Live Activity payloads require an event".into()))?;
        let has_alert = self.alert_title.is_some() || self.alert_body.is_some();

        if event == LiveActivityEvent::Start {
            if self.attributes_type.is_none() || self.attributes.is_none() {
                return Err(Error::InvalidArgument("starting requires attributes-type and attributes".into()));
            }
            if self.content_state.is_none() {
                return Err(Error::InvalidArgument("starting requires a content-state".into()));
            }
            if !has_alert {
                return Err(Error::InvalidArgument("starting requires an alert".into()));
            }
            if self.input_push_token && self.input_push_channel.is_some() {
                return Err(Error::InvalidArgument("use either input-push-token or input-push-channel, not both".into()));
            }
        } else {
            if self.attributes_type.is_some() || self.attributes.is_some() {
                return Err(Error::InvalidArgument("attributes are only allowed when starting".into()));
            }
            if self.input_push_token || self.input_push_channel.is_some() {
                return Err(Error::InvalidArgument("input-push-token/channel are only allowed when starting".into()));
            }
            if event == LiveActivityEvent::Update && self.content_state.is_none() {
                return Err(Error::InvalidArgument("updating requires a content-state".into()));
            }
        }
        if self.dismissal_date.is_some() && event != LiveActivityEvent::End {
            return Err(Error::InvalidArgument("dismissal-date is only allowed when ending".into()));
        }

        let ts = self.timestamp.unwrap_or_else(|| {
            SystemTime::now().duration_since(UNIX_EPOCH).map(|d| d.as_secs() as i64).unwrap_or(0)
        });
        let mut aps = Map::new();
        aps.insert("timestamp".into(), json!(ts));
        aps.insert("event".into(), json!(event.as_str()));
        if let Some(c) = &self.content_state { aps.insert("content-state".into(), Value::Object(c.clone())); }
        if let Some(s) = self.stale_date { aps.insert("stale-date".into(), json!(s)); }
        if let Some(d) = self.dismissal_date { aps.insert("dismissal-date".into(), json!(d)); }
        if let Some(r) = self.relevance_score { aps.insert("relevance-score".into(), json!(r)); }
        if self.input_push_token { aps.insert("input-push-token".into(), json!(1)); }
        if let Some(c) = &self.input_push_channel { aps.insert("input-push-channel".into(), json!(c)); }
        if let Some(a) = &self.attributes_type { aps.insert("attributes-type".into(), json!(a)); }
        if let Some(a) = &self.attributes { aps.insert("attributes".into(), Value::Object(a.clone())); }
        if has_alert || self.alert_sound.is_some() {
            let mut alert = Map::new();
            if let Some(t) = &self.alert_title { alert.insert("title".into(), t.to_json()); }
            if let Some(b) = &self.alert_body { alert.insert("body".into(), b.to_json()); }
            if let Some(s) = &self.alert_sound { alert.insert("sound".into(), json!(s)); }
            aps.insert("alert".into(), Value::Object(alert));
        }

        let mut payload = Map::new();
        payload.insert("aps".into(), Value::Object(aps));
        for (k, v) in &self.custom { payload.insert(k.clone(), v.clone()); }
        Ok(payload)
    }

    /// Builds the payload as a JSON string, enforcing Apple's rules.
    pub fn build(&self) -> Result<String> {
        Ok(Value::Object(self.build_map()?).to_string())
    }
}
