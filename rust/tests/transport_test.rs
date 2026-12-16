//! Transport replay-safety tests (review findings F1/F2): a failure after the
//! server processed a request must surface an ambiguous outcome and must never
//! be replayed automatically; only failures proven unprocessed are retried.
//!
//! Uses a raw-frame HTTP/2 server so tests control exactly what happens after
//! a request is received: abrupt disconnects and GOAWAY with a chosen
//! last-stream-ID.

use std::net::SocketAddr;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::Arc;
use std::time::Duration;

use apns_kit::*;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::TcpListener;
use tokio_rustls::TlsAcceptor;

const BUNDLE_ID: &str = "com.example.app";

/// What the server does once it has fully received a request.
#[derive(Clone, Copy)]
enum Action {
    /// Drop the connection without replying (request was processed).
    DropConn,
    /// Send GOAWAY with this last-stream-ID, then drop the connection.
    GoAwayThenDrop(u32),
    /// Send GOAWAY covering the request's own stream, then drop.
    GoAwayCoveringThenDrop,
    /// Reply 201 with a channel ID.
    Respond201,
    /// Send 200 response headers, then drop before the body (incomplete reply).
    HeadersThenDrop,
}

struct RawServer {
    addr: SocketAddr,
    requests: Arc<AtomicUsize>,
    task: tokio::task::JoinHandle<()>,
}

impl RawServer {
    async fn start(action_for: impl Fn(usize) -> Action + Send + Sync + 'static) -> RawServer {
        let cert_pem = std::fs::read("tests/certs/server.pem").unwrap();
        let key_pem = std::fs::read("tests/certs/server.key").unwrap();
        let certs: Vec<_> = rustls_pemfile::certs(&mut std::io::Cursor::new(cert_pem))
            .collect::<std::result::Result<_, _>>().unwrap();
        let key = rustls_pemfile::private_key(&mut std::io::Cursor::new(key_pem)).unwrap().unwrap();
        #[allow(deprecated)]
        let provider = Arc::new(rustls::crypto::ring::default_provider());
        let mut config = rustls::ServerConfig::builder_with_provider(provider)
            .with_safe_default_protocol_versions()
            .unwrap()
            .with_no_client_auth()
            .with_single_cert(certs, key).unwrap();
        config.alpn_protocols = vec![b"h2".to_vec()];
        let acceptor = TlsAcceptor::from(Arc::new(config));

        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        let requests = Arc::new(AtomicUsize::new(0));
        let counter = requests.clone();
        let action_for = Arc::new(action_for);

        let task = tokio::spawn(async move {
            let mut conn_idx = 0usize;
            loop {
                let Ok((tcp, _)) = listener.accept().await else { break };
                let acceptor = acceptor.clone();
                let counter = counter.clone();
                let action_for = action_for.clone();
                let idx = conn_idx;
                conn_idx += 1;
                tokio::spawn(async move {
                    let Ok(mut tls) = acceptor.accept(tcp).await else { return };
                    // Client connection preface.
                    let mut preface = [0u8; 24];
                    if tls.read_exact(&mut preface).await.is_err() { return }
                    // Empty SETTINGS.
                    if tls.write_all(&frame(4, 0, 0, &[])).await.is_err() { return }
                    loop {
                        let Some((typ, flags, stream_id, _payload)) = read_frame(&mut tls).await else { return };
                        // SETTINGS -> ACK.
                        if typ == 4 && flags & 0x1 == 0 {
                            if tls.write_all(&frame(4, 1, 0, &[])).await.is_err() { return }
                            continue;
                        }
                        // HEADERS or DATA with END_STREAM: request fully received.
                        if (typ == 1 || typ == 0) && flags & 0x1 != 0 {
                            counter.fetch_add(1, Ordering::SeqCst);
                            match action_for(idx) {
                                Action::DropConn => return,
                                Action::GoAwayThenDrop(last) => {
                                    let _ = tls.write_all(&go_away(last)).await;
                                    return;
                                }
                                Action::GoAwayCoveringThenDrop => {
                                    let _ = tls.write_all(&go_away(stream_id)).await;
                                    return;
                                }
                                Action::Respond201 => {
                                    let headers = hpack_headers(&[
                                        (":status", "201"),
                                        ("apns-channel-id", "channel-123"),
                                        ("apns-request-id", "123e4567-e89b-12d3-a456-4266554400a0"),
                                    ]);
                                    // END_HEADERS | END_STREAM.
                                    let _ = tls.write_all(&frame(1, 0x5, stream_id, &headers)).await;
                                }
                                Action::HeadersThenDrop => {
                                    let headers = hpack_headers(&[(":status", "200")]);
                                    // END_HEADERS only; no body, no END_STREAM.
                                    let _ = tls.write_all(&frame(1, 0x4, stream_id, &headers)).await;
                                    return;
                                }
                            }
                        }
                    }
                });
            }
        });

        RawServer { addr, requests, task }
    }

    fn opts(&self) -> ClientOptions {
        let ca = std::fs::read("tests/certs/ca.pem").unwrap();
        let key = SigningKey::load_pkcs8_file("tests/certs/AuthKey_TESTKEY123.p8", "TEAMID1234", "TESTKEY123").unwrap();
        ClientOptions {
            host: self.addr.ip().to_string(),
            port: Some(self.addr.port()),
            signing_key: Some(key),
            trusted_server_certificates: vec![ca],
            close_after_idle: Some(Duration::ZERO),
            ..Default::default()
        }
    }

    fn stop(self) {
        self.task.abort();
    }
}

/// Builds an HTTP/2 frame: 3-byte length, type, flags, 4-byte stream ID.
fn frame(typ: u8, flags: u8, stream_id: u32, payload: &[u8]) -> Vec<u8> {
    let len = payload.len();
    let mut out = vec![(len >> 16) as u8, (len >> 8) as u8, len as u8, typ, flags];
    out.extend_from_slice(&stream_id.to_be_bytes());
    out.extend_from_slice(payload);
    out
}

fn go_away(last_stream_id: u32) -> Vec<u8> {
    let mut payload = Vec::new();
    payload.extend_from_slice(&(last_stream_id & 0x7fff_ffff).to_be_bytes());
    payload.extend_from_slice(&0u32.to_be_bytes()); // NO_ERROR
    frame(7, 0, 0, &payload)
}

/// Minimal HPACK: literal header field without indexing, no Huffman coding.
/// All names/values here are shorter than 127 bytes, so lengths are one byte.
fn hpack_headers(headers: &[(&str, &str)]) -> Vec<u8> {
    let mut out = Vec::new();
    for (name, value) in headers {
        out.push(0x00);
        out.push(name.len() as u8);
        out.extend_from_slice(name.as_bytes());
        out.push(value.len() as u8);
        out.extend_from_slice(value.as_bytes());
    }
    out
}

async fn read_frame(tls: &mut tokio_rustls::server::TlsStream<tokio::net::TcpStream>) -> Option<(u8, u8, u32, Vec<u8>)> {
    let mut head = [0u8; 9];
    tls.read_exact(&mut head).await.ok()?;
    let len = ((head[0] as usize) << 16) | ((head[1] as usize) << 8) | head[2] as usize;
    let typ = head[3];
    let flags = head[4];
    let stream_id = u32::from_be_bytes([head[5], head[6], head[7], head[8]]) & 0x7fff_ffff;
    let mut payload = vec![0u8; len];
    tls.read_exact(&mut payload).await.ok()?;
    Some((typ, flags, stream_id, payload))
}

/// F2: the server processes a channel creation, then disconnects before
/// replying. The client must report an ambiguous outcome and must NOT submit a
/// second creation request.
#[tokio::test]
async fn disconnect_after_processing_is_not_replayed() {
    let server = RawServer::start(|_| Action::DropConn).await;
    let cm = ChannelManagementClient::new(server.opts()).unwrap();

    let err = cm.create_channel(BUNDLE_ID, MessageStoragePolicy::NoMessageStored, None).await.unwrap_err();
    assert!(matches!(err, Error::DeliveryUnknown), "expected DeliveryUnknown, got {err:?}");

    tokio::time::sleep(Duration::from_millis(300)).await;
    assert_eq!(server.requests.load(Ordering::SeqCst), 1, "creation was replayed");
    cm.close().await;
    server.stop();
}

/// F2: GOAWAY whose last-stream-ID is below the request's stream ID proves the
/// request was not processed; the client retries it on a new connection.
#[tokio::test]
async fn go_away_unprocessed_stream_is_retried() {
    let server = RawServer::start(|idx| {
        if idx == 0 { Action::GoAwayThenDrop(0) } else { Action::Respond201 }
    }).await;
    let cm = ChannelManagementClient::new(server.opts()).unwrap();

    let created = cm.create_channel(BUNDLE_ID, MessageStoragePolicy::NoMessageStored, None).await.unwrap();
    assert_eq!(created.channel_id, "channel-123");
    assert_eq!(server.requests.load(Ordering::SeqCst), 2, "expected original + one retry");
    cm.close().await;
    server.stop();
}

/// F2: GOAWAY whose last-stream-ID covers the request does NOT prove it was
/// unprocessed; a subsequent disconnect is an ambiguous outcome, not a retry.
#[tokio::test]
async fn go_away_covering_stream_is_ambiguous() {
    let server = RawServer::start(|_| Action::GoAwayCoveringThenDrop).await;
    let cm = ChannelManagementClient::new(server.opts()).unwrap();

    let err = cm.create_channel(BUNDLE_ID, MessageStoragePolicy::NoMessageStored, None).await.unwrap_err();
    assert!(matches!(err, Error::DeliveryUnknown), "expected DeliveryUnknown, got {err:?}");

    tokio::time::sleep(Duration::from_millis(300)).await;
    assert_eq!(server.requests.load(Ordering::SeqCst), 1, "ambiguous creation was replayed");
    cm.close().await;
    server.stop();
}

/// X5: the server sends response headers then disconnects before the body. The
/// request was processed; the client must report an incomplete reply and must
/// NOT replay it.
#[tokio::test]
async fn disconnect_after_headers_is_incomplete_not_replayed() {
    let server = RawServer::start(|_| Action::HeadersThenDrop).await;
    let client = Client::new(server.opts()).unwrap();
    let result = client.send_notification(&Notification {
        token: "a".repeat(64), topic: "com.example.app".into(),
        push_type: Some(PushType::Alert),
        payload: PayloadBuilder::new().alert_body("hi").build(),
        ..Default::default()
    }).await;
    let err = result.unwrap_err();
    assert!(matches!(err, Error::StreamClosed), "expected StreamClosed, got {err:?}");
    tokio::time::sleep(Duration::from_millis(300)).await;
    assert_eq!(server.requests.load(Ordering::SeqCst), 1, "request was replayed");
    client.close().await;
    server.stop();
}
