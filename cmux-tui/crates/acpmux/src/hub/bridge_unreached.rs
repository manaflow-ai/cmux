//! Unreachable bridged-chat errors and row status (`hub/bridge.rs`), including `SocketGone`
//! when a long-lived process's inbox Unix socket was unlinked from disk.

use super::super::Hub;
use super::super::Session;
use crate::claude_peers::{Peer, Unreached};
use crate::rpc::RpcError;
use serde_json::json;

/// The tag that says, on a registered chat's row, why its daemon cannot reach it
/// (`registration stale: ...`, `registration contested: ...`, `inbox socket gone: ...`);
/// `acpmux ls` shows the part before the colon in STUCK. Set and cleared by the daemon at each
/// delivery attempt and registration.
pub(crate) const UNREACHABLE_TAG: &str = "bridge.unreachable";

/// Checks whether `peer`'s inbox socket is missing from disk (`NotFound`). If the process still
/// runs, returns `Some(Unreached::SocketGone)`; if it exited meanwhile, `Some(Unreached::NotRunning)`.
pub(super) fn socket_unreached(peer: &Peer) -> Option<Unreached> {
    let sock = peer.socket.as_deref()?;
    if !crate::claude_peers::socket_gone(sock) {
        return None;
    }
    if crate::adopt_live::registered_runs(peer.pid, None) {
        Some(Unreached::SocketGone { pid: peer.pid, socket: sock.to_path_buf() })
    } else {
        Some(Unreached::NotRunning)
    }
}

/// A registered chat's app is not running it now: tried again (`server/outbox.rs` `next`).
pub(super) fn not_running(name: &str) -> RpcError {
    RpcError::new(
        -32000,
        format!(
            "bridge.not_running: {name}'s app is not running it now; the message waits and is tried again"
        ),
    )
    .with_data(json!({"reason": "bridge.not_running", "retryable": true}))
}

/// What the row and the refusal say of `why` for the chat named `name`; None for a closed app,
/// which needs nothing from anyone.
pub(super) fn unreached_text(name: &str, why: &Unreached) -> Option<(&'static str, String)> {
    match why {
        Unreached::NotRunning => None,
        Unreached::Restarted { pid } => Some((
            "bridge.registration_stale",
            format!(
                "registration stale: Claude Code restarted (now process {pid}), and the new process handed acpmux no token; run `acpmux register {name}` in that chat"
            ),
        )),
        Unreached::Contested { pids } => {
            let pids = pids.iter().map(u32::to_string).collect::<Vec<_>>().join(", ");
            Some((
                "bridge.registration_contested",
                format!(
                    "registration contested: live processes {pids} all claim the conversation, so acpmux delivers to none; close all but one, then run `acpmux register {name}` in it"
                ),
            ))
        }
        Unreached::SocketGone { pid, socket } => Some((
            "bridge.socket_gone",
            format!(
                "inbox socket gone: {} is missing while process {pid} still runs; restart it and run `acpmux register {name}`",
                socket.display()
            ),
        )),
    }
}

/// A registered chat's delivery found no reachable inbox: retried by the outbox
/// (`server/outbox.rs` `next`), unless the inbox socket was unlinked while the process still runs
/// (`Unreached::SocketGone`), which cannot heal without restarting the process and fails at once.
pub(super) fn unreached_error(name: &str, why: Option<&Unreached>) -> RpcError {
    let Some((reason, text)) = why.and_then(|w| unreached_text(name, w)) else {
        return not_running(name);
    };
    let retryable = !matches!(why, Some(Unreached::SocketGone { .. }));
    let suffix = if retryable {
        "the message waits and is tried again"
    } else {
        "the message failed instead of waiting"
    };
    RpcError::new(-32000, format!("{reason}: {name} is unreachable, {text}; {suffix}"))
        .with_data(json!({"reason": reason, "retryable": retryable}))
}

impl Hub {
    /// Puts why registered chat `session` is unreachable on its row ([`UNREACHABLE_TAG`]), or
    /// takes it off when it is reachable or merely closed. Written only on a change: the outbox
    /// asks again on every retry.
    pub(super) fn note_unreached(&self, session: &Session, why: Option<&Unreached>) {
        let (name, current) = session
            .read_meta(|m| (m.name.clone(), m.tags.get(UNREACHABLE_TAG).map(|t| t.value.clone())));
        let text = why.and_then(|w| unreached_text(&name, w)).map(|(_, text)| text);
        if text == current {
            return;
        }
        match text {
            Some(text) => {
                let mut set = serde_json::Map::new();
                set.insert(UNREACHABLE_TAG.to_owned(), json!(text));
                self.set_tags(session, Some(&set), &[], None);
            }
            None => self.set_tags(session, None, &[UNREACHABLE_TAG.to_owned()], None),
        }
    }
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "bridge_socket_gone_tests.rs"]
mod socket_gone_tests;
