//! Where a prompt `chat send|continue` handed to acpmux waits while the chat's queue holds it
//! (`chat.rs` `send`): the agent starting, a turn running, a failed turn's paused queue, the
//! owner's approval, or an idle chat's gather window, which the send waits out. A prompt an idle
//! chat holds with none of those is `stalled`, and the send fails loudly.

use std::time::Duration;

use serde_json::{Map, Value, json};

/// How long a send waits for a prompt acpmux took into an idle chat's queue to go in: another
/// agent's message waits out the chat's gather window (acpmux `agent_gather.rs`, 2 s) so a burst
/// is one turn, and the drain then starts it. Past this, a prompt an idle chat still holds with
/// nothing to explain it is stalled, and the send says so as an error.
pub(in crate::cli) const SETTLE_WAIT: Duration = Duration::from_secs(6);
/// How often a send looks again while it waits ([`SETTLE_WAIT`]).
pub(in crate::cli) const SETTLE_POLL: Duration = Duration::from_millis(200);

/// What one look at a sent prompt found.
pub(in crate::cli) enum Waiting {
    /// It waits for something that ends by itself soon: look again after this long.
    Settles(Duration),
    /// Where it waits and why: `{state, waits_for, reason, queued, ...}` for the receipt.
    Reported(Map<String, Value>),
}

/// Where a prompt acpmux accepted for a chat waits, while its queue holds it (`entry`, its
/// `_acpmux/queue_get`), from the chat's `_acpmux/info`: the agent still starting, a turn running,
/// a failed turn's hold that waits for a resume, the owner's approval, or an idle chat's gather
/// window (`gatherMs`). `left`: how much longer the send may wait for it to go in. An idle chat
/// that holds it with none of those reasons once the wait ran out is `stalled`: the send fails
/// loudly instead of answering a `queued` no turn will ever take (Chief, 2026-12-04: a send to an
/// idle chat answered `queued` "behind earlier prompts" it never had, and its sender read the
/// message as lost).
pub(in crate::cli) fn waiting_in_chat(info: &Value, entry: &Value, left: Duration) -> Waiting {
    let flag = |value: &Value, key: &str| value.get(key).and_then(Value::as_bool) == Some(true);
    let mut out = Map::new();
    out.insert("state".into(), json!("queued"));
    let (waits_for, reason) = if flag(info, "queuePaused") {
        (
            "resume",
            "the chat's last turn failed, so its queue is paused: the message waits there until \
             the chat is resumed (Resume in the cmux app)"
                .to_owned(),
        )
    } else if flag(info, "starting") {
        (
            "agent_start",
            "the chat's agent is still starting: the message waits in its queue and goes in \
             once the agent is ready"
                .to_owned(),
        )
    } else if info.get("turn").is_some_and(|turn| !turn.is_null()) {
        (
            "turn_end",
            "the chat is running a turn: the message waits in its queue and goes in when that \
             turn ends"
                .to_owned(),
        )
    } else if flag(entry, "awaitingOwner") {
        (
            "owner",
            "the message waits in the chat's queue for its owner to approve it in the cmux app"
                .to_owned(),
        )
    } else if let Some(ms) = entry.get("gatherMs").and_then(Value::as_u64) {
        let gather = Duration::from_millis(ms);
        if gather < left {
            return Waiting::Settles(gather + SETTLE_POLL);
        }
        out.insert("starts_in_ms".into(), json!(ms));
        (
            "gather",
            format!(
                "the chat is idle and holds the message for {ms} ms so other agents' messages \
                 that come meanwhile go in with it as one turn; its turn then starts by itself"
            ),
        )
    } else if !left.is_zero() {
        // A gather window that just ended, or an acpmux that does not say: the drain starts it.
        return Waiting::Settles(SETTLE_POLL.min(left));
    } else {
        out.insert("state".into(), json!("stalled"));
        (
            "nothing",
            format!(
                "acpmux still holds the message in the queue of an idle chat {} s after it took \
                 it, and no turn started: it may never run. Check the chat (cmux agents chat \
                 state), and send it again only after the queue no longer holds it",
                SETTLE_WAIT.as_secs()
            ),
        )
    };
    out.insert("waits_for".into(), json!(waits_for));
    out.insert("reason".into(), json!(reason));
    if let Some(queued) = info.get("queued").and_then(Value::as_u64) {
        out.insert("queued".into(), json!(queued));
    }
    Waiting::Reported(out)
}

/// Looks at a prompt acpmux took (`look`: its queue entry, None once it went in, and the chat's
/// `_acpmux/info`) until it went in or waits for something [`waiting_in_chat`] reports, waiting
/// (`pause`) at most `wait` in all. None: it went in (`delivered` stands), or acpmux could not
/// say. A prompt still held then is reported where it waits, or `stalled`.
pub(in crate::cli) fn settle_queued(
    mut look: impl FnMut() -> Result<(Option<Value>, Value), String>,
    mut pause: impl FnMut(Duration),
    wait: Duration,
) -> Option<Map<String, Value>> {
    let mut waited = Duration::ZERO;
    loop {
        let (entry, info) = look().ok()?;
        let entry = entry?;
        match waiting_in_chat(&info, &entry, wait.saturating_sub(waited)) {
            Waiting::Reported(out) => return Some(out),
            Waiting::Settles(step) => {
                let step = step.min(wait.saturating_sub(waited)).max(Duration::from_millis(1));
                pause(step);
                waited += step;
            }
        }
    }
}
