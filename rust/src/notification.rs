//! Push notifications and the APNs gateway's responses.

use std::collections::HashMap;
use std::time::{SystemTime, UNIX_EPOCH};

use serde_json::Value;

use crate::constants::DEFAULT_EXPIRATION_PERIOD;

/// The `apns-push-type` header value.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PushType {
    Accessory,
    Alert,
    Background,
    Complication,
    Controls,
    FileProvider,
    LiveActivity,
    Location,
    Mdm,
    PushToTalk,
    Voip,
    Widgets,
}

impl PushType {
    /// The header value.
    pub fn as_str(&self) -> &'static str {
        match self {
            PushType::Accessory => "accessory",
            PushType::Alert => "alert",
            PushType::Background => "background",
            PushType::Complication => "complication",
            PushType::Controls => "controls",
            PushType::FileProvider => "fileprovider",
            PushType::LiveActivity => "liveactivity",
            PushType::Location => "location",
            PushType::Mdm => "mdm",
            PushType::PushToTalk => "pushtotalk",
            PushType::Voip => "voip",
            PushType::Widgets => "widgets",
        }
    }

    /// Parses a header value.
    pub fn from_header_value(s: &str) -> Option<PushType> {
        Some(match s {
            "accessory" => PushType::Accessory,
            "alert" => PushType::Alert,
            "background" => PushType::Background,
            "complication" => PushType::Complication,
            "controls" => PushType::Controls,
            "fileprovider" => PushType::FileProvider,
            "liveactivity" => PushType::LiveActivity,
            "location" => PushType::Location,
            "mdm" => PushType::Mdm,
            "pushtotalk" => PushType::PushToTalk,
            "voip" => PushType::Voip,
            "widgets" => PushType::Widgets,
            _ => return None,
        })
    }
}

/// The `apns-priority` header value.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum DeliveryPriority {
    Immediate,
    ConservePower,
    DoNotAwaken,
}

impl DeliveryPriority {
    /// The numeric header value.
    pub fn value(&self) -> u8 {
        match self {
            DeliveryPriority::Immediate => 10,
            DeliveryPriority::ConservePower => 5,
            DeliveryPriority::DoNotAwaken => 1,
        }
    }

    /// Parses a numeric header value.
    pub fn from_value(v: u8) -> Option<DeliveryPriority> {
        match v {
            10 => Some(DeliveryPriority::Immediate),
            5 => Some(DeliveryPriority::ConservePower),
            1 => Some(DeliveryPriority::DoNotAwaken),
            _ => None,
        }
    }
}

/// Controls the `apns-expiration` header. `None` on a notification omits the
/// header (APNs applies its own storage policy).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Expiration {
    /// Store until the given UNIX timestamp (seconds).
    At(i64),
    /// Deliver once, never store.
    DeliverOnce,
}

impl Expiration {
    /// An expiration at the given time.
    pub fn at_time(t: SystemTime) -> Expiration {
        let secs = t.duration_since(UNIX_EPOCH).map(|d| d.as_secs() as i64).unwrap_or(0);
        Expiration::At(secs.max(0))
    }

    fn header_value(&self) -> String {
        match self {
            Expiration::At(s) => s.to_string(),
            Expiration::DeliverOnce => "0".to_string(),
        }
    }
}

/// A push notification to send to the APNs gateway.
#[derive(Debug, Clone, Default)]
pub struct Notification {
    /// Hex-encoded destination device token.
    pub token: String,
    /// The topic (usually the bundle ID, plus a suffix for some push types).
    pub topic: String,
    /// The JSON payload.
    pub payload: String,
    /// Expiration; `None` omits the header.
    pub expiration: Option<Expiration>,
    /// Delivery priority; `None` omits the header.
    pub priority: Option<DeliveryPriority>,
    /// Push type; `None` omits the header.
    pub push_type: Option<PushType>,
    /// Collapse ID (≤ 64 bytes).
    pub collapse_id: Option<String>,
    /// Canonical UUID; APNs generates one when omitted.
    pub apns_id: Option<String>,
}

impl Notification {
    /// A notification with Pushy's defaults: expires one day from now, immediate priority.
    pub fn simple(token: impl Into<String>, topic: impl Into<String>, payload: impl Into<String>) -> Notification {
        Notification {
            token: token.into(),
            topic: topic.into(),
            payload: payload.into(),
            expiration: Some(Expiration::at_time(SystemTime::now() + DEFAULT_EXPIRATION_PERIOD)),
            priority: Some(DeliveryPriority::Immediate),
            ..Default::default()
        }
    }
}

/// The APNs gateway's answer to a notification.
#[derive(Debug, Clone)]
pub struct Response {
    /// Whether the gateway accepted the notification.
    pub accepted: bool,
    /// The HTTP status code.
    pub status_code: u16,
    /// The `apns-id`.
    pub apns_id: Option<String>,
    /// The `apns-unique-id` (dev console lookup).
    pub apns_unique_id: Option<String>,
    /// The rejection reason, if rejected.
    pub rejection_reason: Option<String>,
    /// When APNs confirmed the token stopped being valid (for `Unregistered`).
    pub token_invalidation_timestamp: Option<i64>,
}

/// A Live Activity update broadcast on a channel (iOS 18+).
#[derive(Debug, Clone)]
pub struct BroadcastNotification {
    /// The bundle ID (no push-type suffix).
    pub bundle_id: String,
    /// The base64 channel ID.
    pub channel_id: String,
    /// The payload (≤ 5 KB).
    pub payload: String,
    /// Expiration; `None` defaults to deliver-once.
    pub expiration: Option<Expiration>,
    /// Priority; `None` defaults to immediate.
    pub priority: Option<DeliveryPriority>,
    /// Canonical request UUID.
    pub apns_request_id: Option<String>,
}

/// The gateway's answer to a broadcast notification.
#[derive(Debug, Clone)]
pub struct BroadcastResponse {
    /// Whether the gateway accepted the broadcast.
    pub accepted: bool,
    /// The HTTP status code.
    pub status_code: u16,
    /// The request ID.
    pub apns_request_id: Option<String>,
    /// The unique ID APNs assigns to accepted broadcasts.
    pub apns_unique_id: Option<String>,
    /// The rejection reason, if rejected.
    pub rejection_reason: Option<String>,
}

/// A raw HTTP/2 response.
pub(crate) struct RawResponse {
    pub status_code: u16,
    pub headers: HashMap<String, String>,
    pub body: Vec<u8>,
}

impl RawResponse {
    pub fn header(&self, name: &str) -> Option<String> {
        self.headers.get(name).cloned()
    }
}

pub(crate) fn parse_error_body(body: &[u8]) -> (Option<String>, Option<i64>) {
    if body.is_empty() {
        return (None, None);
    }
    let Ok(value) = serde_json::from_slice::<Value>(body) else {
        return (None, None);
    };
    let reason = value.get("reason").and_then(|v| v.as_str()).map(String::from);
    let timestamp = value.get("timestamp").and_then(|v| v.as_i64());
    (reason, timestamp)
}

pub(crate) const APNS_PATH_PREFIX: &str = "/3/device/";
pub(crate) const BROADCAST_PATH_PREFIX: &str = "/4/broadcasts/apps/";

pub(crate) fn build_notification_headers(n: &Notification) -> HashMap<String, String> {
    let mut h = HashMap::new();
    h.insert(":method".into(), "POST".into());
    h.insert(":path".into(), format!("{}{}", APNS_PATH_PREFIX, n.token));
    h.insert("apns-topic".into(), n.topic.clone());
    if let Some(exp) = &n.expiration {
        h.insert("apns-expiration".into(), exp.header_value());
    }
    if let Some(cid) = &n.collapse_id {
        h.insert("apns-collapse-id".into(), cid.clone());
    }
    if let Some(p) = &n.priority {
        h.insert("apns-priority".into(), p.value().to_string());
    }
    if let Some(pt) = &n.push_type {
        h.insert("apns-push-type".into(), pt.as_str().into());
    }
    if let Some(id) = &n.apns_id {
        h.insert("apns-id".into(), id.clone());
    }
    h
}

pub(crate) fn parse_notification_response(n: &Notification, r: &RawResponse) -> Response {
    let mut resp = Response {
        accepted: r.status_code == 200,
        status_code: r.status_code,
        apns_id: r.header("apns-id"),
        apns_unique_id: r.header("apns-unique-id"),
        rejection_reason: None,
        token_invalidation_timestamp: None,
    };
    if !resp.accepted {
        let (reason, ts) = parse_error_body(&r.body);
        resp.rejection_reason = reason;
        resp.token_invalidation_timestamp = ts;
    }
    let _ = n;
    resp
}

pub(crate) fn build_broadcast_headers(n: &BroadcastNotification) -> crate::error::Result<HashMap<String, String>> {
    if n.bundle_id.is_empty() || n.bundle_id.contains('/') {
        return Err(crate::error::Error::InvalidArgument(format!("invalid bundle ID {:?}", n.bundle_id)));
    }
    if n.channel_id.is_empty() {
        return Err(crate::error::Error::InvalidArgument("broadcast requires a channel ID".into()));
    }
    let exp = n.expiration.unwrap_or(Expiration::DeliverOnce);
    let priority = n.priority.unwrap_or(DeliveryPriority::Immediate);
    let mut h = HashMap::new();
    h.insert(":method".into(), "POST".into());
    h.insert(":path".into(), format!("{}{}", BROADCAST_PATH_PREFIX, n.bundle_id));
    h.insert("apns-channel-id".into(), n.channel_id.clone());
    h.insert("apns-push-type".into(), PushType::LiveActivity.as_str().into());
    h.insert("apns-expiration".into(), exp.header_value());
    h.insert("apns-priority".into(), priority.value().to_string());
    if let Some(id) = &n.apns_request_id {
        h.insert("apns-request-id".into(), id.clone());
    }
    Ok(h)
}

pub(crate) fn parse_broadcast_response(r: &RawResponse) -> BroadcastResponse {
    let accepted = r.status_code == 200;
    BroadcastResponse {
        accepted,
        status_code: r.status_code,
        apns_request_id: r.header("apns-request-id"),
        apns_unique_id: r.header("apns-unique-id"),
        rejection_reason: if accepted { None } else { parse_error_body(&r.body).0 },
    }
}
