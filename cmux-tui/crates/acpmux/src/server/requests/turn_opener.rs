//! The prompt that opened the turn an attach page starts inside (`_acpmux/attach`'s
//! `turnOpener`). A capped page of a long turn holds none of the turn's prompt; read with the page
//! here, the pane opening the chat shows what the turn was asked without a round trip of its own
//! after the attach (its `fetchTurnOpener`, which an older acpmux still leaves it).

use super::*;

/// The opener as an `_acpmux/event` value, `None` when the page needs none (it starts a turn, or
/// holds the log from its start) or the log has no earlier turn opener.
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
    // Direct lookup via the per-segment turn-to-byte-offset index (`Hub::turn_opener_before`):
    // seeks straight to the opening prompt directly and handles turns with any number of steers.
    let opener = hub.turn_opener_before(session_id, first.seq).ok()??;
    Some(into_event_value(session_id, opener))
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
