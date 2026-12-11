//! Creates, reads, lists and deletes a broadcast channel (iOS 18+). Channel
//! management uses its own APNs hosts (ports 2195/2196).
//!
//! ```sh
//! APNS_KEY_PATH=./AuthKey_ABC.p8 APNS_KEY_ID=ABC123DEFG APNS_TEAM_ID=TEAMID1234 \
//! APNS_TOPIC=com.example.app cargo run --example channel_management
//! ```
//!
//! Set `APNS_PRODUCTION=1` for the production management host.

use apns_kit::*;
use std::time::Duration;

fn env(name: &str) -> String {
    std::env::var(name).unwrap_or_else(|_| {
        eprintln!("missing environment variable {name}");
        std::process::exit(1);
    })
}

#[tokio::main]
async fn main() -> Result<()> {
    let host = if std::env::var("APNS_PRODUCTION").is_ok() {
        PRODUCTION_CHANNEL_MANAGEMENT_HOST
    } else {
        DEVELOPMENT_CHANNEL_MANAGEMENT_HOST
    };
    let bundle_id = env("APNS_TOPIC");

    let key = SigningKey::load_pkcs8_file(&env("APNS_KEY_PATH"), &env("APNS_TEAM_ID"), &env("APNS_KEY_ID"))?;
    let cm = ChannelManagementClient::new(ClientOptions {
        host: host.into(),
        signing_key: Some(key),
        connection_timeout: Some(Duration::from_secs(10)),
        ..Default::default()
    })?;

    let created = cm.create_channel(&bundle_id, MessageStoragePolicy::NoMessageStored, None).await?;
    println!("Created channel {}", created.channel_id);

    let config = cm.read_channel(&bundle_id, &created.channel_id, None).await?;
    println!("Read channel: push-type={} storage-policy={:?}", config.push_type, config.message_storage_policy);

    let (channels, _) = cm.list_channels(&bundle_id, None).await?;
    println!("App has {} channel(s)", channels.len());

    cm.delete_channel(&bundle_id, &created.channel_id, None).await?;
    println!("Deleted channel");

    cm.close().await;
    Ok(())
}
