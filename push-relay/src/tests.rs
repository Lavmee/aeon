use aeon_proto::push::{Kind, Notify, Registered};
use ring::signature::{Ed25519KeyPair, KeyPair};
use serde_json::{Value, json};

use super::*;
use crate::testing::{FakeApns, TOPIC};

const TOKEN: &str = "ab12ab12ab12ab12ab12ab12ab12ab12ab12ab12ab12ab12ab12ab12ab12ab12";

/// A Mac: its endpoint key.
struct Mac(Ed25519KeyPair);

impl Mac {
    fn new() -> Self {
        let pkcs8 = Ed25519KeyPair::generate_pkcs8(&ring::rand::SystemRandom::new()).unwrap();
        Mac(Ed25519KeyPair::from_pkcs8(pkcs8.as_ref()).unwrap())
    }

    fn id(&self) -> String {
        data_encoding::HEXLOWER.encode(self.0.public_key().as_ref())
    }

    /// A push request as the Mac signs it.
    fn notify(&self, handle: &str, at: u64) -> (Vec<u8>, String) {
        let request = Notify {
            handle: handle.into(),
            kind: Kind::Decision,
            collapse: Some("c0ffee".into()),
            sealed: "c2VhbGVk".into(),
            at,
        };
        let body = serde_json::to_vec(&request).unwrap();
        let signature = data_encoding::BASE64.encode(self.0.sign(&body).as_ref());
        (body, signature)
    }
}

fn now() -> u64 {
    now_ms() / 1000
}

fn handle_for(relay: &Relay, mac: &Mac) -> String {
    let (status, value) = relay.register(&serde_json::to_vec(&json!({"token": TOKEN, "hosts": [mac.id()]})).unwrap());
    assert_eq!(status, StatusCode::OK, "{value}");
    let registered: Registered = serde_json::from_value(value).unwrap();
    assert_eq!(registered.handles[0].host, mac.id());
    assert!(registered.expires > now() + 170 * 24 * 3600);
    registered.handles[0].handle.clone()
}

async fn push(relay: &Relay, mac: &Mac, handle: &str) -> (StatusCode, Value) {
    let (body, signature) = mac.notify(handle, now());
    relay.notify(Some(&signature), &body).await
}

#[tokio::test]
async fn pushes_for_the_mac_the_handle_is_for() {
    let apns = FakeApns::start().await;
    let relay = testing::relay(&apns);
    let mac = Mac::new();
    let handle = handle_for(&relay, &mac);
    assert!(!handle.contains(TOKEN) && !handle.contains(&mac.id()));

    let (status, value) = push(&relay, &mac, &handle).await;
    assert_eq!(status, StatusCode::OK, "{value}");
    let received = apns.received();
    assert_eq!(received.len(), 1);
    let got = &received[0];
    assert_eq!(got.path, format!("/3/device/{TOKEN}"));
    assert_eq!(got.headers["apns-topic"], TOPIC);
    assert_eq!(got.headers["apns-collapse-id"], "c0ffee");
    assert!(got.headers["authorization"].starts_with("bearer "));
    // The relay's own words, the Mac the handle names, and the sealed words as they came.
    assert_eq!(
        got.body,
        json!({
            "aps": {"alert": {"title": "Aeon", "loc-key": "push.decision"}, "sound": "default", "mutable-content": 1},
            "host": mac.id(),
            "sealed": "c2VhbGVk",
        })
    );
}

#[tokio::test]
async fn takes_no_push_another_mac_signed() {
    let apns = FakeApns::start().await;
    let relay = testing::relay(&apns);
    let (mac, other) = (Mac::new(), Mac::new());
    let handle = handle_for(&relay, &mac);
    let (status, _) = push(&relay, &other, &handle).await;
    assert_eq!(status, StatusCode::UNAUTHORIZED);
    let (body, _) = mac.notify(&handle, now());
    assert_eq!(relay.notify(None, &body).await.0, StatusCode::UNAUTHORIZED, "unsigned");
    // Signed, then changed.
    let (body, signature) = mac.notify(&handle, now());
    let changed = String::from_utf8(body).unwrap().replace("decision", "finished");
    assert_eq!(relay.notify(Some(&signature), changed.as_bytes()).await.0, StatusCode::UNAUTHORIZED);
    assert!(apns.received().is_empty());
}

#[tokio::test]
async fn takes_no_old_request() {
    let apns = FakeApns::start().await;
    let relay = testing::relay(&apns);
    let mac = Mac::new();
    let handle = handle_for(&relay, &mac);
    let (body, signature) = mac.notify(&handle, now() - 3600);
    assert_eq!(relay.notify(Some(&signature), &body).await.0, StatusCode::UNAUTHORIZED);
    let (body, signature) = mac.notify(&handle, now() + 3600);
    assert_eq!(relay.notify(Some(&signature), &body).await.0, StatusCode::UNAUTHORIZED);
    assert!(apns.received().is_empty());
}

#[tokio::test]
async fn a_revoked_handle_stops_until_the_phone_registers_again() {
    let apns = FakeApns::start().await;
    let relay = testing::relay(&apns);
    let mac = Mac::new();
    let older = handle_for(&relay, &mac);
    let handle = handle_for(&relay, &mac);
    assert_eq!(relay.revoke(&serde_json::to_vec(&json!({"handle": handle})).unwrap()).0, StatusCode::OK);
    assert_eq!(push(&relay, &mac, &handle).await.0, StatusCode::GONE);
    assert_eq!(push(&relay, &mac, &older).await.0, StatusCode::GONE, "the ones made before too");
    // It holds across a restart.
    let saved: HashMap<String, u64> =
        serde_json::from_slice(&std::fs::read(relay.config.home.join("revoked.json")).unwrap()).unwrap();
    assert_eq!(saved.len(), 1);
    assert!(!saved.keys().next().unwrap().contains(TOKEN));
    std::thread::sleep(Duration::from_millis(2));
    let again = handle_for(&relay, &mac);
    assert_eq!(push(&relay, &mac, &again).await.0, StatusCode::OK);
    assert_eq!(relay.revoke(b"{\"handle\":\"nope\"}").0, StatusCode::BAD_REQUEST);
}

#[tokio::test]
async fn a_gone_token_is_not_pushed_to_again() {
    let apns = FakeApns::start().await;
    let relay = testing::relay(&apns);
    let mac = Mac::new();
    let handle = handle_for(&relay, &mac);
    apns.answer(410, "Unregistered");
    assert_eq!(push(&relay, &mac, &handle).await.0, StatusCode::GONE);
    apns.answer(200, "");
    assert_eq!(push(&relay, &mac, &handle).await.0, StatusCode::GONE);
    assert_eq!(apns.received().len(), 1, "APNs asked once");
    // The phone has it from iOS again: it is good again.
    let again = handle_for(&relay, &mac);
    assert_eq!(push(&relay, &mac, &again).await.0, StatusCode::OK);
}

#[tokio::test]
async fn apns_refusing_is_told() {
    let apns = FakeApns::start().await;
    let relay = testing::relay(&apns);
    let mac = Mac::new();
    let handle = handle_for(&relay, &mac);
    apns.answer(429, "TooManyRequests");
    let (status, value) = push(&relay, &mac, &handle).await;
    assert_eq!(status, StatusCode::BAD_GATEWAY);
    assert_eq!(value["error"], "APNs answered 429 TooManyRequests");
}

#[tokio::test]
async fn a_phone_takes_only_so_many() {
    let apns = FakeApns::start().await;
    let relay = testing::relay(&apns);
    let mac = Mac::new();
    let handle = handle_for(&relay, &mac);
    for _ in 0..30 {
        assert_eq!(push(&relay, &mac, &handle).await.0, StatusCode::OK);
    }
    assert_eq!(push(&relay, &mac, &handle).await.0, StatusCode::TOO_MANY_REQUESTS);
    // The phone, not the handle: a new handle for the same phone doesn't help.
    let other = Mac::new();
    let again = handle_for(&relay, &other);
    assert_eq!(push(&relay, &other, &again).await.0, StatusCode::TOO_MANY_REQUESTS);
    assert_eq!(apns.received().len(), 30);
}

#[tokio::test]
async fn refuses_what_is_not_a_handle_or_a_push() {
    let apns = FakeApns::start().await;
    let relay = testing::relay(&apns);
    let mac = Mac::new();
    let register = |value: Value| relay.register(&serde_json::to_vec(&value).unwrap()).0;
    assert_eq!(register(json!({"token": "xyz", "hosts": [mac.id()]})), StatusCode::BAD_REQUEST);
    assert_eq!(
        register(json!({"token": "abcd", "hosts": [mac.id()]})),
        StatusCode::BAD_REQUEST,
        "too short for a token"
    );
    assert_eq!(register(json!({"token": TOKEN, "hosts": []})), StatusCode::BAD_REQUEST);
    assert_eq!(register(json!({"token": TOKEN, "hosts": vec![mac.id(); 17]})), StatusCode::BAD_REQUEST);
    assert_eq!(register(json!({"token": TOKEN, "hosts": ["abcd"]})), StatusCode::BAD_REQUEST);

    let handle = handle_for(&relay, &mac);
    let (body, signature) = mac.notify("made up", now());
    assert_eq!(relay.notify(Some(&signature), &body).await.0, StatusCode::GONE);
    let sign = |request: &Notify| {
        let body = serde_json::to_vec(request).unwrap();
        (data_encoding::BASE64.encode(mac.0.sign(&body).as_ref()), body)
    };
    let base = Notify { handle, kind: Kind::Test, collapse: None, sealed: "c2VhbGVk".into(), at: now() };
    for bad in [
        Notify { sealed: "x".repeat(4000), ..base.clone() },
        Notify { sealed: "not base64!".into(), ..base.clone() },
        Notify { collapse: Some("c".repeat(65)), ..base.clone() },
        Notify { collapse: Some("two words".into()), ..base.clone() },
    ] {
        let (signature, body) = sign(&bad);
        assert_eq!(relay.notify(Some(&signature), &body).await.0, StatusCode::BAD_REQUEST, "{bad:?}");
    }
    assert!(apns.received().is_empty());
}

#[tokio::test]
async fn speaks_http() {
    let apns = FakeApns::start().await;
    let relay = testing::relay(&apns);
    let url = testing::serve(relay).await;
    let client = aeon_apns::client().unwrap();
    let mac = Mac::new();
    let response = client
        .post(format!("{url}/v1/register"))
        .body(json!({"token": TOKEN, "hosts": [mac.id()]}).to_string())
        .send()
        .await
        .unwrap();
    assert_eq!(response.status(), 200);
    let registered: Registered = serde_json::from_slice(&response.bytes().await.unwrap()).unwrap();
    let (body, signature) = mac.notify(&registered.handles[0].handle, now());
    let response =
        client.post(format!("{url}/v1/notify")).header(SIGNATURE_HEADER, signature).body(body).send().await.unwrap();
    assert_eq!(response.status(), 200);
    assert_eq!(apns.received().len(), 1);
    assert_eq!(client.get(format!("{url}/v1/notify")).send().await.unwrap().status(), 404);
    assert_eq!(client.get(format!("{url}/health")).send().await.unwrap().status(), 200);
    let big = client.post(format!("{url}/v1/register")).body(vec![b' '; MAX_BODY + 1]).send().await.unwrap();
    assert_eq!(big.status(), 413);
}

#[test]
fn reads_the_client_address_from_the_proxy() {
    let relay =
        Relay { config: Config { client_ip_header: Some("x-forwarded-for".into()), ..test_config() }, ..test_relay() };
    let mut headers = HeaderMap::new();
    assert_eq!(relay.client_ip(&headers), None);
    headers.insert("x-forwarded-for", "203.0.113.7, 10.0.0.1".parse().unwrap());
    assert_eq!(relay.client_ip(&headers), Some("203.0.113.7".parse().unwrap()));
    headers.insert("x-forwarded-for", "garbage".parse().unwrap());
    assert_eq!(relay.client_ip(&headers), None);
}

fn test_config() -> Config {
    Config {
        home: testing::home(),
        team: testing::TEAM.into(),
        topic: TOPIC.into(),
        client_ip_header: None,
        apns_server: None,
    }
}

fn test_relay() -> Relay {
    Relay::open(test_config()).unwrap()
}

#[test]
fn will_not_start_without_a_key() {
    let home = testing::home();
    std::fs::remove_file(home.join("AuthKey_KEY1234567.p8")).unwrap();
    let error = Relay::open(Config { home, ..test_config() }).err().unwrap();
    assert!(error.to_string().contains("no APNs key"), "{error}");
}

#[test]
fn keeps_its_handle_key() {
    let config = test_config();
    let home = config.home.clone();
    let mac = Mac::new();
    let first = Relay::open(config).unwrap();
    let handle = handle_for(&first, &mac);
    let again = Relay::open(Config { home, ..test_config() }).unwrap();
    assert!(again.usable(&handle).is_ok(), "a restart keeps the handles good");
}

#[tokio::test]
async fn revocations_end_somewhere() {
    let apns = FakeApns::start().await;
    let relay = testing::relay(&apns);
    let mac = Mac::new();
    let handle = handle_for(&relay, &mac);
    let now = now_ms();
    relay.revoked.lock().unwrap().extend((0..MAX_REVOKED).map(|i| (format!("{i:064x}"), now)));
    let revoke = |handle: &str| relay.revoke(&serde_json::to_vec(&json!({"handle": handle})).unwrap()).0;
    assert_eq!(revoke(&handle), StatusCode::SERVICE_UNAVAILABLE);
    assert_eq!(push(&relay, &mac, &handle).await.0, StatusCode::OK, "not revoked");
    // Old ones make room as they age past any handle.
    relay.revoked.lock().unwrap().values_mut().for_each(|at| *at = now - HANDLE_MS);
    assert_eq!(revoke(&handle), StatusCode::OK);
    assert_eq!(push(&relay, &mac, &handle).await.0, StatusCode::GONE);
}
