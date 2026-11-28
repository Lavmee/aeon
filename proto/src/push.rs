//! The push relay's HTTP API (`aeon-push`), which is not `aeon/0`: a server the app's developer
//! runs with their APNs key, for the phones of an app from the App Store, whose key no Mac has.
//!
//! The relay knows as little as it can, and lets nobody use it for more than their own phone:
//! - A phone registers its device token with the relay for each Mac it is paired with
//!   (`Register`, `POST /v1/register`) and gives each Mac only the handle it got back
//!   (`PushRelay` in `SetPush`). A handle is the token and the Mac's endpoint id, sealed with a
//!   key only the relay has, and lasts `HANDLE_DAYS`: the Mac never learns the token.
//! - A Mac asks for a push with `Notify` (`POST /v1/notify`), the body signed with its endpoint
//!   key (Ed25519; `SIGNATURE_HEADER`, base64). The relay takes it only from the Mac the handle
//!   was made for, and only with `at` within minutes of its own clock.
//! - What a push says is sealed by the Mac with a key from the phone (`PushRelay::key`):
//!   ChaCha20-Poly1305, `nonce (12) | ciphertext | tag (16)` in base64, as CryptoKit's
//!   `ChaChaPoly.SealedBox.combined`. Opened it is `{"title", "body", "session"}`. The relay
//!   builds the push itself, with words of its own for `kind` and `mutable-content` for the
//!   phone's notification service extension to put the opened words in their place:
//!   `{"aps": {"alert": …, "sound": "default", "mutable-content": 1}, "host": <endpoint id>,
//!   "sealed": …}`. Nothing a Mac sends shows on the phone unless the phone's key opens it.
//! - A phone that unpairs a Mac revokes its handles (`Revoke`, `POST /v1/revoke`): every handle
//!   made before for the same token and Mac stops working.
//!
//! Answers are JSON: `Registered` or `{}`, and `Failure` with an HTTP status otherwise: 400 a bad
//! request, 401 a signature or a time that doesn't hold, 404 no such path, 408 a body too slow,
//! 410 a handle or token no longer good (the Mac forgets it until the phone gives a new one), 413
//! a body too large, 429 too many, 500 a revocation that couldn't be saved, 502 APNs refused, 503
//! no room for more revocations.

use serde::{Deserialize, Serialize};

/// The header with the signature of a `Notify` body.
pub const SIGNATURE_HEADER: &str = "x-aeon-signature";
/// How long a handle lasts; a phone registers again well before.
pub const HANDLE_DAYS: u64 = 180;
/// The most Macs one `Register` asks handles for.
pub const MAX_HOSTS: usize = 16;
/// The most a sealed push may be, in base64 characters: APNs takes 4 KB of payload in all.
pub const MAX_SEALED: usize = 3000;

/// A phone's device token, for handles for these Macs.
#[derive(Serialize, Deserialize, Debug, Clone, PartialEq, Eq)]
pub struct Register {
    /// The device token, in hex.
    pub token: String,
    /// A build from Xcode, served by APNs' development environment.
    #[serde(default)]
    pub sandbox: bool,
    /// The Macs' endpoint ids, in hex.
    pub hosts: Vec<String>,
}

#[derive(Serialize, Deserialize, Debug, Clone, PartialEq, Eq)]
pub struct Registered {
    pub handles: Vec<Handle>,
    /// When the handles stop working, in seconds since 1970.
    pub expires: u64,
}

#[derive(Serialize, Deserialize, Debug, Clone, PartialEq, Eq)]
pub struct Handle {
    pub host: String,
    pub handle: String,
}

/// A Mac's push to a phone.
#[derive(Serialize, Deserialize, Debug, Clone, PartialEq, Eq)]
pub struct Notify {
    pub handle: String,
    pub kind: Kind,
    /// A newer push with the same id takes the place of the older: the same for a session's
    /// pushes, and saying nothing of which session.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub collapse: Option<String>,
    /// What the push says, sealed with the phone's key.
    pub sealed: String,
    /// When the Mac asked, in seconds since 1970.
    pub at: u64,
}

/// What a push is about, all the relay learns of it: the words the phone shows when it can't open
/// the sealed ones.
#[derive(Serialize, Deserialize, Debug, Clone, Copy, PartialEq, Eq, Hash)]
#[serde(rename_all = "snake_case")]
pub enum Kind {
    /// A session waits for a decision.
    Decision,
    /// Claude finished a turn.
    Finished,
    /// A push to show that pushes reach the phone.
    Test,
}

/// A handle no longer to be taken, nor any made before it for the same phone and Mac.
#[derive(Serialize, Deserialize, Debug, Clone, PartialEq, Eq)]
pub struct Revoke {
    pub handle: String,
}

#[derive(Serialize, Deserialize, Debug, Clone, PartialEq, Eq)]
pub struct Failure {
    pub error: String,
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn json_shapes() {
        let register: Register = serde_json::from_value(json!({"token": "ab12", "hosts": ["h1", "h2"]})).unwrap();
        assert_eq!(register, Register { token: "ab12".into(), sandbox: false, hosts: vec!["h1".into(), "h2".into()] });
        let notify = Notify { handle: "hd".into(), kind: Kind::Finished, collapse: None, sealed: "s".into(), at: 7 };
        assert_eq!(
            serde_json::to_value(&notify).unwrap(),
            json!({"handle": "hd", "kind": "finished", "sealed": "s", "at": 7})
        );
        let registered = Registered { handles: vec![Handle { host: "h1".into(), handle: "hd".into() }], expires: 9 };
        assert_eq!(
            serde_json::to_value(&registered).unwrap(),
            json!({"handles": [{"host": "h1", "handle": "hd"}], "expires": 9})
        );
    }
}
