//! Handles: a phone's device token and a Mac's endpoint id, sealed with the relay's own key. The
//! relay keeps no list of phones, and the Mac that holds a handle learns nothing of the token.
//!
//! `version (1) | nonce (12) | sealed (issued ms (8) | sandbox (1) | host (32) | token) | tag (16)`,
//! ChaCha20-Poly1305 with the version as associated data, in unpadded base64url.

use ring::aead::{Aad, CHACHA20_POLY1305, LessSafeKey, NONCE_LEN, Nonce, UnboundKey};
use ring::rand::{SecureRandom, SystemRandom};

const VERSION: u8 = 1;
/// Device tokens are 32 bytes now; Apple says they may grow.
pub const TOKEN_BYTES: std::ops::RangeInclusive<usize> = 16..=100;
/// A handle is under 250 characters; anything much longer is none.
const MAX_HANDLE_CHARS: usize = 512;

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Contents {
    /// When the relay made it, in milliseconds since 1970: it lasts `HANDLE_DAYS` from then, and
    /// a revocation stops the ones made before it.
    pub issued_ms: u64,
    pub sandbox: bool,
    /// The Mac's endpoint id: its Ed25519 public key.
    pub host: [u8; 32],
    pub token: Vec<u8>,
}

pub struct Sealer {
    key: LessSafeKey,
    rng: SystemRandom,
}

impl Sealer {
    pub fn new(secret: &[u8; 32]) -> Self {
        let key = LessSafeKey::new(UnboundKey::new(&CHACHA20_POLY1305, secret).expect("a 32-byte key"));
        Self { key, rng: SystemRandom::new() }
    }

    pub fn seal(&self, contents: &Contents) -> String {
        let mut nonce = [0u8; NONCE_LEN];
        self.rng.fill(&mut nonce).expect("the system's random numbers");
        let mut data = Vec::with_capacity(41 + contents.token.len() + 16);
        data.extend_from_slice(&contents.issued_ms.to_be_bytes());
        data.push(contents.sandbox as u8);
        data.extend_from_slice(&contents.host);
        data.extend_from_slice(&contents.token);
        self.key
            .seal_in_place_append_tag(Nonce::assume_unique_for_key(nonce), Aad::from([VERSION]), &mut data)
            .expect("sealing");
        let mut out = Vec::with_capacity(1 + NONCE_LEN + data.len());
        out.push(VERSION);
        out.extend_from_slice(&nonce);
        out.extend_from_slice(&data);
        data_encoding::BASE64URL_NOPAD.encode(&out)
    }

    /// What the handle holds; none when this relay didn't make it, or it was changed.
    pub fn open(&self, handle: &str) -> Option<Contents> {
        if handle.len() > MAX_HANDLE_CHARS {
            return None;
        }
        let bytes = data_encoding::BASE64URL_NOPAD.decode(handle.as_bytes()).ok()?;
        let (&version, rest) = bytes.split_first()?;
        if version != VERSION || rest.len() < NONCE_LEN {
            return None;
        }
        let (nonce, sealed) = rest.split_at(NONCE_LEN);
        let mut sealed = sealed.to_vec();
        let nonce = Nonce::try_assume_unique_for_key(nonce).ok()?;
        let data = self.key.open_in_place(nonce, Aad::from([VERSION]), &mut sealed).ok()?;
        if data.len() < 41 {
            return None;
        }
        let token = data[41..].to_vec();
        if !TOKEN_BYTES.contains(&token.len()) {
            return None;
        }
        Some(Contents {
            issued_ms: u64::from_be_bytes(data[..8].try_into().ok()?),
            sandbox: data[8] != 0,
            host: data[9..41].try_into().ok()?,
            token,
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn contents() -> Contents {
        Contents { issued_ms: 1_800_000_000_000, sandbox: true, host: [7; 32], token: vec![0xab; 32] }
    }

    #[test]
    fn opens_what_it_sealed() {
        let sealer = Sealer::new(&[1; 32]);
        let handle = sealer.seal(&contents());
        assert!(handle.len() < 250, "{}", handle.len());
        assert_eq!(sealer.open(&handle), Some(contents()));
        // A fresh nonce each time: two handles of the same say nothing of being the same.
        assert_ne!(sealer.seal(&contents()), handle);
    }

    #[test]
    fn opens_nothing_else() {
        let sealer = Sealer::new(&[1; 32]);
        let handle = sealer.seal(&contents());
        assert_eq!(Sealer::new(&[2; 32]).open(&handle), None, "another relay's");
        let mut bytes = data_encoding::BASE64URL_NOPAD.decode(handle.as_bytes()).unwrap();
        let last = bytes.len() - 20;
        bytes[last] ^= 1;
        assert_eq!(sealer.open(&data_encoding::BASE64URL_NOPAD.encode(&bytes)), None, "changed");
        assert_eq!(sealer.open(""), None);
        assert_eq!(sealer.open("not base64!"), None);
        assert_eq!(sealer.open(&"A".repeat(1000)), None);
    }
}
