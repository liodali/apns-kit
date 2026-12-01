//! # apns-kit
//!
//! An HTTP/2 client for the Apple Push Notification service (APNs), with
//! first-class Live Activities, broadcast push and channel management. The Rust
//! port of apns-kit (design inspired by Pushy; not a fork).
//!
//! ```no_run
//! use apns_kit::{Client, ClientOptions, Notification, PayloadBuilder, DEVELOPMENT_APNS_HOST, SigningKey};
//!
//! # async fn example() -> apns_kit::Result<()> {
//! let key = SigningKey::load_pkcs8_file("AuthKey_ABC.p8", "TEAMID", "KEYID")?;
//! let client = Client::new(ClientOptions {
//!     host: DEVELOPMENT_APNS_HOST.into(),
//!     signing_key: Some(key),
//!     ..Default::default()
//! })?;
//! let payload = PayloadBuilder::new().alert_body("Hello").build();
//! let resp = client.send_notification(&Notification::simple("device-token", "com.example.app", payload)).await?;
//! println!("accepted: {}", resp.accepted);
//! client.close().await;
//! # Ok(())
//! # }
//! ```

mod auth;
mod channel;
mod client;
mod connection;
pub mod constants;
mod error;
mod live_activity;
pub mod metrics;
mod mock_server;
mod notification;
mod payload;
mod pool;
#[cfg(test)]
mod wire_contract;

pub use auth::{AuthenticationToken, SigningKey, TokenProvider, VerificationKey};
pub use channel::{ChannelConfiguration, ChannelManagementClient, CreatedChannel, MessageStoragePolicy};
pub use client::{Client, ClientCredentials, ClientOptions, SocketFactory};
pub use constants::*;
pub use error::{Error, Result};
pub use metrics::{Metrics, NoopMetrics};
pub use live_activity::{
    live_activity_topic, AlertText, LiveActivityNotification, LiveActivityPayloadBuilder,
    LIVE_ACTIVITY_TOPIC_SUFFIX,
};
pub use mock_server::{MockBroadcastChannel, MockServer, MockServerOptions, MockVerificationKey};
pub use notification::{
    BroadcastNotification, BroadcastResponse, DeliveryPriority, Expiration, Notification, PushType,
    Response,
};
pub use payload::{mdm_payload, InterruptionLevel, LiveActivityEvent, PayloadBuilder, DEFAULT_SOUND_FILENAME};
