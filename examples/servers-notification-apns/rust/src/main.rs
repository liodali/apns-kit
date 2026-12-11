use apns_kit_demo_server_rust::{Config, DemoServer};

#[tokio::main]
async fn main() -> Result<(), Box<dyn std::error::Error>> {
    let config = Config::from_env();
    let (host, mock) = (config.host.clone(), config.mock);
    let server = DemoServer::start(config).await?;
    println!("[rust] apns-kit demo server on http://{}:{} (mock={})", host, server.port(), mock);
    tokio::signal::ctrl_c().await?;
    server.stop().await;
    Ok(())
}
