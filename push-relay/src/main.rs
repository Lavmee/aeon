//! `aeon-push`: the push relay. See the library's documentation for what it does.

use std::net::SocketAddr;
use std::path::PathBuf;
use std::sync::Arc;

use anyhow::{Context, Result};
use clap::Parser;

/// The push relay for the Aeon app: Macs ask it for pushes to their phones, it sends them to APNs
/// with the developer's key.
#[derive(Parser)]
#[command(version)]
struct Args {
    /// Where to listen; TLS is a proxy's in front.
    #[arg(long, env = "AEON_PUSH_LISTEN", default_value = "127.0.0.1:8470")]
    listen: SocketAddr,
    /// The APNs key (AuthKey_<key id>.p8), the handle key and the revocations.
    #[arg(long, env = "AEON_PUSH_HOME", default_value = "/var/lib/aeon-push")]
    home: PathBuf,
    /// The Apple developer team whose key signs the pushes.
    #[arg(long, env = "AEON_PUSH_TEAM")]
    team: String,
    /// The app's bundle id: the only app pushes go to.
    #[arg(long, env = "AEON_PUSH_TOPIC")]
    topic: String,
    /// The header a proxy in front puts the client's address in (cf-connecting-ip,
    /// x-forwarded-for). Set it only behind such a proxy: anyone can send the header.
    #[arg(long, env = "AEON_PUSH_CLIENT_IP_HEADER")]
    client_ip_header: Option<String>,
}

#[tokio::main]
async fn main() -> Result<()> {
    tracing_subscriber::fmt()
        .with_env_filter(
            tracing_subscriber::EnvFilter::try_from_default_env().unwrap_or_else(|_| "aeon_push=info".into()),
        )
        .init();
    let args = Args::parse();
    let config = aeon_push::Config {
        home: args.home,
        team: args.team,
        topic: args.topic,
        client_ip_header: args.client_ip_header.map(|h| h.to_ascii_lowercase()),
        apns_server: None,
    };
    let relay = Arc::new(aeon_push::Relay::open(config)?);
    let listener =
        tokio::net::TcpListener::bind(args.listen).await.with_context(|| format!("listening on {}", args.listen))?;
    tracing::info!("aeon-push {} on {}", env!("CARGO_PKG_VERSION"), args.listen);
    aeon_push::serve(listener, relay).await;
    Ok(())
}
