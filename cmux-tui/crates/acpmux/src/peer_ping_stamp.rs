//! Part of `Peer` (`peer.rs`): what a path ping carries, and the round trip its pong measures.

use std::time::Duration;

/// Ping payload (microseconds since origin) so its pong measures RTT.
pub(super) fn ping_stamp() -> Vec<u8> {
    micros_since_origin().to_le_bytes().to_vec()
}

/// The round trip a pong measured, if it answers a [`ping_stamp`].
pub(super) fn pong_rtt(payload: &[u8]) -> Option<Duration> {
    let sent = u64::from_le_bytes(<[u8; 8]>::try_from(payload).ok()?);
    let now = micros_since_origin();
    (sent <= now).then(|| Duration::from_micros(now - sent))
}

fn micros_since_origin() -> u64 {
    static ORIGIN: std::sync::OnceLock<std::time::Instant> = std::sync::OnceLock::new();
    let origin = ORIGIN.get_or_init(std::time::Instant::now);
    u64::try_from(origin.elapsed().as_micros()).unwrap_or(u64::MAX)
}
