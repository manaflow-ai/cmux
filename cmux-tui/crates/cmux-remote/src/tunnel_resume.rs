//! `tunnel-resume-v1`: forwarded connections that outlive a carrier change.
//!
//! Before it, the tunnel lane did not replay: a reconnect reset every tunnel stream, so a
//! download or a WebSocket through a forwarded port ended on each carrier drop. With it, the
//! tunnel lane replays like the other lanes, a tunnel stream is not bound to one generation,
//! and each tunnel stream has its own receive window ([`FrameFlags::WINDOW`]), so one slow
//! reader stalls only its own stream instead of exhausting the shared receive budget.
//!
//! The session's mode is settled once, in the handshake of its first links: the client's
//! hello asks, the daemon's link-ready answers, and both ends make their session with the
//! answer. A peer from before it neither asks nor answers, so a mixed pair keeps the old
//! per-generation tunnels. `CMUX_REMOTE_TUNNEL_RESUME=0` turns it off on either end.
//!
//! The resend buffer is the tunnel lane's replay buffer (`SessionLimits::replay_bytes_per_lane`),
//! bounded in bytes: while the carrier is down, a stream whose bytes would overflow it waits
//! (backpressure reaches the forwarded application as a full socket), and nothing is dropped.
//! A session the daemon no longer holds (it restarted, or let the session go) ends every stream
//! with a reset on the next dial, which the client reports as a closed connection.

use cmux_remote_protocol::{FrameFlags, WINDOW_PAYLOAD_BYTES};

use crate::session::TunnelReplay;

const ENV: &str = "CMUX_REMOTE_TUNNEL_RESUME";

/// The receive window of each resumable tunnel stream: the bytes a sender may have in flight
/// beyond what the receiver consumed. Two MiB keeps an 8 MiB/s stream full at 250 ms round trip.
pub const STREAM_WINDOW: u64 = 2 * 1024 * 1024;

/// A receiver returns window once it consumed this much since its last grant.
pub const GRANT_STEP: u64 = STREAM_WINDOW / 4;

/// What one data frame costs of a window at the least: the receive budget's own floor per
/// buffered frame (`service.rs`). Counting bytes alone, a stream of tiny frames would fit
/// thousands of frames in its window and hold far more of the shared receive budget than the
/// window says (2 MiB of 16-byte frames is 128 Ki frames, 128 MiB of budget).
pub const FRAME_COST_FLOOR: u64 = 1024;

/// The window a data frame of `payload` bytes takes: its bytes, at least [`FRAME_COST_FLOOR`].
/// An empty frame (a FIN) takes none.
pub(crate) fn frame_cost(payload: u64) -> u64 {
    if payload == 0 { 0 } else { payload.max(FRAME_COST_FLOOR) }
}

fn enabled() -> bool {
    !std::env::var(ENV).is_ok_and(|value| {
        matches!(value.trim().to_ascii_lowercase().as_str(), "0" | "off" | "false")
    })
}

/// Whether this client asks for tunnel resume in its hello.
pub(crate) fn requested() -> bool {
    enabled()
}

/// The mode a daemon gives a new session whose client asked (`asked`) or did not.
pub(crate) fn granted(asked: bool) -> TunnelReplay {
    if asked && enabled() { TunnelReplay::On } else { TunnelReplay::Off }
}

/// A [`FrameFlags::WINDOW`] payload: the stream's consumed byte count.
pub(crate) fn encode_window(consumed: u64) -> [u8; WINDOW_PAYLOAD_BYTES] {
    consumed.to_be_bytes()
}

/// The consumed byte count of a [`FrameFlags::WINDOW`] payload; `None` when malformed.
pub(crate) fn decode_window(flags: FrameFlags, payload: &[u8]) -> Option<u64> {
    if !flags.contains(FrameFlags::WINDOW) {
        return None;
    }
    let bytes: [u8; WINDOW_PAYLOAD_BYTES] = payload.try_into().ok()?;
    Some(u64::from_be_bytes(bytes))
}
