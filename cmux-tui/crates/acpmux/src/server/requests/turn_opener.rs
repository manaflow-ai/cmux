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
    let opener = hub.turn_opener_record(session_id, page.has_more, &page.events)?;
    Some(into_event_value(session_id, opener))
}

#[cfg(all(test, acpmux_tests_server))]
use crate::hub::settled_view::starts_turn;

#[cfg(all(test, acpmux_tests_server))]
#[path = "turn_opener_tests.rs"]
mod tests;
