//! Sends one alert notification with token-based auth.
//!
//! ```sh
//! APNS_KEY_PATH=./AuthKey_ABC.p8 APNS_KEY_ID=ABC123DEFG APNS_TEAM_ID=TEAMID1234 \
//! APNS_TOPIC=com.example.app DEVICE_TOKEN=<hex token> cargo run --example send_notification
//! ```
//!
//! Set `APNS_PRODUCTION=1` for the production gateway. The `.p8` is a real
//! secret: keep it out of version control (see the repository `.gitignore`).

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
    let host = if std::env::var("APNS_PRODUCTION").is_ok() { PRODUCTION_APNS_HOST } else { DEVELOPMENT_APNS_HOST };
    let key = SigningKey::load_pkcs8_file(&env("APNS_KEY_PATH"), &env("APNS_TEAM_ID"), &env("APNS_KEY_ID"))?;
    let client = Client::new(ClientOptions {
        host: host.into(),
        signing_key: Some(key),
        connection_timeout: Some(Duration::from_secs(10)),
        ..Default::default()
    })?;

    let payload = PayloadBuilder::new()
        .alert_title("apns-kit")
        .alert_body("Hello from Rust!")
        .sound("default")
        .build();

    let resp = client
        .send_notification(&Notification {
            token: env("DEVICE_TOKEN"),
            topic: env("APNS_TOPIC"),
            push_type: Some(PushType::Alert),
            payload,
            ..Default::default()
        })
        .await?;

    if resp.accepted {
        println!("Accepted (apns-id {:?})", resp.apns_id);
    } else {
        println!("Rejected: {:?}", resp.rejection_reason);
    }
    client.close().await;
    Ok(())
}
