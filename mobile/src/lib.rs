//! iroh transport for the iOS app, exported to Swift with uniffi.
//!
//! The surface is deliberately small: a client that opens protocol streams to
//! a paired Mac, and a stream that yields raw JSON frames. The protocol types
//! themselves live in Swift (Codable), so this layer never changes when the
//! protocol grows.

use std::collections::HashMap;
use std::sync::{Arc, LazyLock, Weak};
use std::time::Duration;

use aeon_proto::{ALPN, FrameReader};
use iroh::endpoint::{Builder, Connection, RecvStream, SendStream, presets};
use iroh::{Endpoint, EndpointId, SecretKey};
use tokio::runtime::Runtime;
use tokio::sync::{Mutex, watch};
use tokio::time::MissedTickBehavior;

uniffi::setup_scaffolding!();

const CONNECT_TIMEOUT: Duration = Duration::from_secs(20);

/// A process that didn't run for this long slept: iOS suspended the app in the background, or the
/// computer was asleep. iroh sends a connection's heartbeat every 5 seconds, and the Mac closes a
/// direct path it hears nothing on for 15: a shorter pause leaves a connection as it was.
const NAP: Duration = Duration::from_secs(5);

/// The Mac closes a connection it hears nothing on for this long: QUIC's idle timeout, as iroh
/// sets it. A router forgets a silent UDP mapping in about as long, so by then what an endpoint
/// knew of the network is from before the sleep too.
const GONE: Duration = Duration::from_secs(30);

/// How often the client notes that the process runs.
const BEAT: Duration = Duration::from_secs(1);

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
    /// Makes the builder of an endpoint: the apps' finds and reaches the computers through n0's
    /// relays, a test's asks no network.
    builder: Box<dyn Fn() -> Builder + Send + Sync>,
    /// The endpoint the computers are dialed from, with how many sleeps the client had noticed
    /// when it was bound. Held while one is bound.
    endpoint: Mutex<Option<(u64, Endpoint)>>,
    /// What is kept of each Mac, each on its own: a Mac that doesn't answer holds up only its own
    /// requests while it is dialed, not every other Mac's.
    hosts: std::sync::Mutex<HashMap<EndpointId, Arc<Host>>>,
    /// Held while a sleep's connections are dropped, so that no request takes one of them
    /// meanwhile.
    awake: std::sync::Mutex<Awake>,
    /// How many times the process has slept, as far as the client noticed.
    sleeps: watch::Sender<u64>,
}

/// When the process last ran, by [`now`].
struct Awake {
    seen: Duration,
    /// The connections dialed before this many sleeps are dropped.
    dropped: u64,
    /// An endpoint bound before this many sleeps is stale: a new one takes its place.
    stale: u64,
}

impl Awake {
    /// How long the process didn't run until `now`, when that was a sleep.
    fn slept(&mut self, now: Duration) -> Option<Duration> {
        let gap = Some(now.saturating_sub(self.seen)).filter(|gap| *gap >= NAP);
        self.seen = now;
        gap
    }
}

/// The time on a clock that goes on while the process and the computer sleep, and that nobody
/// sets: the wall clock jumps when it is corrected, and a jump forward would pass for a sleep.
/// Rust's `Instant` stands still on Apple's systems while the computer sleeps.
fn now() -> Duration {
    #[cfg(any(target_os = "linux", target_os = "android"))]
    let clock = rustix::time::ClockId::Boottime;
    #[cfg(not(any(target_os = "linux", target_os = "android")))]
    let clock = rustix::time::ClockId::Monotonic;
    let time = rustix::time::clock_gettime(clock);
    Duration::new(time.tv_sec as u64, time.tv_nsec as u32)
}

/// What the client keeps of a Mac.
#[derive(Default)]
struct Host {
    /// The connection the Mac's requests share, and how many sleeps the client had noticed when
    /// its dial began.
    conn: std::sync::Mutex<Option<(u64, Connection)>>,
    /// Held while the Mac is dialed: the requests that come meanwhile wait for that connection
    /// rather than dial their own.
    dialing: Mutex<()>,
}

impl Host {
    /// The connection, while it is open.
    fn connection(&self) -> Option<Connection> {
        let conn = self.conn.lock().unwrap();
        conn.as_ref().map(|(_, conn)| conn).filter(|conn| conn.close_reason().is_none()).cloned()
    }

    /// Closes the connection if it was dialed before the process had slept `sleeps` times.
    fn drop_dialed_before(&self, sleeps: u64) {
        let mut conn = self.conn.lock().unwrap();
        if conn.as_ref().is_some_and(|(dialed, _)| *dialed < sleeps)
            && let Some((_, conn)) = conn.take()
        {
            conn.close(0u32.into(), b"reset");
        }
    }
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
        Ok(Self::start(key, || {
            let builder = Endpoint::builder(presets::N0);
            // A daemon on this Mac or its network is found by its mDNS answers, without the
            // internet; this end only listens, as nobody dials the Mac app.
            #[cfg(target_os = "macos")]
            let builder =
                builder.address_lookup(iroh_mdns_address_lookup::MdnsAddressLookup::builder().advertise(false));
            builder
        }))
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

    /// Drops the connections dialed before the process last slept; one dialed since stays. Call
    /// when the app returns to the foreground or the computer wakes. The client notices a sleep
    /// by itself before it takes a connection for a request, so the call may come at any time,
    /// before the requests that follow the sleep or after them.
    pub async fn reset_connections(self: Arc<Self>) {
        let _ = on_rt(async move {
            self.wake(true);
            Ok(())
        })
        .await;
    }

    /// Tell iroh the network changed (Wi-Fi ↔ cellular) so it re-probes paths.
    pub async fn network_changed(self: Arc<Self>) {
        let _ = on_rt(async move {
            // Not an endpoint from before a long sleep: the next request leaves it for a new one,
            // which looks at the network as it starts.
            self.wake(false);
            let stale = self.awake.lock().unwrap().stale;
            let endpoint = self.endpoint.lock().await.as_ref().filter(|(bound, _)| *bound >= stale).cloned();
            if let Some((_, endpoint)) = endpoint {
                endpoint.network_change().await;
            }
            Ok(())
        })
        .await;
    }
}

impl RemoteClient {
    /// A client with the phone's `key`, whose endpoints `builder` makes.
    fn start(key: SecretKey, builder: impl Fn() -> Builder + Send + Sync + 'static) -> Arc<Self> {
        let client = Arc::new(Self {
            key,
            builder: Box::new(builder),
            endpoint: Mutex::new(None),
            hosts: Default::default(),
            awake: std::sync::Mutex::new(Awake { seen: now(), dropped: 0, stale: 0 }),
            sleeps: watch::channel(0).0,
        });
        RT.spawn(note_running(Arc::downgrade(&client)));
        client
    }

    /// The endpoint to dial from: a new one after a sleep of [`GONE`] or longer, as after a
    /// launch. iroh doesn't notice that an iPhone slept, and its timers stood still meanwhile:
    /// back, it goes on with the sockets and its own addresses from before, and looks at the
    /// network again only when the timer it left runs out, up to half a minute later. Until then
    /// a Mac behind a router can't be reached directly, and everything goes through the relay,
    /// which passes a hundred kilobytes a second at best.
    async fn endpoint(&self) -> Result<Endpoint, CoreError> {
        let mut current = self.endpoint.lock().await;
        loop {
            let stale = self.awake.lock().unwrap().stale;
            if let Some((_, endpoint)) = current.as_ref().filter(|(bound, _)| *bound >= stale) {
                return Ok(endpoint.clone());
            }
            // Dropped rather than closed, which ends it at once. Closing waits for the computers
            // to acknowledge its farewells, seconds when they gave up on it long ago, and of two
            // endpoints with the phone's key the relay gives what is sent to the phone to the one
            // that connected last: the old one, still saying goodbye, could take the new one's
            // answers.
            *current = None;
            let bound = *self.sleeps.borrow();
            *current = Some((bound, (self.builder)().secret_key(self.key.clone()).bind().await.map_err(fail)?));
        }
    }

    /// Notices a sleep of the process and drops the connections dialed before one, and after a
    /// long one the endpoint they were dialed from. The Mac gives up on a connection it hears
    /// nothing on, while here it stays open until QUIC's own timers run out: a request written
    /// into it meanwhile is lost. `woke`: the app says the process slept.
    ///
    /// An iPhone's process stops only when it sleeps, so there the connections go as soon as the
    /// gap shows. A Mac also runs a hidden app's timers late (App Nap) with nothing wrong with its
    /// connections: there they go when the app says it woke, or after a gap the Mac at the other
    /// end doesn't wait out.
    fn wake(&self, woke: bool) {
        let mut awake = self.awake.lock().unwrap();
        let slept = awake.slept(now());
        if slept.is_some() {
            self.sleeps.send_modify(|sleeps| *sleeps += 1);
        }
        let sleeps = *self.sleeps.borrow();
        if slept.is_some_and(|gap| gap >= GONE) {
            awake.stale = sleeps;
        }
        if !woke && !slept.is_some_and(|gap| cfg!(not(target_os = "macos")) || gap >= GONE) {
            return;
        }
        awake.dropped = sleeps;
        for host in self.hosts.lock().unwrap().values() {
            host.drop_dialed_before(sleeps);
        }
    }

    /// Keeps a connection whose dial began after `dialed` sleeps for the Mac's requests, unless
    /// the connections from before a later sleep are dropped by now.
    fn keep(&self, host: &Host, dialed: u64, conn: &Connection) -> bool {
        let awake = self.awake.lock().unwrap();
        let fresh = dialed >= awake.dropped;
        if fresh {
            *host.conn.lock().unwrap() = Some((dialed, conn.clone()));
        }
        fresh
    }

    async fn connection(&self, host_id: EndpointId) -> Result<Connection, CoreError> {
        self.wake(false);
        let host = self.hosts.lock().unwrap().entry(host_id).or_default().clone();
        if let Some(conn) = host.connection() {
            return Ok(conn);
        }
        let _dialing = host.dialing.lock().await;
        // A request ahead of this one has dialed.
        if let Some(conn) = host.connection() {
            return Ok(conn);
        }
        let mut sleeps = self.sleeps.subscribe();
        loop {
            let dialed = *sleeps.borrow_and_update();
            let endpoint = self.endpoint().await?;
            let dial = tokio::time::timeout(CONNECT_TIMEOUT, endpoint.connect(host_id, ALPN));
            tokio::pin!(dial);
            let conn = loop {
                tokio::select! {
                    conn = &mut dial => break Some(conn),
                    // A sleep in the middle of the dial that dropped the connections: QUIC's next
                    // try may be seconds away by now, and a new dial sends at once. A pause that
                    // dropped nothing leaves the dial and its time to answer as they are.
                    Ok(()) = sleeps.changed() => {
                        if self.awake.lock().unwrap().dropped > dialed {
                            break None;
                        }
                    }
                }
            };
            let Some(conn) = conn else { continue };
            let conn = conn
                .map_err(|_| fail("the Mac did not answer (is aeond running?)"))?
                .map_err(|e| CoreError::Failed(format!("could not connect: {e}")))?;
            if self.keep(&host, dialed, &conn) {
                return Ok(conn);
            }
            conn.close(0u32.into(), b"reset");
        }
    }

    async fn open_bi(&self, host: EndpointId) -> Result<(SendStream, RecvStream), CoreError> {
        let conn = self.connection(host).await?;
        match conn.open_bi().await {
            Ok(pair) => Ok(pair),
            // The connection closed since it was taken: dial again once.
            Err(_) => self.connection(host).await?.open_bi().await.map_err(fail),
        }
    }
}

/// Notes every second that the process runs, so that a sleep shows as a gap, for as long as the
/// client lives.
async fn note_running(client: Weak<RemoteClient>) {
    let mut beat = tokio::time::interval(BEAT);
    // After a sleep one beat is due, not one for every second slept.
    beat.set_missed_tick_behavior(MissedTickBehavior::Delay);
    loop {
        beat.tick().await;
        let Some(client) = client.upgrade() else { return };
        client.wake(false);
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
    use iroh::EndpointAddr;
    use iroh::address_lookup::MemoryLookup;

    use super::*;

    /// A stand-in for the Mac: it answers every request with the number of the connection the
    /// request came on, the first being 0.
    struct Mac {
        endpoint: Endpoint,
        connections: Arc<std::sync::Mutex<Vec<Connection>>>,
    }

    impl Mac {
        async fn start() -> Self {
            let endpoint = Endpoint::builder(presets::Minimal).alpns(vec![ALPN.to_vec()]).bind().await.unwrap();
            let connections = Arc::new(std::sync::Mutex::new(Vec::new()));
            tokio::spawn(Self::serve(endpoint.clone(), connections.clone()));
            Self { endpoint, connections }
        }

        async fn serve(endpoint: Endpoint, connections: Arc<std::sync::Mutex<Vec<Connection>>>) {
            while let Some(incoming) = endpoint.accept().await {
                let Ok(conn) = incoming.await else { continue };
                let number = {
                    let mut connections = connections.lock().unwrap();
                    connections.push(conn.clone());
                    connections.len() - 1
                };
                tokio::spawn(async move {
                    while let Ok((mut send, recv)) = conn.accept_bi().await {
                        if FrameReader::new(recv).next_raw().await.is_ok() {
                            let _ = send.write_all(format!("{number}\n").as_bytes()).await;
                            let _ = send.finish();
                        }
                    }
                });
            }
        }
    }

    /// A client that knows where the computers at `addrs` are without asking the network.
    fn client_knowing(addrs: impl IntoIterator<Item = EndpointAddr>) -> Arc<RemoteClient> {
        let lookup = MemoryLookup::from_endpoint_info(addrs);
        RemoteClient::start(SecretKey::generate(), move || {
            Endpoint::builder(presets::Minimal).address_lookup(lookup.clone())
        })
    }

    /// The sockets of the endpoint the client dials from now.
    async fn sockets(client: &Arc<RemoteClient>) -> Vec<std::net::SocketAddr> {
        let client = client.clone();
        on_rt(async move { Ok(client.endpoint().await?.bound_sockets()) }).await.unwrap()
    }

    /// The number of the Mac's connection a request of the client's goes on.
    async fn ask(client: &Arc<RemoteClient>, mac: &Mac) -> usize {
        let stream = client.clone().open(mac.endpoint.id().to_string(), "{}".into()).await.unwrap();
        stream.next().await.unwrap().unwrap().trim().parse().unwrap()
    }

    /// Has the client find that the process didn't run for `gap` until now.
    fn sleep(client: &RemoteClient, gap: Duration) {
        client.awake.lock().unwrap().seen = now().saturating_sub(gap);
    }

    /// A computer that never answers: its address is a socket nobody reads.
    fn silent() -> (EndpointAddr, std::net::UdpSocket) {
        let socket = std::net::UdpSocket::bind("127.0.0.1:0").unwrap();
        let addr = EndpointAddr::new(SecretKey::generate().public()).with_ip_addr(socket.local_addr().unwrap());
        (addr, socket)
    }

    #[test]
    fn key_roundtrip() {
        let a = RemoteClient::new(None).unwrap();
        let b = RemoteClient::new(Some(a.secret_key_hex())).unwrap();
        assert_eq!(a.endpoint_id(), b.endpoint_id());
        assert!(RemoteClient::new(Some("zz".into())).is_err());
    }

    #[test]
    fn a_gap_in_the_running_is_a_sleep() {
        let start = now();
        let mut awake = Awake { seen: start, dropped: 0, stale: 0 };
        assert_eq!(awake.slept(start + BEAT), None);
        assert_eq!(awake.slept(start + BEAT + NAP), Some(NAP));
        // Noticed once.
        assert_eq!(awake.slept(start + BEAT + NAP), None);
    }

    #[tokio::test]
    async fn requests_share_a_connection() {
        let mac = Mac::start().await;
        let client = client_knowing([mac.endpoint.addr()]);
        // Two at once wait for one dial, and a later one finds the connection.
        assert_eq!(tokio::join!(ask(&client, &mac), ask(&client, &mac)), (0, 0));
        assert_eq!(ask(&client, &mac).await, 0);
    }

    #[tokio::test]
    async fn a_long_sleep_starts_the_endpoint_over() {
        let mac = Mac::start().await;
        let client = client_knowing([mac.endpoint.addr()]);
        assert_eq!(ask(&client, &mac).await, 0);
        let before = sockets(&client).await;
        // A nap leaves what the endpoint knows of the network as good as it was.
        sleep(&client, NAP);
        client.clone().reset_connections().await;
        assert_eq!(ask(&client, &mac).await, 1);
        assert_eq!(sockets(&client).await, before);
        sleep(&client, GONE);
        assert_eq!(ask(&client, &mac).await, 2);
        assert_ne!(sockets(&client).await, before);
    }

    #[tokio::test]
    async fn a_connection_dialed_since_the_sleep_stays() {
        let mac = Mac::start().await;
        let client = client_knowing([mac.endpoint.addr()]);
        assert_eq!(ask(&client, &mac).await, 0);
        sleep(&client, GONE);
        assert_eq!(ask(&client, &mac).await, 1);
        // The app says it woke only after its first request since: that request's connection is
        // not one from before the sleep.
        client.clone().reset_connections().await;
        assert_eq!(ask(&client, &mac).await, 1);
    }

    #[tokio::test]
    async fn a_pause_the_mac_waits_out_is_a_sleep_once_the_app_says_so() {
        let mac = Mac::start().await;
        let client = client_knowing([mac.endpoint.addr()]);
        assert_eq!(ask(&client, &mac).await, 0);
        sleep(&client, NAP);
        // Only a Mac's process pauses without sleeping.
        assert_eq!(ask(&client, &mac).await, if cfg!(target_os = "macos") { 0 } else { 1 });
        client.clone().reset_connections().await;
        assert_eq!(ask(&client, &mac).await, 1);
        // The Mac is told, rather than left to wait the old connection out.
        let old = mac.connections.lock().unwrap()[0].clone();
        assert!(tokio::time::timeout(GONE / 2, old.closed()).await.is_ok());
    }

    #[tokio::test]
    async fn a_sleep_in_the_middle_of_a_dial_starts_it_over() {
        let mac = Mac::start().await;
        // The Mac is first known at an address nobody answers at.
        let (_, socket) = silent();
        let lookup = MemoryLookup::from_endpoint_info([
            EndpointAddr::new(mac.endpoint.id()).with_ip_addr(socket.local_addr().unwrap())
        ]);
        let client = RemoteClient::start(SecretKey::generate(), {
            let lookup = lookup.clone();
            move || Endpoint::builder(presets::Minimal).address_lookup(lookup.clone())
        });
        let asked = ask(&client, &mac);
        tokio::pin!(asked);
        assert!(tokio::time::timeout(Duration::from_millis(200), &mut asked).await.is_err());
        // Only a dial begun after the sleep asks where the Mac is again.
        lookup.set_endpoint_info(mac.endpoint.addr());
        sleep(&client, GONE);
        assert_eq!(tokio::time::timeout(CONNECT_TIMEOUT / 4, asked).await, Ok(0));
    }

    #[tokio::test]
    async fn a_computer_that_does_not_answer_holds_up_only_its_own_requests() {
        let mac = Mac::start().await;
        let (nobody, _socket) = silent();
        let client = client_knowing([mac.endpoint.addr(), nobody.clone()]);
        let dial = tokio::spawn(client.clone().open(nobody.id.to_string(), "{}".into()));
        tokio::time::sleep(Duration::from_millis(200)).await;
        // Neither another computer's requests wait for the dial, nor does the app's waking.
        assert_eq!(tokio::time::timeout(CONNECT_TIMEOUT / 4, ask(&client, &mac)).await, Ok(0));
        assert!(tokio::time::timeout(CONNECT_TIMEOUT / 4, client.clone().reset_connections()).await.is_ok());
        dial.abort();
    }
}
