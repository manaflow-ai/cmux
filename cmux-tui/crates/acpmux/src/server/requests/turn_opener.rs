//! The prompt that opened the turn an attach page starts inside (`_acpmux/attach`'s
//! `turnOpener`). A capped page of a long turn holds none of the turn's prompt; read with the page
//! here, the pane opening the chat shows what the turn was asked without a round trip of its own
//! after the attach (its `fetchTurnOpener`, which an older acpmux still leaves it).

use super::*;

/// The most user messages read back before the page: steers into the turn are user messages too,
/// and the opener is the newest that is not one. The pane's own read asks the same. The read stops
/// at the opener, so an attach reads one turn back, not this many.
const PROMPTS_READ: usize = 16;

/// The opener as an `_acpmux/event` value, `None` when the page needs none (it starts a turn, or
/// holds the log from its start) or the read back finds none.
pub(super) fn turn_opener(
    hub: &Hub,
    session_id: &str,
    page: &crate::hub::EventPage,
) -> Option<Value> {
    if !page.has_more {
        return None;
    }
    let first = page.events.first()?;
    if first.seq <= 1 || starts_turn(first) {
        return None;
    }
    // The newest prompt that opens a turn, read back no further than it: a page of all 16 read
    // 16 turns on every attach (`Hub::newest_prompt_where`).
    let opener =
        hub.newest_prompt_where(session_id, first.seq, PROMPTS_READ, &starts_turn).ok()??;
    Some(into_event_value(session_id, opener))
}

/// The newest turn end (`turn_end`, `turn_result`, `turn_error`) between the page's opener and the
/// page (`_acpmux/attach`'s `turnEnd`), for a page that holds neither a turn's start nor its end:
/// `Some(Null)` when the opener's turn did not end before the page, `None` when the page needs no
/// answer or names no opener to bound the read by. The pane opening such a page draws the ended
/// turn folded on its first frame (direct.ts `wholeEndedTurn`, cmux#68961); it asked this with a
/// read of its own, one more round trip before the first frame (`chatOpenTrips.test.ts`).
pub(super) fn turn_end(
    hub: &Hub,
    session_id: &str,
    page: &crate::hub::EventPage,
    opener: Option<&Value>,
) -> Option<Value> {
    let opened = opener?.get("seq")?.as_u64()?;
    let first = page.events.first()?;
    if !page.has_more || page.events.iter().any(|rec| starts_turn(rec) || ends_turn(rec)) {
        return None;
    }
    let end = hub.newest_mux_between(session_id, opened, first.seq, TURN_END_KINDS).ok()?;
    Some(end.map_or(Value::Null, |rec| into_event_value(session_id, rec)))
}

/// The `mux` records that end a turn, as the pane reads them (direct.ts `TURN_END_KINDS`).
const TURN_END_KINDS: &[&str] = &["turn_end", "turn_result", "turn_error"];

fn ends_turn(rec: &crate::store::EventRecord) -> bool {
    rec.dir == "mux" && TURN_END_KINDS.contains(&rec.kind.as_str())
}

/// An attach's `turnOpener` and `turnEnd`: the end, null for none, or `false` when `turn_end` has
/// no answer for this page (the pane then reads it itself, direct.ts `wholeEndedTurn`).
pub(super) fn with_end(
    hub: &Hub,
    session_id: &str,
    page: &crate::hub::EventPage,
) -> [Option<Value>; 2] {
    let opener = turn_opener(hub, session_id, page);
    let end = turn_end(hub, session_id, page, opener.as_ref()).unwrap_or(Value::Bool(false));
    [opener, Some(end)]
}

/// A prompt that starts a turn: acpmux's own `user_message`, not a steer into a running turn.
fn starts_turn(rec: &crate::store::EventRecord) -> bool {
    rec.dir == "mux"
        && rec.kind == "user_message"
        && rec.msg.get("steer") != Some(&Value::Bool(true))
}

#[cfg(all(test, acpmux_tests_server))]
#[path = "turn_opener_tests.rs"]
mod tests;
