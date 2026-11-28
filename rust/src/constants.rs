//! Hosts, ports and default durations.

use std::time::Duration;

/// Production APNs gateway host.
pub const PRODUCTION_APNS_HOST: &str = "api.push.apple.com";
/// Development (sandbox) APNs gateway host.
pub const DEVELOPMENT_APNS_HOST: &str = "api.sandbox.push.apple.com";
/// Default APNs port.
pub const DEFAULT_APNS_PORT: u16 = 443;
/// Alternate APNs port (firewall-friendly).
pub const ALTERNATE_APNS_PORT: u16 = 2197;

/// Development channel-management host.
pub const DEVELOPMENT_CHANNEL_MANAGEMENT_HOST: &str = "api-manage-broadcast.sandbox.push.apple.com";
/// Development channel-management port.
pub const DEVELOPMENT_CHANNEL_MANAGEMENT_PORT: u16 = 2195;
/// Production channel-management host.
pub const PRODUCTION_CHANNEL_MANAGEMENT_HOST: &str = "api-manage-broadcast.push.apple.com";
/// Production channel-management port.
pub const PRODUCTION_CHANNEL_MANAGEMENT_PORT: u16 = 2196;

/// Default idle time before a connection is closed.
pub const DEFAULT_CLOSE_AFTER_IDLE: Duration = Duration::from_secs(60);
/// Default authentication-token lifetime.
pub const DEFAULT_TOKEN_EXPIRATION: Duration = Duration::from_secs(50 * 60);
/// Default notification expiration period (one day).
pub const DEFAULT_EXPIRATION_PERIOD: Duration = Duration::from_secs(24 * 60 * 60);
