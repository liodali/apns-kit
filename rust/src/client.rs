//! The APNs client: send notifications and broadcast Live Activity updates.

use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Arc;
use std::time::Duration;
use std::future::Future;
use std::pin::Pin;

use tokio::net::TcpStream;

use rustls::pki_types::{CertificateDer, PrivateKeyDer};
use rustls::{ClientConfig, RootCertStore};

use crate::auth::{SigningKey, TokenProvider};
use crate::connection::{ConnectionOptions, DEFAULT_MAX_RESPONSE_BODY_SIZE};
use crate::constants::*;
use crate::error::{Error, Result};
use crate::metrics::{Metrics, NoopMetrics};
use crate::notification::*;
use crate::pool::Pool;

/// PEM certificate and key for certificate-based authentication.
#[derive(Clone)]
pub struct ClientCredentials {
    pub certificate_pem: Vec<u8>,
    pub private_key_pem: Vec<u8>,
}

/// Opens the raw (pre-TLS) TCP socket to the APNs server, e.g. through a proxy
/// or a custom DNS resolver (restricted networks). The client wraps the returned
/// stream in TLS itself. Mirrors the socket factories in the Go, Dart and JS ports.
///
/// ```no_run
/// use apns_kit::SocketFactory;
/// use std::sync::Arc;
/// use tokio::net::TcpStream;
///
/// let factory: SocketFactory = Arc::new(|host, port| {
///     Box::pin(async move { TcpStream::connect((host.as_str(), port)).await })
/// });
/// ```
pub type SocketFactory = Arc<
    dyn Fn(String, u16) -> Pin<Box<dyn Future<Output = std::io::Result<TcpStream>> + Send>>
        + Send
        + Sync,
>;

/// Configures a client. Provide exactly one of `signing_key` or `client_credentials`.
#[derive(Clone, Default)]
pub struct ClientOptions {
    pub host: String,
    pub port: Option<u16>,
    pub signing_key: Option<SigningKey>,
    pub token_expiration: Option<Duration>,
    pub client_credentials: Option<ClientCredentials>,
    /// PEM CA roots used to verify the server. When set, they REPLACE the default
    /// roots (only these are trusted); when empty, the bundled `webpki-roots` are
    /// used — not the operating system's live trust store. This is trust-store
    /// configuration, not certificate/public-key pinning: adding a CA trusts any
    /// certificate it signs. For pinning, supply a custom `tls_config`.
    pub trusted_server_certificates: Vec<Vec<u8>>,
    /// Builds the TLS config per connection (e.g. to rotate certificates).
    pub tls_config: Option<Arc<dyn Fn() -> Arc<ClientConfig> + Send + Sync>>,
    /// Opens the raw (pre-TLS) socket, e.g. through a proxy or a custom DNS
    /// resolver. `None` (the default) dials directly. See [`SocketFactory`].
    pub socket_factory: Option<SocketFactory>,
    pub concurrent_connections: usize,
    pub connection_timeout: Option<Duration>,
    /// `None` uses the default; `Some(Duration::ZERO)` disables idle close.
    pub close_after_idle: Option<Duration>,
    pub graceful_shutdown_timeout: Option<Duration>,
    /// Bounds how many acquisitions may wait for a connection at once (X1).
    /// 0 means unbounded; when full, acquisition returns [`Error::Overload`].
    pub max_queued_requests: usize,
    /// Bounds how long an acquisition waits for a connection (X1). `None` means
    /// no deadline; on expiry acquisition returns [`Error::AcquireTimeout`].
    pub acquire_timeout: Option<Duration>,
    /// Caps the reply body read into memory (X1). `None` uses the 1 MiB default.
    pub max_response_body_size: Option<usize>,
    /// Client-side cap on concurrent in-flight streams per connection (X1).
    /// 0 (default) relies on the peer's stream limit only.
    pub max_concurrent_streams: usize,
    /// Receives client metrics (X4). `None` discards them.
    pub metrics: Option<Arc<dyn Metrics>>,
}

const MAX_RETRIES: usize = 3;

/// An HTTP/2 client for APNs. Clients are long-lived and safe to share.
pub struct Client {
    pool: Arc<Pool>,
    closed: AtomicBool,
    close_once: tokio::sync::OnceCell<()>,
    metrics: Arc<dyn Metrics>,
}

impl Client {
    /// Builds a client for the notification gateway (default port 443).
    pub fn new(opts: ClientOptions) -> Result<Client> {
        Client::with_default_port(opts, DEFAULT_APNS_PORT)
    }

    pub(crate) fn with_default_port(opts: ClientOptions, default_port: u16) -> Result<Client> {
        if opts.host.is_empty() {
            return Err(Error::InvalidArgument("no APNs server address specified".into()));
        }
        if opts.port == Some(0) {
            return Err(Error::InvalidArgument("port must be between 1 and 65535".into()));
        }
        if opts.signing_key.is_none() && opts.client_credentials.is_none() {
            return Err(Error::InvalidArgument("provide a signing key or TLS credentials".into()));
        }
        if opts.signing_key.is_some() && opts.client_credentials.is_some() {
            return Err(Error::InvalidArgument("provide a signing key or TLS credentials, not both".into()));
        }
        let capacity = if opts.concurrent_connections == 0 { 1 } else { opts.concurrent_connections };
        let port = opts.port.unwrap_or(default_port);
        let close_after_idle = opts.close_after_idle.unwrap_or(DEFAULT_CLOSE_AFTER_IDLE);
        let token_expiration = opts.token_expiration.unwrap_or(DEFAULT_TOKEN_EXPIRATION);

        let token_provider = opts.signing_key.as_ref()
            .map(|k| Arc::new(TokenProvider::new(k.clone(), token_expiration)));

        let tls_config: Arc<dyn Fn() -> Arc<ClientConfig> + Send + Sync> = match &opts.tls_config {
            Some(f) => f.clone(),
            None => {
                let built = build_tls_config(&opts)?;
                Arc::new(move || built.clone())
            }
        };

        let conn_opts = Arc::new(ConnectionOptions {
            host: opts.host.clone(),
            port,
            tls_config,
            connection_timeout: opts.connection_timeout,
            token_provider,
            socket_factory: opts.socket_factory.clone(),
            close_after_idle,
            graceful_shutdown_timeout: opts.graceful_shutdown_timeout,
            max_response_body_bytes: opts.max_response_body_size.unwrap_or(DEFAULT_MAX_RESPONSE_BODY_SIZE),
            max_concurrent_streams: opts.max_concurrent_streams,
        });

        let metrics: Arc<dyn Metrics> = opts.metrics.clone().unwrap_or_else(|| Arc::new(NoopMetrics));
        let pool = Arc::new(Pool::new(conn_opts, capacity, close_after_idle, opts.max_queued_requests, opts.acquire_timeout, metrics.clone()));
        Ok(Client { pool, closed: AtomicBool::new(false), close_once: tokio::sync::OnceCell::new(), metrics })
    }

    /// Gracefully shuts down the client, closing all connections. Concurrent
    /// callers await the same shutdown completion (R4).
    pub async fn close(&self) {
        self.close_once
            .get_or_init(|| async {
                self.closed.store(true, Ordering::SeqCst);
                self.pool.close().await;
            })
            .await;
    }

    /// Whether `close` has been called.
    pub fn is_closed(&self) -> bool {
        self.closed.load(Ordering::SeqCst)
    }

    pub(crate) async fn request(
        &self,
        headers: std::collections::HashMap<String, String>,
        body: Option<Vec<u8>>,
    ) -> Result<RawResponse> {
        if self.is_closed() {
            return Err(Error::ClientClosed);
        }
        let mut attempt = 0;
        loop {
            let conn = match self.pool.acquire().await {
                Ok(c) => c,
                Err(e) => {
                    if self.is_closed() && matches!(e, Error::PoolClosed | Error::ConnectionNotUsable) {
                        return Err(Error::ClientClosed);
                    }
                    return Err(e);
                }
            };
            match conn.request(headers.clone(), body.clone()).await {
                Ok(resp) => return Ok(resp),
                Err(Error::StreamSaturated) => {
                    // Healthy connection at its stream cap (B2): re-acquire so
                    // the pool can wait for capacity or use another connection.
                    // Does not consume the unprocessed-retry budget, mark the
                    // connection dead, or replay the request.
                    if self.is_closed() {
                        return Err(Error::ClientClosed);
                    }
                    continue;
                }
                Err(e) => {
                    // Retry only failures that prove the request was not
                    // processed. Ambiguous outcomes (DeliveryUnknown) and
                    // truncated replies (StreamClosed) reach the caller
                    // untouched: APNs may have processed the request.
                    let unprocessed = matches!(e, Error::RefusedStream | Error::ConnectionNotUsable | Error::GoAwayUnprocessed);
                    if unprocessed && !self.is_closed() && attempt < MAX_RETRIES {
                        attempt += 1;
                        continue;
                    }
                    if self.is_closed() && matches!(e, Error::ConnectionNotUsable | Error::PoolClosed) {
                        return Err(Error::ClientClosed);
                    }
                    return Err(e);
                }
            }
        }
    }

    /// Sends a push notification. Returns the gateway's accept/reject decision.
    /// Rejection handling depends on the status: 400/404/405/410/413 rejections
    /// are permanent for the unchanged notification; 403 calls for fixing
    /// authentication (an expired provider token is refreshed automatically);
    /// 429 means throttling (back off, then retry); 500 and 503 are transient
    /// (retry later).
    ///
    /// An error means the request did not complete. Known-unprocessed failures
    /// are retried automatically; [`Error::DeliveryUnknown`] means APNs may
    /// have processed the request, so resending may duplicate delivery.
    pub async fn send_notification(&self, n: &Notification) -> Result<Response> {
        if self.is_closed() {
            return Err(Error::ClientClosed);
        }
        // Send-boundary validation: mutable fields must not yield an invalid Live
        // Activity. Enforce the full supported invariants — priority and topic
        // suffix — before network submission (M4, B5).
        if n.push_type == Some(PushType::LiveActivity) {
            let p = n.priority.unwrap_or(DeliveryPriority::Immediate);
            if p != DeliveryPriority::Immediate && p != DeliveryPriority::ConservePower {
                return Err(Error::InvalidArgument("Live Activity notifications must use priority 5 or 10".into()));
            }
            if !n.topic.ends_with(crate::live_activity::LIVE_ACTIVITY_TOPIC_SUFFIX) {
                return Err(Error::InvalidArgument("Live Activity topic must carry the liveactivity suffix".into()));
            }
        }
        self.metrics.notification_sent(&n.topic);
        let start = std::time::Instant::now();
        let raw = match self.request(build_notification_headers(n), Some(n.payload.clone().into_bytes())).await {
            Ok(raw) => raw,
            Err(e) => {
                self.metrics.write_failure(&n.topic);
                return Err(e);
            }
        };
        self.metrics.notification_acknowledged(raw.status_code, start.elapsed());
        let resp = parse_notification_response(n, &raw);
        if !resp.accepted {
            self.metrics.notification_rejected(raw.status_code, resp.rejection_reason.as_deref());
        }
        Ok(resp)
    }

    /// Broadcasts a Live Activity update to a channel (iOS 18+).
    pub async fn send_broadcast_notification(&self, n: &BroadcastNotification) -> Result<BroadcastResponse> {
        if self.is_closed() {
            return Err(Error::ClientClosed);
        }
        let headers = build_broadcast_headers(n)?;
        let raw = self.request(headers, Some(n.payload.clone().into_bytes())).await?;
        Ok(parse_broadcast_response(&raw))
    }
}

fn build_tls_config(opts: &ClientOptions) -> Result<Arc<ClientConfig>> {
    let mut roots = RootCertStore::empty();
    if opts.trusted_server_certificates.is_empty() {
        roots.extend(webpki_roots::TLS_SERVER_ROOTS.iter().cloned());
    } else {
        for pem in &opts.trusted_server_certificates {
            let mut cursor = std::io::Cursor::new(pem);
            for cert in rustls_pemfile::certs(&mut cursor) {
                let cert = cert.map_err(|e| Error::InvalidArgument(format!("bad trusted certificate: {e}")))?;
                roots.add(cert).map_err(|e| Error::InvalidArgument(format!("bad trusted certificate: {e}")))?;
            }
        }
    }

    let builder = ClientConfig::builder_with_provider(crate::connection::ring_provider())
        .with_safe_default_protocol_versions()
        .expect("rustls safe default protocol versions")
        .with_root_certificates(roots);
    let mut config = if let Some(creds) = &opts.client_credentials {
        let mut cert_cursor = std::io::Cursor::new(&creds.certificate_pem);
        let certs: Vec<CertificateDer<'static>> = rustls_pemfile::certs(&mut cert_cursor)
            .collect::<std::result::Result<_, _>>()
            .map_err(|e| Error::InvalidArgument(format!("bad client certificate: {e}")))?;
        let mut key_cursor = std::io::Cursor::new(&creds.private_key_pem);
        let key: PrivateKeyDer<'static> = rustls_pemfile::private_key(&mut key_cursor)
            .map_err(|e| Error::InvalidArgument(format!("bad client key: {e}")))?
            .ok_or_else(|| Error::InvalidArgument("no client private key found".into()))?;
        builder.with_client_auth_cert(certs, key)
            .map_err(|e| Error::InvalidArgument(format!("bad client credentials: {e}")))?
    } else {
        builder.with_no_client_auth()
    };
    config.alpn_protocols = vec![b"h2".to_vec()];
    Ok(Arc::new(config))
}
