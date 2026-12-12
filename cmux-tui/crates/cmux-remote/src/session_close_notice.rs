//! `session-close-notice-v1`: a daemon that ends for good tells its clients their sessions end.
//!
//! A daemon's sessions live in its process. When it ends (a restart, an update, its terminal
//! host went away), a client that only sees its carrier drop redials to resume, and the
//! daemon that answers next refuses the resume: it never had that session. On a loaded host
//! that refused resume costs a whole remote start and handshake before the client opens the
//! new session it needs. With this notice the ending daemon says so first: an authenticated
//! [`FrameFlags::SESSION_CLOSE`] on the control lane, stream zero, the same frame a client
//! sends when it closes its own session. The client then treats the session as one the
//! daemon no longer has ([`crate::connection::ConnectionError::SessionUnavailable`]) and opens
//! a new one at once.
//!
//! Sound by construction: the daemon sends it only while it ends every session it holds
//! ([`crate::daemon::StoppingDaemon::end_sessions`]), so no resume of that session can succeed
//! afterwards. A daemon that crashes sends nothing, and its clients resume (and are refused)
//! as before. Nothing in flight is lost that a refused resume would have kept: a refused
//! resume keeps nothing either, and the terminals and their screens live in the terminal
//! host, which the new session attaches to again.
//!
//! Negotiated: the client's hello asks; only a session whose hello asked gets the notice
//! ([`Asked`]). An older client never asks, so an older client never reads a close it does not
//! expect. An older daemon never sends it. `CMUX_REMOTE_SESSION_CLOSE_NOTICE=0` turns it off
//! on either end.

use cmux_remote_protocol::{FrameFlags, Lane};

const ENV: &str = "CMUX_REMOTE_SESSION_CLOSE_NOTICE";

fn enabled() -> bool {
    !std::env::var(ENV).is_ok_and(|value| {
        matches!(value.trim().to_ascii_lowercase().as_str(), "0" | "off" | "false")
    })
}

/// Whether this client asks for the notice in its hello.
pub(crate) fn requested() -> bool {
    enabled()
}

/// Proof that a session's hello asked for the notice: the daemon can send the notice only to
/// a session that holds one.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct Asked(());

/// The proof for a hello that asked (`asked`), when this daemon sends the notice.
pub(crate) fn asked(asked: bool) -> Option<Asked> {
    (asked && enabled()).then_some(Asked(()))
}

/// The notice's flags; it travels on [`Lane::Control`], stream zero, with no payload.
pub(crate) const FLAGS: FrameFlags = FrameFlags::SESSION_CLOSE;

/// Whether a frame a client received is the daemon's notice that its session ended.
pub(crate) fn is_notice(lane: Lane, stream: u64, flags: FrameFlags) -> bool {
    lane == Lane::Control && stream == 0 && flags.contains(FrameFlags::SESSION_CLOSE)
}
