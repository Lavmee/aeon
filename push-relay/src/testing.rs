//! A stand-in for APNs, and a relay on a free port that pushes to it: for tests, here and in the
//! daemon's.

use std::collections::HashMap;
use std::convert::Infallible;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};

use bytes::Bytes;
use http_body_util::{BodyExt, Full};
use hyper::server::conn::http1;
use hyper::service::service_fn;
use hyper::{Response, StatusCode};
use hyper_util::rt::TokioIo;
use serde_json::{Value, json};
use tokio::net::TcpListener;

use crate::{Config, Relay};

pub const TEAM: &str = "TEAM123456";
pub const TOPIC: &str = "tech.example.aeon";

/// A push as APNs got it.
#[derive(Debug, Clone)]
pub struct Received {
    pub path: String,
    pub headers: HashMap<String, String>,
    pub body: Value,
}

/// Takes pushes over plain HTTP, keeps them, and answers as told (200 at first).
pub struct FakeApns {
    pub url: String,
    received: Arc<Mutex<Vec<Received>>>,
    answer: Arc<Mutex<(u16, String)>>,
}

impl FakeApns {
    pub async fn start() -> FakeApns {
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let url = format!("http://{}", listener.local_addr().unwrap());
        let received: Arc<Mutex<Vec<Received>>> = Arc::default();
        let answer = Arc::new(Mutex::new((200, String::new())));
        let (kept, told) = (received.clone(), answer.clone());
        tokio::spawn(async move {
            loop {
                let Ok((stream, _)) = listener.accept().await else { return };
                let (kept, told) = (kept.clone(), told.clone());
                tokio::spawn(async move {
                    let service = service_fn(move |req: hyper::Request<hyper::body::Incoming>| {
                        let (kept, told) = (kept.clone(), told.clone());
                        async move {
                            let path = req.uri().path().to_string();
                            let headers = req
                                .headers()
                                .iter()
                                .map(|(k, v)| (k.to_string(), v.to_str().unwrap_or_default().to_string()))
                                .collect();
                            let body = req.into_body().collect().await.map(|c| c.to_bytes()).unwrap_or_default();
                            kept.lock().unwrap().push(Received {
                                path,
                                headers,
                                body: serde_json::from_slice(&body).unwrap_or(Value::Null),
                            });
                            let (status, reason) = told.lock().unwrap().clone();
                            let body =
                                if reason.is_empty() { String::new() } else { json!({ "reason": reason }).to_string() };
                            Ok::<_, Infallible>(
                                Response::builder()
                                    .status(StatusCode::from_u16(status).unwrap())
                                    .body(Full::new(Bytes::from(body)))
                                    .unwrap(),
                            )
                        }
                    });
                    let _ = http1::Builder::new().serve_connection(TokioIo::new(stream), service).await;
                });
            }
        });
        FakeApns { url, received, answer }
    }

    /// Answers every push from now on with this status and reason.
    pub fn answer(&self, status: u16, reason: &str) {
        *self.answer.lock().unwrap() = (status, reason.to_string());
    }

    pub fn received(&self) -> Vec<Received> {
        self.received.lock().unwrap().clone()
    }
}

/// A fresh home with a made-up APNs key.
pub fn home() -> std::path::PathBuf {
    static NEXT: AtomicUsize = AtomicUsize::new(0);
    let home =
        std::env::temp_dir().join(format!("aeon-push-{}-{}", std::process::id(), NEXT.fetch_add(1, Ordering::Relaxed)));
    let _ = std::fs::remove_dir_all(&home);
    std::fs::create_dir_all(&home).unwrap();
    std::fs::write(home.join("AuthKey_KEY1234567.p8"), aeon_apns::test_key_pem()).unwrap();
    home
}

pub fn relay(apns: &FakeApns) -> Arc<Relay> {
    let config = Config {
        home: home(),
        team: TEAM.into(),
        topic: TOPIC.into(),
        client_ip_header: None,
        apns_server: Some(apns.url.clone()),
    };
    Arc::new(Relay::open(config).unwrap())
}

/// The relay listening on a free port, and its address.
pub async fn serve(relay: Arc<Relay>) -> String {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let url = format!("http://{}", listener.local_addr().unwrap());
    tokio::spawn(crate::serve(listener, relay));
    url
}
