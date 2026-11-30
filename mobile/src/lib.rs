//! iroh transport for the iOS app, exported to Swift with uniffi.
//!
//! The surface is deliberately small: a client that opens protocol streams to
//! a paired Mac, and a stream that yields raw JSON frames. The protocol types
//! themselves live in Swift (Codable), so this layer never changes when the
//! protocol grows.

use std::collections::HashMap;
use std::sync::{Arc, LazyLock};
use std::time::Duration;

use aeon_proto::{ALPN, FrameReader};
use iroh::endpoint::{Connection, RecvStream, SendStream, presets};
use iroh::{Endpoint, EndpointId, SecretKey};
use tokio::runtime::Runtime;
use tokio::sync::{Mutex, OnceCell, watch};

uniffi::setup_scaffolding!();

const CONNECT_TIMEOUT: Duration = Duration::from_secs(20);

/// iroh needs a tokio runtime; Swift's executor is not one.
static RT: LazyLock<Runtime> = LazyLock::new(|| {
    tokio::runtime::Builder::new_multi_thread()
        .worker_threads(2)
        .thread_name("aeon")
        .enable_all()
        .build()
        .expect("tokio runtime")
});

/// Runs `fut` on the crate's runtime and awaits it from any executor.
async fn on_rt<T: Send + 'static>(
    fut: impl Future<Output = Result<T, CoreError>> + Send + 'static,
) -> Result<T, CoreError> {
    RT.spawn(fut).await.map_err(|e| CoreError::Failed(format!("task failed: {e}")))?
}

#[derive(Debug, thiserror::Error, uniffi::Error)]
#[uniffi(flat_error)]
pub enum CoreError {
    #[error("{0}")]
    Failed(String),
}

impl From<anyhow::Error> for CoreError {
    fn from(e: anyhow::Error) -> Self {
        CoreError::Failed(format!("{e:#}"))
    }
}

fn fail(e: impl std::fmt::Display) -> CoreError {
    CoreError::Failed(e.to_string())
}

#[derive(uniffi::Object)]
pub struct RemoteClient {
    key: SecretKey,
    endpoint: OnceCell<Endpoint>,
    /// A slot per Mac, each locked on its own: a Mac that doesn't answer holds up only its own
    /// requests while it is dialed, not every other Mac's.
    connections: std::sync::Mutex<HashMap<EndpointId, Arc<Mutex<Option<Connection>>>>>,
}

#[uniffi::export]
impl RemoteClient {
    /// `secret_key_hex`: the phone's identity from the Keychain, or `None` to make a new one.
    #[uniffi::constructor]
    pub fn new(secret_key_hex: Option<String>) -> Result<Arc<Self>, CoreError> {
        let key = match secret_key_hex {
            Some(hex) => {
                let bytes = data_encoding::HEXLOWER.decode(hex.trim().as_bytes()).map_err(fail)?;
                let bytes: [u8; 32] = bytes.try_into().map_err(|_| fail("secret key must be 32 bytes"))?;
                SecretKey::from_bytes(&bytes)
            }
            None => SecretKey::generate(),
        };
        Ok(Arc::new(Self { key, endpoint: OnceCell::new(), connections: Default::default() }))
    }

    pub fn secret_key_hex(&self) -> String {
        data_encoding::HEXLOWER.encode(&self.key.to_bytes())
    }

    pub fn endpoint_id(&self) -> String {
        self.key.public().to_string()
    }

    /// Opens a protocol stream to the Mac and sends `request_json` as its first frame.
    pub async fn open(self: Arc<Self>, host_id: String, request_json: String) -> Result<Arc<RemoteStream>, CoreError> {
        on_rt(async move {
            let host: EndpointId = host_id.parse().map_err(|_| fail("invalid host id"))?;
            let (mut send, recv) = self.open_bi(host).await?;
            // Two writes rather than a copy of a request that may be an upload of megabytes.
            send.write_all(request_json.as_bytes()).await.map_err(fail)?;
            send.write_all(b"\n").await.map_err(fail)?;
            Ok(RemoteStream::new(send, recv))
        })
        .await
    }

    /// Forgets cached connections. Call when the app returns to the
    /// foreground: connections from before a suspension are usually dead.
    pub async fn reset_connections(self: Arc<Self>) {
        let _ = on_rt(async move {
            let slots: Vec<_> = self.connections.lock().unwrap().drain().map(|(_, slot)| slot).collect();
            for slot in slots {
                if let Some(conn) = slot.lock().await.take() {
                    conn.close(0u32.into(), b"reset");
                }
            }
            Ok(())
        })
        .await;
    }

    /// Tell iroh the network changed (Wi-Fi ↔ cellular) so it re-probes paths.
    pub async fn network_changed(self: Arc<Self>) {
        let _ = on_rt(async move {
            if let Some(ep) = self.endpoint.get() {
                ep.network_change().await;
            }
            Ok(())
        })
        .await;
    }
}

impl RemoteClient {
    async fn endpoint(&self) -> Result<&Endpoint, CoreError> {
        self.endpoint
            .get_or_try_init(|| async {
                let builder = Endpoint::builder(presets::N0).secret_key(self.key.clone());
                // A daemon on this Mac or its network is found by its mDNS answers, without the
                // internet; this end only listens, as nobody dials the Mac app.
                #[cfg(target_os = "macos")]
                let builder =
                    builder.address_lookup(iroh_mdns_address_lookup::MdnsAddressLookup::builder().advertise(false));
                builder.bind().await.map_err(fail)
            })
            .await
    }

    async fn connection(&self, host: EndpointId) -> Result<Connection, CoreError> {
        let slot = self.connections.lock().unwrap().entry(host).or_default().clone();
        let mut conn_slot = slot.lock().await;
        if let Some(conn) = conn_slot.as_ref()
            && conn.close_reason().is_none()
        {
            return Ok(conn.clone());
        }
        let endpoint = self.endpoint().await?;
        let conn = tokio::time::timeout(CONNECT_TIMEOUT, endpoint.connect(host, ALPN))
            .await
            .map_err(|_| fail("the Mac did not answer (is aeond running?)"))?
            .map_err(|e| CoreError::Failed(format!("could not connect: {e}")))?;
        *conn_slot = Some(conn.clone());
        Ok(conn)
    }

    async fn open_bi(&self, host: EndpointId) -> Result<(SendStream, RecvStream), CoreError> {
        let conn = self.connection(host).await?;
        match conn.open_bi().await {
            Ok(pair) => Ok(pair),
            Err(_) => {
                // The cached connection died; drop it and dial again once.
                let slot = self.connections.lock().unwrap().get(&host).cloned();
                if let Some(slot) = slot {
                    slot.lock().await.take();
                }
                let conn = self.connection(host).await?;
                conn.open_bi().await.map_err(fail)
            }
        }
    }
}

/// One request/response stream. Frames are raw JSON text.
#[derive(uniffi::Object)]
pub struct RemoteStream {
    send: Mutex<Option<SendStream>>,
    recv: Mutex<FrameReader<RecvStream>>,
    cancel: watch::Sender<bool>,
}

impl RemoteStream {
    fn new(send: SendStream, recv: RecvStream) -> Arc<Self> {
        Arc::new(Self {
            send: Mutex::new(Some(send)),
            recv: Mutex::new(FrameReader::new(recv)),
            cancel: watch::channel(false).0,
        })
    }
}

#[uniffi::export]
impl RemoteStream {
    /// The next frame, or `None` when the Mac closed the stream or it was cancelled.
    pub async fn next(self: Arc<Self>) -> Result<Option<String>, CoreError> {
        on_rt(async move {
            let mut cancelled = self.cancel.subscribe();
            if *cancelled.borrow() {
                return Ok(None);
            }
            let mut recv = self.recv.lock().await;
            tokio::select! {
                frame = recv.next_raw() => frame.map_err(CoreError::from),
                _ = cancelled.changed() => Ok(None),
            }
        })
        .await
    }

    /// Sends one more frame (`RunInput` on a run stream).
    pub async fn send(self: Arc<Self>, json: String) -> Result<(), CoreError> {
        on_rt(async move {
            let mut guard = self.send.lock().await;
            let send = guard.as_mut().ok_or_else(|| fail("stream already finished"))?;
            let mut frame = json.into_bytes();
            frame.push(b'\n');
            send.write_all(&frame).await.map_err(fail)
        })
        .await
    }

    /// Closes our side: the Mac stops a subscription, or lets a run finish its turn.
    pub async fn finish(self: Arc<Self>) -> Result<(), CoreError> {
        on_rt(async move {
            if let Some(mut send) = self.send.lock().await.take() {
                send.finish().map_err(fail)?;
            }
            Ok(())
        })
        .await
    }

    /// Stops waiting for frames and closes our side. Safe to call from anywhere.
    pub fn cancel(self: Arc<Self>) {
        self.cancel.send_replace(true);
        RT.spawn(async move {
            if let Some(mut send) = self.send.lock().await.take() {
                let _ = send.finish();
            }
        });
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn key_roundtrip() {
        let a = RemoteClient::new(None).unwrap();
        let b = RemoteClient::new(Some(a.secret_key_hex())).unwrap();
        assert_eq!(a.endpoint_id(), b.endpoint_id());
        assert!(RemoteClient::new(Some("zz".into())).is_err());
    }
}
