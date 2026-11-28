//! Builders for APNs notification payloads.

use serde_json::{json, Map, Value};

use crate::error::{Error, Result};

/// The importance and delivery timing of a notification.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum InterruptionLevel {
    Passive,
    Active,
    TimeSensitive,
    Critical,
}

impl InterruptionLevel {
    /// The header value.
    pub fn as_str(&self) -> &'static str {
        match self {
            InterruptionLevel::Passive => "passive",
            InterruptionLevel::Active => "active",
            InterruptionLevel::TimeSensitive => "time-sensitive",
            InterruptionLevel::Critical => "critical",
        }
    }
}

/// Whether a payload starts, updates or ends a Live Activity.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum LiveActivityEvent {
    Start,
    Update,
    End,
}

impl LiveActivityEvent {
    /// The header value.
    pub fn as_str(&self) -> &'static str {
        match self {
            LiveActivityEvent::Start => "start",
            LiveActivityEvent::Update => "update",
            LiveActivityEvent::End => "end",
        }
    }
}

/// The system sound filename.
pub const DEFAULT_SOUND_FILENAME: &str = "default";

fn localized_text(key: &str, args: &[String]) -> Value {
    let mut m = Map::new();
    m.insert("loc-key".into(), json!(key));
    if !args.is_empty() {
        m.insert("loc-args".into(), json!(args));
    }
    Value::Object(m)
}

/// Builds the `aps` dictionary and custom top-level properties. Setting an event
/// makes it a Live Activity payload (sound moves into the alert, localized
/// title/body become `{loc-key, loc-args}` objects).
#[derive(Debug, Clone, Default)]
pub struct PayloadBuilder {
    prefer_string_alert: bool,
    alert_body: Option<String>,
    localized_alert_key: Option<String>,
    localized_alert_args: Vec<String>,
    alert_title: Option<String>,
    localized_alert_title_key: Option<String>,
    localized_alert_title_args: Vec<String>,
    alert_subtitle: Option<String>,
    localized_alert_subtitle_key: Option<String>,
    localized_alert_subtitle_args: Vec<String>,
    launch_image: Option<String>,
    show_action_button: bool,
    action_button_label: Option<String>,
    localized_action_button_key: Option<String>,
    badge: Option<i64>,
    category: Option<String>,
    sound: Option<String>,
    critical_sound: Option<(bool, String, f64)>,
    content_available: bool,
    mutable_content: bool,
    thread_id: Option<String>,
    target_content_id: Option<String>,
    summary_arg: Option<String>,
    summary_arg_count: Option<i64>,
    interruption_level: Option<InterruptionLevel>,
    relevance_score: Option<f64>,
    filter_criteria: Option<String>,
    url_args: Option<Vec<String>>,
    attributes_type: Option<String>,
    attributes: Option<Map<String, Value>>,
    content_state: Option<Map<String, Value>>,
    input_push_token: bool,
    input_push_channel: Option<String>,
    event: Option<LiveActivityEvent>,
    timestamp: Option<i64>,
    dismissal_date: Option<i64>,
    stale_date: Option<i64>,
    custom: Map<String, Value>,
}

impl PayloadBuilder {
    /// Returns an empty builder.
    pub fn new() -> PayloadBuilder {
        PayloadBuilder { show_action_button: true, ..Default::default() }
    }

    pub fn prefer_string_alerts(mut self, v: bool) -> Self { self.prefer_string_alert = v; self }
    pub fn alert_body(mut self, v: impl Into<String>) -> Self { self.alert_body = Some(v.into()); self }
    pub fn alert_title(mut self, v: impl Into<String>) -> Self { self.alert_title = Some(v.into()); self }
    pub fn alert_subtitle(mut self, v: impl Into<String>) -> Self { self.alert_subtitle = Some(v.into()); self }
    pub fn localized_alert_message(mut self, key: impl Into<String>, args: Vec<String>) -> Self {
        self.localized_alert_key = Some(key.into()); self.localized_alert_args = args; self
    }
    pub fn localized_alert_title(mut self, key: impl Into<String>, args: Vec<String>) -> Self {
        self.localized_alert_title_key = Some(key.into()); self.localized_alert_title_args = args; self
    }
    pub fn localized_alert_subtitle(mut self, key: impl Into<String>, args: Vec<String>) -> Self {
        self.localized_alert_subtitle_key = Some(key.into()); self.localized_alert_subtitle_args = args; self
    }
    pub fn launch_image(mut self, v: impl Into<String>) -> Self { self.launch_image = Some(v.into()); self }
    pub fn show_action_button(mut self, v: bool) -> Self { self.show_action_button = v; self }
    pub fn action_button_label(mut self, v: impl Into<String>) -> Self { self.action_button_label = Some(v.into()); self }
    pub fn localized_action_button_key(mut self, v: impl Into<String>) -> Self { self.localized_action_button_key = Some(v.into()); self }
    pub fn badge(mut self, v: i64) -> Self { self.badge = Some(v); self }
    pub fn category(mut self, v: impl Into<String>) -> Self { self.category = Some(v.into()); self }
    pub fn sound(mut self, v: impl Into<String>) -> Self { self.sound = Some(v.into()); self.critical_sound = None; self }

    /// Sets a critical-alert sound at a volume in [0, 1].
    pub fn critical_alert_sound(mut self, name: impl Into<String>, critical: bool, volume: f64) -> Result<Self> {
        if !(0.0..=1.0).contains(&volume) {
            return Err(Error::InvalidArgument("critical alert volume must be between 0 and 1".into()));
        }
        self.sound = None;
        self.critical_sound = Some((critical, name.into(), volume));
        Ok(self)
    }

    pub fn content_available(mut self, v: bool) -> Self { self.content_available = v; self }
    pub fn mutable_content(mut self, v: bool) -> Self { self.mutable_content = v; self }
    pub fn thread_id(mut self, v: impl Into<String>) -> Self { self.thread_id = Some(v.into()); self }
    pub fn target_content_id(mut self, v: impl Into<String>) -> Self { self.target_content_id = Some(v.into()); self }
    pub fn summary_arg(mut self, v: impl Into<String>) -> Self { self.summary_arg = Some(v.into()); self }
    pub fn summary_arg_count(mut self, v: i64) -> Self { self.summary_arg_count = Some(v); self }
    pub fn interruption_level(mut self, v: InterruptionLevel) -> Self { self.interruption_level = Some(v); self }

    /// Sets the notification-summary ranking score.
    pub fn relevance_score(mut self, v: f64) -> Result<Self> {
        if v.is_nan() {
            return Err(Error::InvalidArgument("relevance score must be a number".into()));
        }
        self.relevance_score = Some(v);
        Ok(self)
    }

    /// Sets the `filter-criteria` key (Focus filtering).
    pub fn filter_criteria(mut self, v: impl Into<String>) -> Self { self.filter_criteria = Some(v.into()); self }
    pub fn url_args(mut self, v: Vec<String>) -> Self { self.url_args = Some(v); self }
    pub fn attributes_type(mut self, v: impl Into<String>) -> Self { self.attributes_type = Some(v.into()); self }
    pub fn attributes(mut self, v: Map<String, Value>) -> Self { self.attributes = Some(v); self }
    pub fn content_state(mut self, v: Map<String, Value>) -> Self { self.content_state = Some(v); self }
    pub fn input_push_token(mut self, v: bool) -> Self { self.input_push_token = v; self }
    pub fn input_push_channel(mut self, v: impl Into<String>) -> Self { self.input_push_channel = Some(v.into()); self }
    pub fn event(mut self, v: LiveActivityEvent) -> Self { self.event = Some(v); self }
    pub fn timestamp(mut self, v: i64) -> Self { self.timestamp = Some(v); self }
    pub fn dismissal_date(mut self, v: i64) -> Self { self.dismissal_date = Some(v); self }
    pub fn stale_date(mut self, v: i64) -> Self { self.stale_date = Some(v); self }

    /// Adds a top-level property outside `aps`. The key `aps` is reserved.
    pub fn custom_property(mut self, key: impl Into<String>, value: Value) -> Result<Self> {
        let key = key.into();
        if key == "aps" {
            return Err(Error::InvalidArgument("custom property key must not be aps".into()));
        }
        self.custom.insert(key, value);
        Ok(self)
    }

    /// Builds the payload as a JSON map.
    pub fn build_map(&self) -> Map<String, Value> {
        let is_la = self.event.is_some();
        let mut aps = Map::new();

        if let Some(b) = self.badge { aps.insert("badge".into(), json!(b)); }
        if let Some(s) = &self.sound {
            if !is_la { aps.insert("sound".into(), json!(s)); }
        } else if let Some((critical, name, volume)) = &self.critical_sound {
            aps.insert("sound".into(), json!({"critical": if *critical {1} else {0}, "name": name, "volume": volume}));
        }
        if let Some(c) = &self.category { aps.insert("category".into(), json!(c)); }
        if self.content_available { aps.insert("content-available".into(), json!(1)); }
        if self.mutable_content { aps.insert("mutable-content".into(), json!(1)); }
        if let Some(t) = &self.thread_id { aps.insert("thread-id".into(), json!(t)); }
        if let Some(t) = &self.target_content_id { aps.insert("target-content-id".into(), json!(t)); }
        if let Some(u) = &self.url_args { aps.insert("url-args".into(), json!(u)); }
        if let Some(l) = &self.interruption_level { aps.insert("interruption-level".into(), json!(l.as_str())); }
        if let Some(r) = self.relevance_score { aps.insert("relevance-score".into(), json!(r)); }
        if let Some(f) = &self.filter_criteria { aps.insert("filter-criteria".into(), json!(f)); }
        if let Some(t) = self.timestamp { aps.insert("timestamp".into(), json!(t)); }
        if let Some(e) = &self.event { aps.insert("event".into(), json!(e.as_str())); }
        if let Some(a) = &self.attributes_type { aps.insert("attributes-type".into(), json!(a)); }
        if let Some(a) = &self.attributes { aps.insert("attributes".into(), Value::Object(a.clone())); }
        if let Some(c) = &self.content_state { aps.insert("content-state".into(), Value::Object(c.clone())); }
        if self.input_push_token { aps.insert("input-push-token".into(), json!(1)); }
        if let Some(c) = &self.input_push_channel { aps.insert("input-push-channel".into(), json!(c)); }
        if let Some(d) = self.dismissal_date { aps.insert("dismissal-date".into(), json!(d)); }
        if let Some(s) = self.stale_date { aps.insert("stale-date".into(), json!(s)); }

        let mut alert = Map::new();
        if let Some(b) = &self.alert_body { alert.insert("body".into(), json!(b)); }
        if let Some(t) = &self.alert_title { alert.insert("title".into(), json!(t)); }
        if let Some(s) = &self.alert_subtitle { alert.insert("subtitle".into(), json!(s)); }
        if let Some(s) = &self.summary_arg { alert.insert("summary-arg".into(), json!(s)); }
        if let Some(c) = self.summary_arg_count { alert.insert("summary-arg-count".into(), json!(c)); }
        if self.show_action_button {
            if let Some(k) = &self.localized_action_button_key { alert.insert("action-loc-key".into(), json!(k)); }
            if let Some(a) = &self.action_button_label { alert.insert("action".into(), json!(a)); }
        } else {
            alert.insert("action-loc-key".into(), Value::Null);
        }

        if is_la {
            if let Some(k) = &self.localized_alert_title_key {
                alert.insert("title".into(), localized_text(k, &self.localized_alert_title_args));
            }
            if let Some(k) = &self.localized_alert_key {
                alert.insert("body".into(), localized_text(k, &self.localized_alert_args));
            }
        } else {
            if let Some(k) = &self.localized_alert_key {
                alert.insert("loc-key".into(), json!(k));
                if !self.localized_alert_args.is_empty() {
                    alert.insert("loc-args".into(), json!(self.localized_alert_args));
                }
            }
            if let Some(k) = &self.localized_alert_title_key {
                alert.insert("title-loc-key".into(), json!(k));
                if !self.localized_alert_title_args.is_empty() {
                    alert.insert("title-loc-args".into(), json!(self.localized_alert_title_args));
                }
            }
        }
        if let Some(k) = &self.localized_alert_subtitle_key {
            alert.insert("subtitle-loc-key".into(), json!(k));
            if !self.localized_alert_subtitle_args.is_empty() {
                alert.insert("subtitle-loc-args".into(), json!(self.localized_alert_subtitle_args));
            }
        }
        if let Some(l) = &self.launch_image { alert.insert("launch-image".into(), json!(l)); }
        if let Some(s) = &self.sound {
            if is_la { alert.insert("sound".into(), json!(s)); }
        }

        if alert.len() == 1 && alert.contains_key("body") && self.prefer_string_alert {
            aps.insert("alert".into(), alert.get("body").unwrap().clone());
        } else if !alert.is_empty() {
            aps.insert("alert".into(), Value::Object(alert));
        }

        let mut payload = Map::new();
        payload.insert("aps".into(), Value::Object(aps));
        for (k, v) in &self.custom {
            payload.insert(k.clone(), v.clone());
        }
        payload
    }

    /// Builds the payload as a JSON string.
    pub fn build(&self) -> String {
        Value::Object(self.build_map()).to_string()
    }
}

/// Builds an MDM payload with the given push magic value.
pub fn mdm_payload(push_magic: &str) -> String {
    json!({"mdm": push_magic}).to_string()
}
