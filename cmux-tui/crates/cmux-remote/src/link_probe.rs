//! `link-probe-v1`: a liveness probe the peer's link reader answers, not its application.
//!
//! A reliable frame is acknowledged only once the peer's application takes it, so an
//! unanswered send says nothing about the carrier when nobody reads that stream yet. A
//! [`FrameFlags::LINK_PROBE`] is answered by the receiving `LaneMuxLink` reader itself with a
//! [`FrameFlags::LINK_PROBE_ANSWER`] on the same carrier, so a missing answer means the carrier
//! is silent. The client sends one only while a send is unanswered past a short quiet time
//! (`connection::ack_deadline`), so an idle link carries nothing extra.
//!
//! Negotiated per link: the client's hello asks, the daemon's link-ready answers, and the
//! client probes a link group only when every link of it answered yes. An older peer never
//! asks or answers (its decoder refuses the flags), so a mixed pair keeps the heartbeat and
//! the Interactive-only deadline. `CMUX_REMOTE_LINK_PROBE=0` turns it off on either end.

use cmux_remote_protocol::{FrameFlags, SessionId, WireFrame};

const ENV: &str = "CMUX_REMOTE_LINK_PROBE";

fn enabled() -> bool {
    !std::env::var(ENV).is_ok_and(|value| {
        matches!(value.trim().to_ascii_lowercase().as_str(), "0" | "off" | "false")
    })
}

/// Whether this client asks for link probes in its hello.
pub(crate) fn requested() -> bool {
    enabled()
}

/// Whether a daemon tells a link whose hello asked (`asked`) or did not that it answers probes.
pub(crate) fn granted(asked: bool) -> bool {
    asked && enabled()
}

/// A probe for `lane`'s carrier of `session` at `generation`.
pub(crate) fn probe(
    session: SessionId,
    generation: u64,
    lane: cmux_remote_protocol::Lane,
) -> WireFrame {
    WireFrame {
        session,
        generation,
        lane,
        flags: FrameFlags::LINK_PROBE,
        sequence: 0,
        acknowledgement: 0,
        stream: 0,
        payload: Vec::new(),
    }
}

/// The answer to `probe`: the same session, generation and lane.
pub(crate) fn answer(probe: &WireFrame) -> WireFrame {
    WireFrame {
        flags: FrameFlags::LINK_PROBE_ANSWER,
        ..self::probe(probe.session, probe.generation, probe.lane)
    }
}
