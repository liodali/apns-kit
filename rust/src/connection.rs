//! A single HTTP/2 connection to the APNs gateway.

use std::collections::HashMap;
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use bytes::Bytes;
use h2::client::SendRequest;
use rustls::pki_types::ServerName;
use tokio::net::TcpStream;
use tokio_rustls::TlsConnector;

use crate::auth::TokenProvider;
use crate::error::{Error, Result};
use crate::notification::{parse_error_body, RawResponse};

/// The ring-backed rustls crypto provider shared by every TLS config in this crate.
///
/// `rustls::crypto::ring::default_provider()` is deprecated upstream (it lacks post-quantum
/// support); we intentionally stay on ring for now, so the single unavoidable call is isolated
/// here rather than scattered (and re-deprecated) at each config site.
#[allow(deprecated)]
pub(crate) fn ring_provider() -> Arc<rustls::crypto::CryptoProvider> {
    Arc::new(rustls::crypto::ring::default_provider())
}

/// Options for establishing a connection.
pub(crate) struct ConnectionOptions {
    pub host: String,
    pub port: u16,
    pub tls_config: Arc<dyn Fn() -> Arc<rustls::ClientConfig> + Send + Sync>,
    pub connection_timeout: Option<Duration>,
    pub token_provider: Option<Arc<TokenProvider>>,
    pub socket_factory: Option<crate::client::SocketFactory>,
    pub close_after_idle: Duration,
    pub graceful_shutdown_timeout: Option<Duration>,
    pub max_response_body_bytes: usize,
    /// Client-side cap on concurrent in-flight streams per connection (X1).
    /// 0 relies on the peer's SETTINGS_MAX_CONCURRENT_STREAMS only.
    pub max_concurrent_streams: usize,
}

/// Default cap on the reply body read into memory (X1).
pub const DEFAULT_MAX_RESPONSE_BODY_SIZE: usize = 1 << 20;

struct ConnState {
    in_flight: AtomicUsize,
    closed: AtomicBool,
    closing: AtomicBool,
    last_used: Mutex<Instant>,
    /// Signalled when the in-flight count drops to zero (graceful drain, R4).
    drained: tokio::sync::Notify,
    /// Coordinates request admission with idle eviction and shutdown so an
    /// admitted request is never aborted as idle, and a closing connection
    /// admits no new request (F3).
    admission: Mutex<()>,
    /// Set by the pool so releasing a stream reservation wakes capacity waiters
    /// (B2).
    capacity_notify: std::sync::OnceLock<Arc<tokio::sync::Notify>>,
}

/// A single HTTP/2 connection. Notifications are multiplexed over it.
pub(crate) struct Connection {
    send_request: SendRequest<Bytes>,
    state: Arc<ConnState>,
    token_provider: Option<Arc<TokenProvider>>,
    host: String,
    driver: Arc<tokio::task::JoinHandle<()>>,
    graceful_shutdown_timeout: Option<Duration>,
    idle_task: Option<tokio::task::JoinHandle<()>>,
    max_response_body_bytes: usize,
    max_concurrent_streams: usize,
}

/// Releases an in-flight reservation on every exit path — success, error, and
/// cancellation (dropping the request future) — so accounting cannot leak (R2).
struct InFlightGuard<'a>(&'a ConnState);

impl Drop for InFlightGuard<'_> {
    fn drop(&mut self) {
        let prev = self.0.in_flight.fetch_sub(1, Ordering::SeqCst);
        *self.0.last_used.lock().unwrap() = Instant::now();
        if prev == 1 {
            self.0.drained.notify_waiters();
        }
        // Wake pool capacity waiters whenever a stream slot frees (B2).
        if let Some(n) = self.0.capacity_notify.get() {
            n.notify_waiters();
        }
    }
}

impl Connection {
    pub async fn connect(opts: &ConnectionOptions) -> Result<Connection> {
        let fut = async {
            let config = (opts.tls_config)();
            let connector = TlsConnector::from(config);
            let tcp = match &opts.socket_factory {
                Some(factory) => factory(opts.host.clone(), opts.port).await?,
                None => TcpStream::connect((opts.host.as_str(), opts.port)).await?,
            };
            let server_name = ServerName::try_from(opts.host.clone())
                .map_err(|e| Error::InvalidArgument(format!("invalid server name: {e}")))?;
            let tls = connector.connect(server_name, tcp).await
                .map_err(|e| Error::Tls(e.to_string()))?;
            let (send_request, connection) = h2::client::handshake(tls).await
                .map_err(|e| Error::Http2(e.to_string()))?;
            let state = Arc::new(ConnState {
                in_flight: AtomicUsize::new(0),
                closed: AtomicBool::new(false),
                closing: AtomicBool::new(false),
                last_used: Mutex::new(Instant::now()),
                drained: tokio::sync::Notify::new(),
                admission: Mutex::new(()),
                capacity_notify: std::sync::OnceLock::new(),
            });
            let driver_state = state.clone();
            let driver = Arc::new(tokio::spawn(async move {
                let _ = connection.await;
                driver_state.closed.store(true, Ordering::SeqCst);
            }));
            // R5: expire idle connections without requiring new traffic. The
            // task never aborts a connection with active streams (R3).
            let idle_task = if !opts.close_after_idle.is_zero() {
                let st = state.clone();
                let drv = driver.clone();
                let idle = opts.close_after_idle;
                Some(tokio::spawn(async move {
                    loop {
                        tokio::time::sleep(idle).await;
                        let should_close = {
                            let _admit = st.admission.lock().unwrap();
                            if st.closed.load(Ordering::SeqCst) || st.closing.load(Ordering::SeqCst) {
                                return;
                            }
                            let elapsed = st.last_used.lock().unwrap().elapsed();
                            if st.in_flight.load(Ordering::SeqCst) == 0 && elapsed >= idle {
                                st.closing.store(true, Ordering::SeqCst);
                                drv.abort();
                                st.closed.store(true, Ordering::SeqCst);
                                true
                            } else {
                                false
                            }
                        };
                        if should_close {
                            return;
                        }
                    }
                }))
            } else {
                None
            };
            Ok(Connection { send_request, state, token_provider: opts.token_provider.clone(), host: opts.host.clone(), driver, graceful_shutdown_timeout: opts.graceful_shutdown_timeout, idle_task, max_response_body_bytes: opts.max_response_body_bytes, max_concurrent_streams: opts.max_concurrent_streams })
        };

        match opts.connection_timeout {
            Some(timeout) => tokio::time::timeout(timeout, fut)
                .await
                .map_err(|_| Error::ConnectionTimeout(timeout.as_millis() as u64))?
                .map_err(|e: Error| e),
            None => fut.await,
        }
    }

    pub fn usable(&self) -> bool {
        !self.state.closing.load(Ordering::SeqCst) && !self.state.closed.load(Ordering::SeqCst)
    }

    pub fn in_flight(&self) -> usize {
        self.state.in_flight.load(Ordering::SeqCst)
    }

    /// Whether this connection can admit another stream under the client-side
    /// cap (X1). A zero cap defers to the peer's stream limit.
    pub fn has_stream_capacity(&self) -> bool {
        self.max_concurrent_streams == 0
            || self.state.in_flight.load(Ordering::SeqCst) < self.max_concurrent_streams
    }

    /// Registers the pool's capacity notify so stream releases wake waiters (B2).
    pub(crate) fn set_capacity_notify(&self, n: Arc<tokio::sync::Notify>) {
        let _ = self.state.capacity_notify.set(n);
    }

    /// Reset the idle clock (called when the pool hands this connection out).
    pub fn touch(&self) {
        *self.state.last_used.lock().unwrap() = Instant::now();
    }

    pub fn mark_closing(&self) {
        self.state.closing.store(true, Ordering::SeqCst);
    }

    /// Marks the connection closing and stops its driver.
    pub fn shutdown(&self) {
        {
            let _admit = self.state.admission.lock().unwrap();
            self.state.closing.store(true, Ordering::SeqCst);
        }
        if let Some(task) = &self.idle_task {
            task.abort();
        }
        self.driver.abort();
    }

    /// Atomically evict this connection if it is dead, or idle with no active
    /// streams. The idle/zero-in-flight check and the closing transition share
    /// the admission lock with request admission, so a request admitted
    /// concurrently is never aborted as idle (F3). Returns true if the
    /// connection should be removed from the pool.
    pub fn evict_if_idle(&self, idle: Duration) -> bool {
        let _admit = self.state.admission.lock().unwrap();
        if !self.usable() {
            return true;
        }
        if !idle.is_zero()
            && self.state.in_flight.load(Ordering::SeqCst) == 0
            && self.state.last_used.lock().unwrap().elapsed() > idle
        {
            self.state.closing.store(true, Ordering::SeqCst);
            if let Some(task) = &self.idle_task {
                task.abort();
            }
            self.driver.abort();
            return true;
        }
        false
    }

    /// Gracefully close (R4): stop admission, drain active requests up to the
    /// configured graceful-shutdown timeout, then stop the driver. With no
    /// timeout configured this terminates immediately.
    pub async fn close_graceful(&self) {
        {
            let _admit = self.state.admission.lock().unwrap();
            self.state.closing.store(true, Ordering::SeqCst);
        }
        if let Some(task) = &self.idle_task {
            task.abort();
        }
        if let Some(timeout) = self.graceful_shutdown_timeout {
            if self.state.in_flight.load(Ordering::SeqCst) > 0 {
                let notified = self.state.drained.notified();
                tokio::pin!(notified);
                notified.as_mut().enable();
                if self.state.in_flight.load(Ordering::SeqCst) > 0 {
                    let _ = tokio::time::timeout(timeout, notified).await;
                }
            }
        }
        self.driver.abort();
        self.state.closed.store(true, Ordering::SeqCst);
    }

    /// Test helper: simulate a long-running stream on a connection that has been
    /// idle past the eviction threshold (for R3 eviction tests).
    #[cfg(test)]
    pub(crate) fn simulate_active_idle(&self) {
        self.state.in_flight.store(1, Ordering::SeqCst);
        *self.state.last_used.lock().unwrap() = Instant::now() - Duration::from_secs(3600);
    }

    /// Test helper: account for a fake in-flight request (graceful-drain tests).
    #[cfg(test)]
    pub(crate) fn begin_fake_request(&self) {
        self.state.in_flight.fetch_add(1, Ordering::SeqCst);
    }

    /// Test helper: complete a fake in-flight request, signalling drain.
    #[cfg(test)]
    pub(crate) fn end_fake_request(&self) {
        let prev = self.state.in_flight.fetch_sub(1, Ordering::SeqCst);
        *self.state.last_used.lock().unwrap() = Instant::now();
        if prev == 1 {
            self.state.drained.notify_waiters();
        }
        if let Some(n) = self.state.capacity_notify.get() {
            n.notify_waiters();
        }
    }

    pub async fn request(
        &self,
        headers: HashMap<String, String>,
        body: Option<Vec<u8>>,
    ) -> Result<RawResponse> {
        // Admission shares the eviction/shutdown lock: check usability and take
        // the in-flight reservation atomically so eviction cannot abort an
        // admitted request, and closing cannot race a new admission (F3).
        let _in_flight = {
            let _admit = self.state.admission.lock().unwrap();
            if !self.usable() {
                return Err(Error::ConnectionNotUsable);
            }
            if !self.has_stream_capacity() {
                // Healthy but full (B2): distinct from a dead connection. The
                // pool waits for capacity or uses another connection.
                return Err(Error::StreamSaturated);
            }
            self.state.in_flight.fetch_add(1, Ordering::SeqCst);
            *self.state.last_used.lock().unwrap() = Instant::now();
            InFlightGuard(&self.state)
        };
        let token = match &self.token_provider {
            Some(p) => Some(p.token()?),
            None => None,
        };

        let method = headers.get(":method").cloned().unwrap_or_else(|| "POST".into());
        let path = headers.get(":path").cloned().unwrap_or_default();
        let uri = format!("https://{}{}", self.host, path);
        let mut builder = http::Request::builder().method(method.as_str()).uri(uri);
        for (k, v) in &headers {
            if !k.starts_with(':') {
                builder = builder.header(k.as_str(), v.as_str());
            }
        }
        if let Some(tok) = &token {
            builder = builder.header("authorization", tok.authorization_header());
        }
        let end_stream = body.is_none();
        let request = builder.body(()).map_err(|e| Error::Http2(e.to_string()))?;

        let result = self.do_request(request, body, end_stream).await;

        // Connection-level failures (GOAWAY, I/O death, refused capacity) make
        // this connection unusable; evict it so retries open a fresh one.
        // Refused streams and truncated replies leave the connection usable.
        if matches!(result, Err(Error::ConnectionNotUsable | Error::GoAwayUnprocessed | Error::DeliveryUnknown)) {
            self.mark_closing();
        }

        let raw = result?;
        if let Some(tok) = &token {
            if raw.status_code == 403 {
                if let (Some(reason), _) = parse_error_body(&raw.body) {
                    if reason == "ExpiredProviderToken" {
                        if let Some(p) = &self.token_provider {
                            p.invalidate(tok);
                        }
                        self.mark_closing();
                    }
                }
            }
        }
        Ok(raw)
    }

    async fn do_request(
        &self,
        request: http::Request<()>,
        body: Option<Vec<u8>>,
        end_stream: bool,
    ) -> Result<RawResponse> {
        let sr = self.send_request.clone();
        // Failures from `ready()` and `send_request()` happen before the
        // request is handed to the connection: nothing was submitted, so they
        // are safe to retry on another connection.
        let mut sr = sr.ready().await.map_err(|_| Error::ConnectionNotUsable)?;
        let (resp_fut, mut send_stream) = sr.send_request(request, end_stream)
            .map_err(|_| Error::ConnectionNotUsable)?;
        // From here on the request may have reached APNs: failures are
        // ambiguous unless HTTP/2 proves the request was not processed.
        if let Some(body) = body {
            send_stream.send_data(Bytes::from(body), true).map_err(map_submitted_error)?;
        }
        let response = resp_fut.await.map_err(map_submitted_error)?;
        let (head, mut recv) = response.into_parts();
        let mut body = Vec::new();
        let limit = self.max_response_body_bytes;
        while let Some(chunk) = recv.data().await {
            // Headers were received, so the request was processed; only the
            // reply body is missing.
            let chunk = chunk.map_err(|_| Error::StreamClosed)?;
            if body.len() + chunk.len() > limit {
                return Err(Error::ResponseTooLarge);
            }
            body.extend_from_slice(&chunk);
            let _ = recv.flow_control().release_capacity(chunk.len());
        }
        let mut headers = HashMap::new();
        for (name, value) in head.headers.iter() {
            if let Ok(v) = value.to_str() {
                headers.insert(name.as_str().to_lowercase(), v.to_string());
            }
        }
        Ok(RawResponse { status_code: head.status.as_u16(), headers, body })
    }
}

/// Classifies a failure that happened after the request was submitted.
///
/// Only two outcomes prove the request was not processed:
/// * RST_STREAM(REFUSED_STREAM) from the peer — an explicit refusal before
///   processing.
/// * A remote GOAWAY error: h2 delivers it only to streams whose ID is above
///   the peer's last-stream-ID, which HTTP/2 guarantees were not processed.
///   Streams at or below the last-stream-ID instead fail with an I/O error
///   when the connection closes, and fall through to the ambiguous case.
///
/// Everything else (I/O failure, library-detected protocol errors, other
/// resets) may have happened after APNs processed the request, so it must not
/// be replayed automatically.
fn map_submitted_error(e: h2::Error) -> Error {
    if e.is_reset() && e.is_remote() && e.reason() == Some(h2::Reason::REFUSED_STREAM) {
        return Error::RefusedStream;
    }
    if e.is_go_away() && e.is_remote() {
        return Error::GoAwayUnprocessed;
    }
    Error::DeliveryUnknown
}
