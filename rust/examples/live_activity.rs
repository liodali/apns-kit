//! Updates (or ends) a Live Activity, or broadcasts an update to a channel.
//!
//! ```sh
//! APNS_KEY_PATH=./AuthKey_ABC.p8 APNS_KEY_ID=ABC123DEFG APNS_TEAM_ID=TEAMID1234 \
//! APNS_TOPIC=com.example.app DEVICE_TOKEN=<activity hex token> cargo run --example live_activity
//! ```
//!
//! Set `CHANNEL_ID=<base64 channel ID>` to broadcast to a channel (iOS 18+),
//! `END=1` to end the activity, and `APNS_PRODUCTION=1` for production. The
//! content state must match your app's `ActivityAttributes.ContentState`.

use apns_kit::*;
use std::time::{Duration, SystemTime};

fn env(name: &str) -> String {
    std::env::var(name).unwrap_or_else(|_| {
        eprintln!("missing environment variable {name}");
        std::process::exit(1);
    })
}

#[tokio::main]
async fn main() -> Result<()> {
    let host = if std::env::var("APNS_PRODUCTION").is_ok() { PRODUCTION_APNS_HOST } else { DEVELOPMENT_APNS_HOST };
    let bundle_id = env("APNS_TOPIC");
    let ending = std::env::var("END").is_ok();

    let state = if ending {
        serde_json::json!({"status": "Delivered", "progress": 1.0})
    } else {
        serde_json::json!({"status": "On its way", "progress": 0.5})
    };
    let event = if ending { LiveActivityEvent::End } else { LiveActivityEvent::Update };

    let mut builder = LiveActivityPayloadBuilder::new()
        .event(event)
        .content_state(state.as_object().unwrap().clone())
        .alert_title(AlertText::Literal("apns-kit".into()))
        .alert_body(AlertText::Literal(state["status"].as_str().unwrap().into()))
        .alert_sound("default");
    builder = if ending {
        builder.dismissal_date(SystemTime::now() + Duration::from_secs(3600))
    } else {
        builder.stale_date(SystemTime::now() + Duration::from_secs(15 * 60))
    };
    let payload = builder.build()?;

    let key = SigningKey::load_pkcs8_file(&env("APNS_KEY_PATH"), &env("APNS_TEAM_ID"), &env("APNS_KEY_ID"))?;
    let client = Client::new(ClientOptions {
        host: host.into(),
        signing_key: Some(key),
        connection_timeout: Some(Duration::from_secs(10)),
        ..Default::default()
    })?;

    let accepted = if let Ok(channel_id) = std::env::var("CHANNEL_ID") {
        let resp = client
            .send_broadcast_notification(&BroadcastNotification {
                bundle_id: bundle_id.clone(),
                channel_id,
                payload,
                expiration: None,
                priority: None,
                apns_request_id: None,
            })
            .await?;
        resp.accepted
    } else {
        let la = LiveActivityNotification::new(env("DEVICE_TOKEN"), &bundle_id, payload, DeliveryPriority::ConservePower)?;
        let resp = client.send_notification(&la.to_notification()).await?;
        resp.accepted
    };

    println!("{}", if accepted { "Accepted" } else { "Rejected" });
    client.close().await;
    Ok(())
}
