//! G11 (brains/DESIGN-cmux-lawrence.md): the cloud owner refuses an agent
//! message within its gap of the previous one (`agent_rate`, 2 s) and limits
//! agent turns without a human. The outbox therefore coalesces messages it has
//! not tried yet into one send, waits out the gap before the next agent
//! message, and retries an `agent_rate` refusal with a growing backoff under the
//! same key (the owner dedupes by key), never dropping it.

use std::time::Duration;

use cmux_conversation::{Op, Part};

use crate::state::OutboxEntry;

/// A delayed report belongs to its original session and cannot cover
/// the reply to a different foreground turn. The owner dedupes a
/// replay (including across host upgrades) by this exact key.
pub(crate) const BACKGROUND_REPLY: &str = "turn:optchat:background:";

/// The host handles a refused scheduled notice separately from a reply.
pub(crate) const SCHEDULED_NOTICE: &str = "scheduled-";

/// A recovered Pi result and its subsequent delivery attempts
/// name the same work. Keep them separate from progress updates.
pub(crate) fn pi_result(key: &str) -> bool {
    delivery_origin(key).starts_with("pi-result-")
}

pub(crate) fn delivery_origin(key: &str) -> &str {
    key.strip_prefix("delivery-").map_or(key, |suffix| {
        suffix
            .split_once('-')
            .filter(|(n, _)| !n.is_empty() && n.bytes().all(|b| b.is_ascii_digit()))
            .map_or(suffix, |(_, origin)| origin)
    })
}

fn needs_own_delivery(entry: &OutboxEntry) -> bool {
    let key = &entry.idempotency_key;
    entry
        .coverage
        .as_ref()
        .is_some_and(|post| post.progress_turn.is_none())
        || key.starts_with(BACKGROUND_REPLY)
        || key.starts_with(SCHEDULED_NOTICE)
        || pi_result(key)
}

/// The longest wait between two tries of one refused message.
pub const MAX_BACKOFF: Duration = Duration::from_secs(60);

/// A reply that lost its thread is still addressed to a particular
/// line. A link preview retry adds a trailing ":text" to the key.
pub(crate) fn explicit_target(key: &str) -> bool {
    key.starts_with("reply-") || key.trim_end_matches(":text").ends_with(":top")
}

/// Merges each run of equally addressed, untried `message.send` entries of one conversation into
/// the first: its key, the texts joined by a blank line. An entry already tried
/// keeps its content (a retry under its key must send the same text), and an
/// entry with a reply target or a non-text part is never merged. Returns
/// each merge as (the absorbed entry's key, the key it went under).
pub fn coalesce(entries: &mut Vec<OutboxEntry>) -> Vec<(String, String)> {
    let mut merged = Vec::new();
    let mut i = 0;
    while i + 1 < entries.len() {
        let mergeable = !entries[i].attempted
            && !entries[i + 1].attempted
            // One acknowledgement must never erase a different turn's
            // progress or stand in for a separately retained final.
            && entries[i].coverage == entries[i + 1].coverage
            && entries[i].reopened == entries[i + 1].reopened
            // A preview completion replaces that post's entire body.
            && entries[i].previews_until.is_none()
            && entries[i + 1].previews_until.is_none()
            && !needs_own_delivery(&entries[i])
            && !needs_own_delivery(&entries[i + 1])
            && entries[i].pending_media.is_empty()
            && entries[i + 1].pending_media.is_empty()
            && entries[i].conversation == entries[i + 1].conversation
            && !explicit_target(&entries[i].idempotency_key)
            && !explicit_target(&entries[i + 1].idempotency_key)
            // Relay replies are returned by exact answer ID. Never let a
            // separate Home post inherit that audience or hide its answer.
            && matches!((&entries[i].op, &entries[i + 1].op),
                (Op::MessageSend { answers: a, .. }, Op::MessageSend { answers: b, .. }) if a == b)
            // A message in a voice and a turn's reply stay two messages (voice.rs).
            && crate::voice::of(&entries[i].idempotency_key)
                == crate::voice::of(&entries[i + 1].idempotency_key)
            && plain_text(&entries[i].op).is_some()
            && plain_text(&entries[i + 1].op).is_some();
        if !mergeable {
            i += 1;
            continue;
        }
        let next = entries.remove(i + 1);
        merged.push((
            next.idempotency_key.clone(),
            entries[i].idempotency_key.clone(),
        ));
        let tail = plain_text(&next.op).unwrap_or_default();
        if let (
            Op::MessageSend {
                parts,
                answers_pending,
                ..
            },
            Op::MessageSend {
                answers_pending: newer,
                ..
            },
        ) = (&mut entries[i].op, next.op)
        {
            if let Some(Part::Text { text, .. }) = parts.first_mut() {
                text.push_str("\n\n");
                text.push_str(&tail);
            }
            // The latest post knows which of the same messages still has work.
            *answers_pending = newer;
        }
    }
    merged
}

/// The text of a one-part, plain-text `message.send` without a reply target.
fn plain_text(op: &Op) -> Option<String> {
    match op {
        Op::MessageSend {
            parts,
            reply_to: None,
            thread_root: None,
            ..
        } => match parts.as_slice() {
            [Part::Text { text, runs: None }] => Some(text.clone()),
            _ => None,
        },
        _ => None,
    }
}

/// Milliseconds to wait before the next agent message, or None when the gap
/// since the last one (`last_ms`, epoch ms) has passed.
pub fn gap_wait(last_ms: Option<u64>, gap_ms: u64, now_ms: u64) -> Option<u64> {
    let due = last_ms?.saturating_add(gap_ms);
    (now_ms < due).then(|| due - now_ms)
}

/// The wait before try `attempt` (1-based) of an `agent_rate` refusal: the gap,
/// doubling, at most [`MAX_BACKOFF`].
pub fn backoff(gap: Duration, attempt: u32) -> Duration {
    let factor = 1u32
        .checked_shl(attempt.saturating_sub(1))
        .unwrap_or(u32::MAX);
    gap.checked_mul(factor)
        .unwrap_or(MAX_BACKOFF)
        .min(MAX_BACKOFF)
}
