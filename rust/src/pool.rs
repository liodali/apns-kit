//! A bounded pool of connections with exponential backoff.

use std::sync::Arc;
use std::time::Duration;

use tokio::sync::Mutex;

use crate::connection::{Connection, ConnectionOptions};
use crate::error::{Error, Result};

const MIN_CONNECT_DELAY: Duration = Duration::from_secs(1);
const MAX_CONNECT_DELAY: Duration = Duration::from_secs(60);

struct PoolState {
    connections: Vec<Arc<Connection>>,
    pending: usize,
    delay: Duration,
    closed: bool,
}

/// A bounded pool of connections. While below capacity, acquisitions open new
/// connections; once full, they spread over open connections (each multiplexes
/// many notifications). Failed attempts back off from 1s to 60s.
pub(crate) struct Pool {
    state: Mutex<PoolState>,
    opts: Arc<ConnectionOptions>,
    capacity: usize,
    close_after_idle: Duration,
}

impl Pool {
    pub fn new(opts: Arc<ConnectionOptions>, capacity: usize, close_after_idle: Duration) -> Pool {
        Pool {
            state: Mutex::new(PoolState { connections: Vec::new(), pending: 0, delay: Duration::ZERO, closed: false }),
            opts,
            capacity,
            close_after_idle,
        }
    }

    pub async fn acquire(&self) -> Result<Arc<Connection>> {
        let delay;
        {
            let mut state = self.state.lock().await;
            if state.closed {
                return Err(Error::PoolClosed);
            }
            // Evict dead and idle connections.
            let idle = self.close_after_idle;
            state.connections.retain(|c| {
                if !c.usable() {
                    return false;
                }
                if !idle.is_zero() && c.idle_for() > idle {
                    c.shutdown();
                    return false;
                }
                true
            });

            if let Some(c) = pick(&state.connections) {
                if state.connections.len() + state.pending >= self.capacity {
                    return Ok(c);
                }
            }
            if state.connections.len() + state.pending < self.capacity || state.connections.is_empty() {
                state.pending += 1;
                delay = state.delay;
            } else {
                // At capacity with usable connections: reuse the least busy.
                return Ok(pick(&state.connections).unwrap());
            }
        }

        if !delay.is_zero() {
            tokio::time::sleep(delay).await;
        }
        let result = Connection::connect(&self.opts).await;

        let mut state = self.state.lock().await;
        state.pending -= 1;
        match result {
            Ok(conn) => {
                state.delay = Duration::ZERO;
                if state.closed {
                    conn.shutdown();
                    return Err(Error::PoolClosed);
                }
                let conn = Arc::new(conn);
                state.connections.push(conn.clone());
                Ok(conn)
            }
            Err(e) => {
                if !state.closed {
                    state.delay = next_delay(delay);
                }
                Err(e)
            }
        }
    }

    pub async fn close(&self) {
        let mut state = self.state.lock().await;
        if state.closed {
            return;
        }
        state.closed = true;
        for conn in state.connections.drain(..) {
            conn.shutdown();
        }
    }
}

fn pick(connections: &[Arc<Connection>]) -> Option<Arc<Connection>> {
    connections
        .iter()
        .filter(|c| c.usable())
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
