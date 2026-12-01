//! Management of broadcast channels for Live Activities (iOS 18+).

use std::collections::HashMap;

use serde_json::{json, Value};

use crate::client::{Client, ClientOptions};
use crate::constants::*;
use crate::error::{Error, Result};
use crate::notification::{parse_error_body, RawResponse};

/// Whether APNs stores broadcasts for offline devices. Fixed at creation.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum MessageStoragePolicy {
    NoMessageStored,
    MostRecentMessageStored,
}

impl MessageStoragePolicy {
    fn value(&self) -> u8 {
        match self {
            MessageStoragePolicy::NoMessageStored => 0,
            MessageStoragePolicy::MostRecentMessageStored => 1,
        }
    }
    fn from_value(v: u8) -> Option<MessageStoragePolicy> {
        match v {
            0 => Some(MessageStoragePolicy::NoMessageStored),
            1 => Some(MessageStoragePolicy::MostRecentMessageStored),
            _ => None,
        }
    }
}

/// A newly created channel.
#[derive(Debug)]
pub struct CreatedChannel {
    pub channel_id: String,
    pub apns_request_id: Option<String>,
}

/// A channel's configuration.
#[derive(Debug)]
pub struct ChannelConfiguration {
    pub channel_id: String,
    pub message_storage_policy: Option<MessageStoragePolicy>,
    pub push_type: String,
    pub apns_request_id: Option<String>,
}

/// Manages broadcast channels (iOS 18+). Uses the dedicated management hosts
/// (ports 2195 dev / 2196 prod by default).
pub struct ChannelManagementClient {
    client: Client,
}

impl ChannelManagementClient {
    pub fn new(opts: ClientOptions) -> Result<ChannelManagementClient> {
        let port = match opts.host.as_str() {
            PRODUCTION_CHANNEL_MANAGEMENT_HOST => PRODUCTION_CHANNEL_MANAGEMENT_PORT,
            DEVELOPMENT_CHANNEL_MANAGEMENT_HOST => DEVELOPMENT_CHANNEL_MANAGEMENT_PORT,
            _ => 443,
        };
        let client = Client::with_default_port(opts, port)?;
        Ok(ChannelManagementClient { client })
    }

    pub async fn close(&self) {
        self.client.close().await;
    }

    /// Creates a channel and returns its ID. The storage policy is fixed.
    pub async fn create_channel(
        &self,
        bundle_id: &str,
        policy: MessageStoragePolicy,
        apns_request_id: Option<&str>,
    ) -> Result<CreatedChannel> {
        let path = app_path(bundle_id, "channels")?;
        let body = json!({"message-storage-policy": policy.value(), "push-type": "LiveActivity"}).to_string();
        let mut headers = HashMap::new();
        headers.insert(":method".into(), "POST".into());
        headers.insert(":path".into(), path);
        let resp = self.send(headers, apns_request_id, Some(body.into_bytes()), 201).await?;
        let channel_id = resp.header("apns-channel-id")
            .ok_or_else(|| Error::InvalidArgument("APNs created a channel but did not return its ID".into()))?;
        Ok(CreatedChannel { channel_id, apns_request_id: resp.header("apns-request-id") })
    }

    /// Reads a channel's configuration.
    pub async fn read_channel(
        &self,
        bundle_id: &str,
        channel_id: &str,
        apns_request_id: Option<&str>,
    ) -> Result<ChannelConfiguration> {
        let path = app_path(bundle_id, "channels")?;
        let mut headers = HashMap::new();
        headers.insert(":method".into(), "GET".into());
        headers.insert(":path".into(), path);
        headers.insert("apns-channel-id".into(), channel_id.into());
        let resp = self.send(headers, apns_request_id, None, 200).await?;
        let body: Value = serde_json::from_slice(&resp.body)?;
        let policy = body.get("message-storage-policy").and_then(|v| v.as_u64())
            .and_then(|v| MessageStoragePolicy::from_value(v as u8));
        Ok(ChannelConfiguration {
            channel_id: channel_id.into(),
            message_storage_policy: policy,
            push_type: body.get("push-type").and_then(|v| v.as_str()).unwrap_or("").into(),
            apns_request_id: resp.header("apns-request-id"),
        })
    }

    /// Deletes a channel. This cannot be undone.
    pub async fn delete_channel(
        &self,
        bundle_id: &str,
        channel_id: &str,
        apns_request_id: Option<&str>,
    ) -> Result<Option<String>> {
        let path = app_path(bundle_id, "channels")?;
        let mut headers = HashMap::new();
        headers.insert(":method".into(), "DELETE".into());
        headers.insert(":path".into(), path);
        headers.insert("apns-channel-id".into(), channel_id.into());
        let resp = self.send(headers, apns_request_id, None, 204).await?;
        Ok(resp.header("apns-request-id"))
    }

    /// Lists the IDs of every active channel of an app.
    pub async fn list_channels(
        &self,
        bundle_id: &str,
        apns_request_id: Option<&str>,
    ) -> Result<(Vec<String>, Option<String>)> {
        let path = app_path(bundle_id, "all-channels")?;
        let mut headers = HashMap::new();
        headers.insert(":method".into(), "GET".into());
        headers.insert(":path".into(), path);
        let resp = self.send(headers, apns_request_id, None, 200).await?;
        let mut channels = Vec::new();
        if !resp.body.is_empty() {
            let body: Value = serde_json::from_slice(&resp.body)?;
            if let Some(arr) = body.get("channels").and_then(|v| v.as_array()) {
                for v in arr {
                    if let Some(s) = v.as_str() {
                        channels.push(s.to_string());
                    }
                }
            }
        }
        Ok((channels, resp.header("apns-request-id")))
    }

    async fn send(
        &self,
        mut headers: HashMap<String, String>,
        apns_request_id: Option<&str>,
        body: Option<Vec<u8>>,
        expected_status: u16,
    ) -> Result<RawResponse> {
        if let Some(id) = apns_request_id {
            headers.insert("apns-request-id".into(), id.into());
        }
        let resp = self.client.request(headers, body).await?;
        if resp.status_code != expected_status {
            let (reason, _) = parse_error_body(&resp.body);
            return Err(Error::ChannelManagement {
                status_code: resp.status_code,
                reason,
                apns_request_id: resp.header("apns-request-id"),
            });
        }
        Ok(resp)
    }
}

pub(crate) fn app_path(bundle_id: &str, resource: &str) -> Result<String> {
    if bundle_id.is_empty() || bundle_id.contains('/') {
        return Err(Error::InvalidArgument(format!("invalid bundle ID {bundle_id:?}")));
    }
    Ok(format!("/1/apps/{bundle_id}/{resource}"))
}
