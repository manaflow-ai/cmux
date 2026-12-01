//! One log line for each chat a client here opened on another machine: how long the open took,
//! on which path, and whether the peer's link was up when it was asked. Part of
//! `peer_forward.rs`.
//!
//! Leo, 2026-12-01: a 61 MB chat stored on his Mac opened in 0.7 s cold while chats on other
//! machines took 25 to 60 s, and nothing recorded where an open's seconds went. His words: "we
//! must probably aim for <5s typical". The daemon's log of that day showed the links, not the
//! opens: 6,244 links dropped for silence in 12.5 h, each opening again after 3.6 s at the median
//! and 78 s at p95, and an open asked meanwhile waits for the link, its handshake and its list.
//! This line is the open itself, so its p50 and p95 by path can be read from the log:
//!
//! ```text
//! relayed open peer=fs-agent-lane-2 via=ssh link_up=false ms=4312 ok=true records=212 bytes=88211
//! ```

use super::*;

/// A client's `_acpmux/attach` of a peer's chat, from when it was asked.
struct Opening {
    peer: Arc<crate::peer::Peer>,
    started: std::time::Instant,
    /// The peer's link was open when the client asked: `false` is an open that waited for a dial.
    link_up: bool,
    /// An attach that reads no history (`hold`): the page comes from `_acpmux/events`.
    hold: bool,
}

/// [`gated`], with the line for an open of a peer's chat.
pub(in crate::server) async fn gated_timed(
    hub: &Arc<Hub>,
    conn: &Arc<Conn>,
    m: &str,
    params: &Value,
) -> Option<Result<Value, RpcError>> {
    let opening = Opening::begin(hub, conn, m, params);
    let reply = gated(hub, conn, m, params).await;
    if let Some(opening) = opening {
        opening.answered(reply.as_ref());
    }
    reply
}

impl Opening {
    /// `Some` for an attach of a peer's chat from a client of this daemon, not one a peer
    /// forwarded here (that daemon's own line counts it).
    fn begin(hub: &Hub, conn: &Conn, m: &str, params: &Value) -> Option<Self> {
        if m != method::MUX_ATTACH || conn.origin == Origin::Peer {
            return None;
        }
        let (peer, _, _) = hub.resolve_remote(session_key(params).ok()?)?;
        let link_up = matches!(
            peer.state(),
            crate::peer_link::PeerState::Connected | crate::peer_link::PeerState::Degraded
        );
        let hold = params.get("hold").and_then(Value::as_bool).unwrap_or(false);
        Some(Self { peer, started: std::time::Instant::now(), link_up, hold })
    }

    /// The open's answer came (`None`: the request was not a peer's after all, and no line).
    fn answered(self, reply: Option<&Result<Value, RpcError>>) {
        let Some(reply) = reply else { return };
        let (records, bytes) = match reply {
            Ok(page) => measured(page),
            Err(_) => (0, 0),
        };
        tracing::info!(
            peer = %self.peer.name,
            via = self.peer.serving_via().unwrap_or("none"),
            link_up = self.link_up,
            hold = self.hold,
            ms = u64::try_from(self.started.elapsed().as_millis()).unwrap_or(u64::MAX),
            ok = reply.is_ok(),
            records,
            bytes,
            "relayed open"
        );
    }
}

/// The records an attach's page holds and their size as JSON text.
fn measured(page: &Value) -> (usize, usize) {
    let Some(events) = page.get("events").and_then(Value::as_array) else { return (0, 0) };
    let bytes = events.iter().map(|event| event.to_string().len()).sum();
    (events.len(), bytes)
}

#[cfg(all(test, acpmux_tests_server))]
#[path = "relayed_open_tests.rs"]
mod tests;
