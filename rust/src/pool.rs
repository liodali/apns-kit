//! A bounded pool of connections with exponential backoff.

use std::future::Future;
use std::pin::Pin;
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use tokio::sync::Notify;

use rand::Rng;

use crate::connection::{Connection, ConnectionOptions};
use crate::error::{Error, Result};
use crate::metrics::Metrics;

/// Opens a connection. Injected so tests can gate, delay, or fail dials.
pub(crate) type ConnectFn =
    Arc<dyn Fn() -> Pin<Box<dyn Future<Output = Result<Connection>> + Send>> + Send + Sync>;

const MIN_CONNECT_DELAY: Duration = Duration::from_secs(1);
const MAX_CONNECT_DELAY: Duration = Duration::from_secs(60);

/// What an acquisition should do after inspecting pool state under the lock.
enum Action {
    Dial(Duration),
    Reuse(Arc<Connection>),
    Wait,
}

struct PoolState {
    connections: Vec<Arc<Connection>>,
    /// Slots reserved by in-progress dials. Counted toward capacity so concurrent
    /// cold-start acquisitions cannot exceed the connection limit (R1).
    pending: usize,
    /// Acquisitions currently waiting for a slot (bounded by max_queued, X1).
    waiting: usize,
    delay: Duration,
    closed: bool,
}

/// A bounded pool of connections. While below capacity, acquisitions open new
/// connections; once full, they spread over open connections (each multiplexes
/// many notifications). Failed attempts back off from 1s to 60s.
pub(crate) struct Pool {
    // A synchronous mutex: the lock is never held across an await, and RAII
    // guards must be able to release reservations from `Drop` (R2).
    state: Mutex<PoolState>,
    /// Woken whenever a connection becomes available or a reservation is released.
    available: Arc<Notify>,
    connect: ConnectFn,
    capacity: usize,
    close_after_idle: Duration,
    max_queued: usize,
    acquire_timeout: Option<Duration>,
    metrics: Arc<dyn Metrics>,
}

/// Releases a pending dial reservation on every exit path — success, error, and
/// cancellation (dropping the acquire future) — and wakes queued waiters (R2).
struct Reservation<'a>(&'a Pool);

impl Drop for Reservation<'_> {
    fn drop(&mut self) {
        {
            let mut state = self.0.state.lock().unwrap();
            state.pending = state.pending.saturating_sub(1);
        }
        self.0.available.notify_waiters();
    }
}

/// Releases a waiting-acquisition count on every exit path, including
/// cancellation (X1, R2).
struct WaitingGuard<'a>(&'a Pool);

impl Drop for WaitingGuard<'_> {
    fn drop(&mut self) {
        let mut state = self.0.state.lock().unwrap();
        state.waiting = state.waiting.saturating_sub(1);
    }
}

impl Pool {
    pub fn new(opts: Arc<ConnectionOptions>, capacity: usize, close_after_idle: Duration, max_queued: usize, acquire_timeout: Option<Duration>, metrics: Arc<dyn Metrics>) -> Pool {
        let connect: ConnectFn = Arc::new(move || {
            let opts = opts.clone();
            Box::pin(async move { Connection::connect(&opts).await })
        });
        Pool {
            state: Mutex::new(PoolState { connections: Vec::new(), pending: 0, waiting: 0, delay: Duration::ZERO, closed: false }),
            available: Arc::new(Notify::new()),
            connect,
            capacity,
            close_after_idle,
            max_queued,
            acquire_timeout,
            metrics,
        }
    }

    pub async fn acquire(&self) -> Result<Arc<Connection>> {
        let deadline = self.acquire_timeout.map(|t| Instant::now() + t);
        loop {
            let notified = self.available.notified();
            tokio::pin!(notified);
            // The lock is scoped to this block so the (non-Send) guard is dropped
            // before any await point.
            let action = {
                let mut state = self.state.lock().unwrap();
                if state.closed {
                    return Err(Error::PoolClosed);
                }
                // Evict dead connections, and idle ones only when they have no
                // active streams so a long-running request is never aborted as
                // "idle" (R3).
                let idle = self.close_after_idle;
                let metrics = self.metrics.clone();
                state.connections.retain(|c| {
                    // The idle check and closing transition are atomic with
                    // request admission inside the connection (F3).
                    if c.evict_if_idle(idle) {
                        metrics.connection_removed();
                        false
                    } else {
                        true
                    }
                });

                // Hard capacity: established connections plus pending reservations
                // count toward one limit (R1).
                if state.connections.len() + state.pending < self.capacity {
                    state.pending += 1;
                    Action::Dial(state.delay)
                } else if let Some(c) = pick(&state.connections) {
                    // At capacity: reuse the least busy usable connection.
                    c.touch();
                    Action::Reuse(c)
                } else {
                    // Bound the waiting queue so work cannot grow without limit (X1).
                    if self.max_queued > 0 && state.waiting >= self.max_queued {
                        self.metrics.acquisition_overload();
                        return Err(Error::Overload);
                    }
                    state.waiting += 1;
                    // Register for a wakeup before releasing the lock.
                    notified.as_mut().enable();
                    Action::Wait
                }
            };
            match action {
                Action::Dial(delay) => {
                    // The acquisition deadline covers cold dials too, not just
                    // queue time (F4). Timing out drops the dial, releasing its
                    // reservation and waking waiters.
                    if let Some(d) = deadline {
                        let remaining = d.saturating_duration_since(Instant::now());
                        return match tokio::time::timeout(remaining, self.dial(delay)).await {
                            Ok(result) => result,
                            Err(_) => Err(Error::AcquireTimeout(
                                self.acquire_timeout.unwrap().as_millis() as u64,
                            )),
                        };
                    }
                    return self.dial(delay).await;
                }
                Action::Reuse(c) => return Ok(c),
                Action::Wait => {
                    let _waiting = WaitingGuard(self);
                    if let Some(d) = deadline {
                        let remaining = d.saturating_duration_since(Instant::now());
                        if tokio::time::timeout(remaining, notified).await.is_err() {
                            return Err(Error::AcquireTimeout(
                                self.acquire_timeout.unwrap().as_millis() as u64,
                            ));
                        }
                    } else {
                        notified.await;
                    }
                }
            }
        }
    }

    /// Open a connection while holding a pending reservation. The reservation is
    /// released by the guard on success, error, or cancellation.
    async fn dial(&self, delay: Duration) -> Result<Arc<Connection>> {
        let _reservation = Reservation(self);
        if !delay.is_zero() {
            tokio::time::sleep(jitter(delay)).await;
        }
        let result = (self.connect)().await;

        let mut state = self.state.lock().unwrap();
        match result {
            Ok(conn) => {
                state.delay = Duration::ZERO;
                if state.closed {
                    drop(state);
                    conn.shutdown();
                    return Err(Error::PoolClosed);
                }
                let conn = Arc::new(conn);
                conn.set_capacity_notify(self.available.clone());
                state.connections.push(conn.clone());
                drop(state);
                self.metrics.connection_added();
                Ok(conn)
            }
            Err(e) => {
                if !state.closed {
                    state.delay = next_delay(delay);
                }
                drop(state);
                self.metrics.connection_creation_failed();
                Err(e)
            }
        }
        // `_reservation` drops here (and on cancellation), releasing the slot
        // and waking waiters.
    }

    pub async fn close(&self) {
        let conns: Vec<Arc<Connection>> = {
            let mut state = self.state.lock().unwrap();
            if state.closed {
                return;
            }
            state.closed = true;
            std::mem::take(&mut state.connections)
        };
        // Wake queued acquisitions so they observe the closed pool.
        self.available.notify_waiters();
        // Drain active requests concurrently, forcing termination at each
        // connection's graceful-shutdown deadline (R4).
        let mut handles = Vec::new();
        for c in conns {
            self.metrics.connection_removed();
            handles.push(tokio::spawn(async move {
                c.close_graceful().await;
            }));
        }
        for h in handles {
            let _ = h.await;
        }
    }
}

fn pick(connections: &[Arc<Connection>]) -> Option<Arc<Connection>> {
    connections
        .iter()
        // Capacity-aware (B2): never select a healthy but saturated connection.
        .filter(|c| c.usable() && c.has_stream_capacity())
        .min_by_key(|c| c.in_flight())
        .cloned()
}

fn next_delay(delay: Duration) -> Duration {
    let doubled = delay * 2;
    if doubled < MIN_CONNECT_DELAY {
        MIN_CONNECT_DELAY
    } else if doubled > MAX_CONNECT_DELAY {
        MAX_CONNECT_DELAY
    } else {
        doubled
    }
}

/// Bounded "equal jitter": the result is in [delay/2, delay], spreading
/// synchronized reconnect bursts (X2).
fn jitter(delay: Duration) -> Duration {
    if delay.is_zero() {
        return delay;
    }
    let half = delay / 2;
    let extra_ms = rand::thread_rng().gen_range(0..=(delay - half).as_millis() as u64);
    half + Duration::from_millis(extra_ms)
}

#[cfg(test)]
impl Pool {
    fn with_connect(connect: ConnectFn, capacity: usize, close_after_idle: Duration) -> Pool {
        Pool::with_limits(connect, capacity, close_after_idle, 0, None)
    }

    fn with_limits(connect: ConnectFn, capacity: usize, close_after_idle: Duration, max_queued: usize, acquire_timeout: Option<Duration>) -> Pool {
        Pool {
            state: Mutex::new(PoolState { connections: Vec::new(), pending: 0, waiting: 0, delay: Duration::ZERO, closed: false }),
            available: Arc::new(Notify::new()),
            connect,
            capacity,
            close_after_idle,
            max_queued,
            acquire_timeout,
            metrics: Arc::new(crate::metrics::NoopMetrics),
        }
    }

    fn counts(&self) -> (usize, usize) {
        let s = self.state.lock().unwrap();
        (s.connections.len(), s.pending)
    }

    fn seed(&self, conn: Arc<Connection>) {
        self.state.lock().unwrap().connections.push(conn);
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::mock_server::{MockServer, MockServerOptions};
    use std::collections::HashMap;
    use std::sync::atomic::{AtomicUsize, Ordering};

    fn tls_config() -> Arc<rustls::ClientConfig> {
        let ca = std::fs::read("tests/certs/ca.pem").unwrap();
        let mut roots = rustls::RootCertStore::empty();
        let mut cursor = std::io::Cursor::new(&ca);
        for cert in rustls_pemfile::certs(&mut cursor) {
            roots.add(cert.unwrap()).unwrap();
        }
        let mut config = rustls::ClientConfig::builder()
            .with_root_certificates(roots)
            .with_no_client_auth();
        config.alpn_protocols = vec![b"h2".to_vec()];
        Arc::new(config)
    }

    async fn start_server() -> MockServer {
        MockServer::start(MockServerOptions {
            server_certificate_pem: std::fs::read("tests/certs/server.pem").unwrap(),
            server_private_key_pem: std::fs::read("tests/certs/server.key").unwrap(),
            request_client_certificate: false,
            client_ca_pem: vec![],
            tls_topic: None,
            device_tokens_by_topic: HashMap::new(),
            expiration_timestamps_by_device_token: HashMap::new(),
            verification_keys: vec![],
            broadcast_channels: vec![],
        on_request: None,
        })
        .await
        .unwrap()
    }

    fn opts_with(server: &MockServer, close_after_idle: Duration, graceful: Option<Duration>) -> Arc<ConnectionOptions> {
        let addr = server.addr();
        Arc::new(ConnectionOptions {
            host: addr.ip().to_string(),
            port: addr.port(),
            tls_config: Arc::new(tls_config),
            connection_timeout: None,
            token_provider: None,
            socket_factory: None,
            close_after_idle,
            graceful_shutdown_timeout: graceful,
            max_response_body_bytes: 1 << 20,
            max_concurrent_streams: 0,
        })
    }

    fn opts_for(server: &MockServer) -> Arc<ConnectionOptions> {
        opts_with(server, Duration::ZERO, None)
    }

    /// R1: with capacity one, concurrent cold-start acquisitions must never have
    /// more than one dial pending nor establish more than one connection.
    #[tokio::test]
    async fn hard_capacity_limits_concurrent_dials() {
        if !std::path::Path::new("tests/certs/server.pem").exists() { return; } // skip without repo fixtures (published crate)
        let server = start_server().await;
        let opts = opts_for(&server);
        let concurrent = Arc::new(AtomicUsize::new(0));
        let max = Arc::new(AtomicUsize::new(0));
        let (c, m) = (concurrent.clone(), max.clone());
        let connect: ConnectFn = Arc::new(move || {
            let (opts, c, m) = (opts.clone(), c.clone(), m.clone());
            Box::pin(async move {
                let now = c.fetch_add(1, Ordering::SeqCst) + 1;
                m.fetch_max(now, Ordering::SeqCst);
                // Hold the dial open so overlap would be observable.
                tokio::time::sleep(Duration::from_millis(50)).await;
                let r = Connection::connect(&opts).await;
                c.fetch_sub(1, Ordering::SeqCst);
                r
            })
        });
        let pool = Arc::new(Pool::with_connect(connect, 1, Duration::ZERO));
        let mut handles = Vec::new();
        for _ in 0..12 {
            let p = pool.clone();
            handles.push(tokio::spawn(async move { p.acquire().await }));
        }
        for h in handles {
            h.await.unwrap().unwrap();
        }
        assert_eq!(max.load(Ordering::SeqCst), 1, "at most one dial pending at a time");
        let (conns, pending) = pool.counts();
        assert_eq!(conns, 1, "at most one connection established");
        assert_eq!(pending, 0);
        server.stop();
    }

    /// R2: dropping an acquisition mid-dial releases its reservation so capacity
    /// recovers and later acquisitions still progress.
    #[tokio::test]
    async fn cancelled_dial_releases_reservation() {
        // A dial that never completes on its own; no server needed.
        let connect: ConnectFn = Arc::new(|| {
            Box::pin(async {
                tokio::time::sleep(Duration::from_secs(3600)).await;
                Err(Error::ConnectionTimeout(0))
            })
        });
        let pool = Arc::new(Pool::with_connect(connect, 1, Duration::ZERO));

        let p = pool.clone();
        let handle = tokio::spawn(async move { p.acquire().await });
        tokio::time::sleep(Duration::from_millis(50)).await;
        assert_eq!(pool.counts().1, 1, "reservation taken");

        handle.abort();
        let _ = handle.await;
        tokio::time::sleep(Duration::from_millis(50)).await;
        assert_eq!(pool.counts().1, 0, "reservation released on cancellation");

        // Capacity recovered: a new acquisition can reserve the freed slot.
        let p = pool.clone();
        let h2 = tokio::spawn(async move { p.acquire().await });
        tokio::time::sleep(Duration::from_millis(50)).await;
        assert_eq!(pool.counts().1, 1, "new acquisition reserves the freed slot");
        h2.abort();
        let _ = h2.await;
    }

    /// R3: a connection with an active stream is never evicted as idle, even when
    /// it has been idle past the threshold.
    #[tokio::test]
    async fn active_stream_survives_idle_eviction() {
        if !std::path::Path::new("tests/certs/server.pem").exists() { return; } // skip without repo fixtures (published crate)
        let server = start_server().await;
        let opts = opts_for(&server);
        let conn = Arc::new(Connection::connect(&opts).await.unwrap());
        conn.simulate_active_idle();

        let dialed = Arc::new(AtomicUsize::new(0));
        let d = dialed.clone();
        let connect: ConnectFn = Arc::new(move || {
            let (opts, d) = (opts.clone(), d.clone());
            Box::pin(async move {
                d.fetch_add(1, Ordering::SeqCst);
                Connection::connect(&opts).await
            })
        });
        // Tiny idle threshold: the connection is "idle" but has an active stream.
        let pool = Pool::with_connect(connect, 1, Duration::from_millis(1));
        pool.seed(conn.clone());

        let got = pool.acquire().await.unwrap();
        assert!(Arc::ptr_eq(&got, &conn), "active connection reused, not evicted");
        assert_eq!(dialed.load(Ordering::SeqCst), 0, "no replacement dial");
        assert_eq!(pool.counts().0, 1);
        server.stop();
    }

    /// R4: graceful close stops admission and waits for an active request to
    /// drain before terminating.
    #[tokio::test]
    async fn graceful_close_drains_active_request() {
        if !std::path::Path::new("tests/certs/server.pem").exists() { return; } // skip without repo fixtures (published crate)
        let server = start_server().await;
        let opts = opts_with(&server, Duration::ZERO, Some(Duration::from_secs(5)));
        let conn = Arc::new(Connection::connect(&opts).await.unwrap());
        conn.begin_fake_request();

        let c = conn.clone();
        let handle = tokio::spawn(async move { c.close_graceful().await });
        tokio::time::sleep(Duration::from_millis(100)).await;
        assert!(!handle.is_finished(), "graceful close must wait for the active request");
        assert!(!conn.usable(), "admission stopped during drain");

        conn.end_fake_request();
        tokio::time::timeout(Duration::from_secs(2), handle).await.unwrap().unwrap();
        assert_eq!(conn.in_flight(), 0);
        server.stop();
    }

    /// R4: graceful close forces termination at the deadline when a request
    /// never completes.
    #[tokio::test]
    async fn graceful_close_forces_termination_at_deadline() {
        if !std::path::Path::new("tests/certs/server.pem").exists() { return; } // skip without repo fixtures (published crate)
        let server = start_server().await;
        let opts = opts_with(&server, Duration::ZERO, Some(Duration::from_millis(200)));
        let conn = Connection::connect(&opts).await.unwrap();
        conn.begin_fake_request(); // never completes

        let start = std::time::Instant::now();
        conn.close_graceful().await;
        let elapsed = start.elapsed();
        assert!(elapsed >= Duration::from_millis(200), "waited for the deadline");
        assert!(elapsed < Duration::from_secs(2), "forced termination at the deadline");
        assert!(!conn.usable());
        server.stop();
    }

    /// R5: an idle connection expires without requiring new traffic.
    #[tokio::test]
    async fn idle_connection_expires_without_traffic() {
        if !std::path::Path::new("tests/certs/server.pem").exists() { return; } // skip without repo fixtures (published crate)
        let server = start_server().await;
        let opts = opts_with(&server, Duration::from_millis(100), None);
        let conn = Connection::connect(&opts).await.unwrap();
        assert!(conn.usable());
        tokio::time::sleep(Duration::from_millis(400)).await;
        assert!(!conn.usable(), "idle connection must expire without new traffic (R5)");
        server.stop();
    }

    /// X2: reconnect jitter stays within [d/2, d].
    #[test]
    fn jitter_stays_within_bounds() {
        let d = Duration::from_secs(1);
        for _ in 0..1000 {
            let j = jitter(d);
            assert!(j >= d / 2 && j <= d, "jitter out of bounds: {j:?}");
        }
        assert_eq!(jitter(Duration::ZERO), Duration::ZERO);
    }

    /// X1: a full acquisition queue returns Overload instead of growing.
    #[tokio::test]
    async fn queue_bound_returns_overload() {
        let gate = Arc::new(tokio::sync::Notify::new());
        let g = gate.clone();
        let connect: ConnectFn = Arc::new(move || {
            let g = g.clone();
            Box::pin(async move {
                g.notified().await;
                Err(Error::ConnectionTimeout(0))
            })
        });
        let pool = Arc::new(Pool::with_limits(connect, 1, Duration::ZERO, 1, None));
        let p = pool.clone();
        let h1 = tokio::spawn(async move { p.acquire().await }); // creator
        tokio::time::sleep(Duration::from_millis(50)).await;
        let p = pool.clone();
        let h2 = tokio::spawn(async move { p.acquire().await }); // waiter (queue full)
        tokio::time::sleep(Duration::from_millis(50)).await;
        assert!(matches!(pool.acquire().await.err().expect("expected error"), Error::Overload));
        h1.abort();
        h2.abort();
    }

    /// X1: an acquisition that waits past its deadline returns AcquireTimeout.
    #[tokio::test]
    async fn acquire_timeout_expires() {
        let connect: ConnectFn = Arc::new(|| {
            Box::pin(async {
                tokio::time::sleep(Duration::from_secs(3600)).await;
                Err(Error::ConnectionTimeout(0))
            })
        });
        let pool = Arc::new(Pool::with_limits(connect, 1, Duration::ZERO, 0, Some(Duration::from_millis(100))));
        let p = pool.clone();
        let h1 = tokio::spawn(async move { p.acquire().await }); // creator occupies the slot
        tokio::time::sleep(Duration::from_millis(50)).await;
        assert!(matches!(pool.acquire().await.err().expect("expected error"), Error::AcquireTimeout(_)));
        h1.abort();
    }

    /// F3: the running idle task must not abort a connection with an admitted
    /// (in-flight) request, even after the idle period elapses.
    #[tokio::test]
    async fn idle_task_does_not_abort_admitted_request() {
        if !std::path::Path::new("tests/certs/server.pem").exists() { return; } // skip without repo fixtures (published crate)
        let server = start_server().await;
        let opts = opts_with(&server, Duration::from_millis(100), None);
        let conn = Connection::connect(&opts).await.unwrap();
        conn.begin_fake_request(); // admitted reservation
        tokio::time::sleep(Duration::from_millis(350)).await; // idle task runs repeatedly
        assert!(conn.usable(), "admitted request must survive idle eviction (F3)");
        assert_eq!(conn.in_flight(), 1);
        conn.end_fake_request();
        server.stop();
    }

    /// F4: the acquisition deadline bounds a cold dial, not just queue time.
    #[tokio::test]
    async fn acquire_timeout_covers_cold_dial() {
        let connect: ConnectFn = Arc::new(|| {
            Box::pin(async {
                tokio::time::sleep(Duration::from_secs(3600)).await;
                Err(Error::ConnectionTimeout(0))
            })
        });
        let pool = Pool::with_limits(connect, 1, Duration::ZERO, 0, Some(Duration::from_millis(100)));
        let start = std::time::Instant::now();
        let err = pool.acquire().await.err().expect("expected error");
        assert!(matches!(err, Error::AcquireTimeout(_)));
        assert!(start.elapsed() < Duration::from_secs(2), "cold dial not bounded");
    }

    /// F3: once closing wins, no new request is admitted.
    #[tokio::test]
    async fn closing_connection_rejects_admission() {
        if !std::path::Path::new("tests/certs/server.pem").exists() { return; } // skip without repo fixtures (published crate)
        let server = start_server().await;
        let opts = opts_for(&server);
        let conn = Connection::connect(&opts).await.unwrap();
        conn.shutdown();
        let err = conn.request(std::collections::HashMap::new(), None).await.err().expect("expected error");
        assert!(matches!(err, Error::ConnectionNotUsable));
        server.stop();
    }

    /// F3: acquisition-time eviction preserves a connection with an admitted
    /// request even when it is past the idle threshold.
    #[tokio::test]
    async fn pool_eviction_preserves_admitted_request() {
        if !std::path::Path::new("tests/certs/server.pem").exists() { return; } // skip without repo fixtures (published crate)
        let server = start_server().await;
        let opts = opts_for(&server);
        let conn = Connection::connect(&opts).await.unwrap();
        conn.begin_fake_request(); // admitted reservation
        tokio::time::sleep(Duration::from_millis(5)).await;
        assert!(!conn.evict_if_idle(Duration::from_millis(1)), "admitted request preserved");
        assert!(conn.usable());
        conn.end_fake_request();
        server.stop();
    }

    /// X1: a connection at its client-side stream cap rejects new admission.
    #[tokio::test]
    async fn stream_cap_rejects_admission_when_full() {
        if !std::path::Path::new("tests/certs/server.pem").exists() { return; } // skip without repo fixtures (published crate)
        let server = start_server().await;
        let addr = server.addr();
        let opts = ConnectionOptions {
            host: addr.ip().to_string(),
            port: addr.port(),
            tls_config: Arc::new(tls_config),
            connection_timeout: None,
            token_provider: None,
            socket_factory: None,
            close_after_idle: Duration::ZERO,
            graceful_shutdown_timeout: None,
            max_response_body_bytes: 1 << 20,
            max_concurrent_streams: 1,
        };
        let conn = Connection::connect(&opts).await.unwrap();
        assert!(conn.has_stream_capacity());
        conn.begin_fake_request();
        assert!(!conn.has_stream_capacity());
        let err = conn.request(std::collections::HashMap::new(), None).await.err().expect("expected error");
        assert!(matches!(err, Error::StreamSaturated));
        conn.end_fake_request();
        server.stop();
    }

    /// F3: when eviction wins, a subsequent admission is rejected before
    /// submission.
    #[tokio::test]
    async fn pool_eviction_then_admission_rejects() {
        if !std::path::Path::new("tests/certs/server.pem").exists() { return; } // skip without repo fixtures (published crate)
        let server = start_server().await;
        let opts = opts_for(&server);
        let conn = Connection::connect(&opts).await.unwrap();
        tokio::time::sleep(Duration::from_millis(5)).await;
        assert!(conn.evict_if_idle(Duration::from_millis(1)), "idle connection evicted");
        let err = conn.request(std::collections::HashMap::new(), None).await.err().expect("expected error");
        assert!(matches!(err, Error::ConnectionNotUsable));
        server.stop();
    }

    fn opts_streams(server: &MockServer, streams: usize) -> Arc<ConnectionOptions> {
        let addr = server.addr();
        Arc::new(ConnectionOptions {
            host: addr.ip().to_string(),
            port: addr.port(),
            tls_config: Arc::new(tls_config),
            connection_timeout: None,
            token_provider: None,
            socket_factory: None,
            close_after_idle: Duration::ZERO,
            graceful_shutdown_timeout: None,
            max_response_body_bytes: 1 << 20,
            max_concurrent_streams: streams,
        })
    }

    fn pool_with_opts(opts: Arc<ConnectionOptions>, capacity: usize, max_queued: usize) -> Pool {
        let connect: ConnectFn = Arc::new(move || {
            let o = opts.clone();
            Box::pin(async move { Connection::connect(&o).await })
        });
        Pool::with_limits(connect, capacity, Duration::ZERO, max_queued, None)
    }

    /// B2: a saturated connection makes the next acquisition wait, then succeed
    /// when capacity is released — not fail or exhaust retries.
    #[tokio::test]
    async fn saturated_connection_waits_for_capacity() {
        if !std::path::Path::new("tests/certs/server.pem").exists() { return; } // skip without repo fixtures (published crate)
        let server = start_server().await;
        let pool = Arc::new(pool_with_opts(opts_streams(&server, 1), 1, 0));
        let conn = pool.acquire().await.unwrap();
        conn.begin_fake_request();
        let p = pool.clone();
        let waiter = tokio::spawn(async move { p.acquire().await });
        tokio::time::sleep(Duration::from_millis(50)).await;
        assert!(!waiter.is_finished(), "acquisition must wait while saturated");
        conn.end_fake_request();
        let got = tokio::time::timeout(Duration::from_secs(2), waiter)
            .await.unwrap().unwrap().unwrap();
        assert!(Arc::ptr_eq(&got, &conn));
        server.stop();
    }

    /// B2: the pool uses spare capacity on a second connection.
    #[tokio::test]
    async fn spare_capacity_on_second_connection() {
        if !std::path::Path::new("tests/certs/server.pem").exists() { return; } // skip without repo fixtures (published crate)
        let server = start_server().await;
        let pool = Arc::new(pool_with_opts(opts_streams(&server, 1), 2, 0));
        let c1 = pool.acquire().await.unwrap();
        c1.begin_fake_request();
        let c2 = pool.acquire().await.unwrap();
        c2.begin_fake_request();
        assert!(!Arc::ptr_eq(&c1, &c2));
        let p = pool.clone();
        let waiter = tokio::spawn(async move { p.acquire().await });
        tokio::time::sleep(Duration::from_millis(50)).await;
        assert!(!waiter.is_finished(), "both connections full; must wait");
        c1.end_fake_request();
        let got = tokio::time::timeout(Duration::from_secs(2), waiter)
            .await.unwrap().unwrap().unwrap();
        assert!(Arc::ptr_eq(&got, &c1));
        server.stop();
    }

    /// B2: an all-full pool with a bounded queue returns an explicit overload.
    #[tokio::test]
    async fn all_full_pool_overload() {
        if !std::path::Path::new("tests/certs/server.pem").exists() { return; } // skip without repo fixtures (published crate)
        let server = start_server().await;
        let pool = Arc::new(pool_with_opts(opts_streams(&server, 1), 1, 1));
        let conn = pool.acquire().await.unwrap();
        conn.begin_fake_request();
        let p = pool.clone();
        let waiter = tokio::spawn(async move { p.acquire().await });
        tokio::time::sleep(Duration::from_millis(50)).await;
        let err = pool.acquire().await.err().expect("expected overload");
        assert!(matches!(err, Error::Overload));
        conn.end_fake_request();
        let _ = tokio::time::timeout(Duration::from_secs(2), waiter)
            .await.unwrap().unwrap().unwrap();
        server.stop();
    }
}