//! How much each one may ask of the relay: token buckets by the address asking, by the phone a
//! push goes to, by the Mac sending it, and for the relay as a whole, which keeps the relay in
//! APNs' good books whatever comes at it.

use std::collections::HashMap;
use std::net::IpAddr;
use std::time::Instant;

/// Buckets kept at most; past it, unknown ones are refused until idle ones go.
const MAX_BUCKETS: usize = 100_000;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum Key {
    /// An address registering or revoking handles: the phones behind it.
    Register(IpAddr),
    /// An address asking for pushes: the Macs behind it. Taken before a request is read at all.
    Notify(IpAddr),
    /// The phone a push goes to, by its token's hash.
    Phone([u8; 32]),
    /// The Mac sending, by its endpoint id. Anyone can make one, so this holds an honest Mac,
    /// not an attacker: the address and the phone do that.
    Host([u8; 32]),
    /// Every push the relay sends.
    All,
}

struct Rate {
    burst: f64,
    per_second: f64,
}

impl Key {
    fn rate(&self) -> Rate {
        // A busy session asks a decision every half a minute or so; three Macs with a few
        // sessions each stay well inside.
        let (burst, per_second) = match self {
            // Mobile carriers put many phones behind one IPv4 address, and registering keeps
            // nothing: generous.
            Key::Register(_) => (60.0, 0.1),
            Key::Notify(_) => (120.0, 2.0),
            Key::Phone(_) => (30.0, 0.1),
            Key::Host(_) => (60.0, 0.2),
            Key::All => (500.0, 50.0),
        };
        Rate { burst, per_second }
    }
}

struct Bucket {
    tokens: f64,
    at: Instant,
}

impl Bucket {
    fn refilled(&self, rate: &Rate, now: Instant) -> f64 {
        (self.tokens + now.saturating_duration_since(self.at).as_secs_f64() * rate.per_second).min(rate.burst)
    }
}

#[derive(Default)]
pub struct Limits {
    buckets: HashMap<Key, Bucket>,
}

impl Limits {
    /// One from each bucket, if every one has it; none taken otherwise.
    pub fn take(&mut self, keys: &[Key], now: Instant) -> bool {
        let fresh = keys.iter().filter(|k| !self.buckets.contains_key(k)).count();
        if fresh > 0 && self.buckets.len() + fresh > MAX_BUCKETS {
            self.prune(now);
            if self.buckets.len() + fresh > MAX_BUCKETS {
                return false;
            }
        }
        let has = |limits: &Self, key: &Key| {
            limits.buckets.get(key).map_or(key.rate().burst, |b| b.refilled(&key.rate(), now)) >= 1.0
        };
        if !keys.iter().all(|key| has(self, key)) {
            return false;
        }
        for key in keys {
            let rate = key.rate();
            let tokens = self.buckets.get(key).map_or(rate.burst, |b| b.refilled(&rate, now));
            self.buckets.insert(*key, Bucket { tokens: tokens - 1.0, at: now });
        }
        true
    }

    /// Forgets the buckets that have filled up again: their owners are as new.
    fn prune(&mut self, now: Instant) {
        self.buckets.retain(|key, bucket| {
            let rate = key.rate();
            bucket.refilled(&rate, now) < rate.burst
        });
    }
}

/// The address as the limits know it: IPv6 by its /64, which a single customer usually has whole.
pub fn client(ip: IpAddr) -> IpAddr {
    match ip {
        IpAddr::V6(v6) => match v6.to_ipv4_mapped() {
            Some(v4) => IpAddr::V4(v4),
            None => {
                let mut segments = v6.segments();
                segments[4..].fill(0);
                IpAddr::V6(segments.into())
            }
        },
        v4 => v4,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::Duration;

    #[test]
    fn a_bucket_empties_and_fills_again() {
        let mut limits = Limits::default();
        let now = Instant::now();
        let phone = Key::Phone([1; 32]);
        for _ in 0..30 {
            assert!(limits.take(&[phone], now));
        }
        assert!(!limits.take(&[phone], now));
        assert!(limits.take(&[Key::Phone([2; 32])], now), "another phone's own");
        assert!(!limits.take(&[phone], now + Duration::from_secs(5)));
        assert!(limits.take(&[phone], now + Duration::from_secs(10)));
    }

    #[test]
    fn takes_from_all_or_none() {
        let mut limits = Limits::default();
        let now = Instant::now();
        let (phone, host) = (Key::Phone([1; 32]), Key::Host([2; 32]));
        for _ in 0..30 {
            assert!(limits.take(&[phone, host], now));
        }
        // The phone's is empty: the Mac's keeps what it had.
        assert!(!limits.take(&[phone, host], now));
        for _ in 0..30 {
            assert!(limits.take(&[host], now));
        }
        assert!(!limits.take(&[host], now));
    }

    #[test]
    fn idle_buckets_go_when_there_are_too_many() {
        let mut limits = Limits::default();
        let now = Instant::now();
        for i in 0..MAX_BUCKETS as u32 {
            let mut id = [0u8; 32];
            id[..4].copy_from_slice(&i.to_be_bytes());
            assert!(limits.take(&[Key::Phone(id)], now));
        }
        assert!(!limits.take(&[Key::All], now), "full, and nobody idle yet");
        assert!(limits.take(&[Key::All], now + Duration::from_secs(10)), "all filled up again");
        assert_eq!(limits.buckets.len(), 1);
    }

    #[test]
    fn knows_an_ipv6_customer_by_its_prefix() {
        let a: IpAddr = "2001:db8:1:2:aaaa::1".parse().unwrap();
        let b: IpAddr = "2001:db8:1:2:bbbb::2".parse().unwrap();
        assert_eq!(client(a), client(b));
        assert_ne!(client(a), client("2001:db8:1:3::1".parse().unwrap()));
        assert_eq!(client("::ffff:1.2.3.4".parse().unwrap()), "1.2.3.4".parse::<IpAddr>().unwrap());
    }
}
