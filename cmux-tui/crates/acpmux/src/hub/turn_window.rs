//! A chat as windows of its newest turns ([`Hub::turn_window`], `_acpmux/events` `turns`).

use super::*;

/// The most turns one window read holds (`_acpmux/events` `turns`).
pub const MAX_WINDOW_TURNS: usize = 200;

/// A window of a chat's newest turns before a cursor ([`Hub::turn_window`]).
#[derive(Debug, Default)]
pub struct TurnWindow {
    pub page: EventPage,
    /// Where the next older window ends: the seq of the oldest record this one holds, or of the
    /// prompt that opened its oldest turn. None: the window holds the log from its start.
    pub before: Option<u64>,
    /// The turns the window starts at: how many prompts that open a turn lie at or after its
    /// start (the newest, open turn counts as one even before its prompt is read).
    pub turns: usize,
}

impl Hub {
    /// The newest `turns` turns of chat `id` before seq `before`, as one page of `filter`'s
    /// records, oldest first: what a chat shows when it opens, and each older window as the
    /// person scrolls up. It finds where the window starts by reading the log's copies of its
    /// prompts back from `before` (`store/kind_index.rs`, as [`Hub::prompt_index`] does) and
    /// stops at the `turns`-th prompt that opens a turn, then reads the records from there to
    /// `before` back from `before`, so one read costs the window's turns, never the chat's:
    /// opening a chat of 7.5M records read and sent the same newest page as one of a thousand
    /// only after the app had walked back turn by turn, page by page (Leo, 2026-11-30: "the
    /// mango gui chat is just insanely slow"). `limit` and `max_bytes` still bound the page; a
    /// window cut short by them ends at its oldest record, and the next read goes on from there.
    pub fn turn_window(
        &self,
        id: &str,
        before: Option<u64>,
        turns: usize,
        limit: usize,
        max_bytes: Option<usize>,
        filter: &EventFilter,
    ) -> Result<TurnWindow> {
        let turns = turns.clamp(1, MAX_WINDOW_TURNS);
        let before_seq = before.unwrap_or(u64::MAX);
        let skip = |dir: &[u8], kind: &[u8]| dir != b"mux" || kind != b"user_message";
        let mut opened = 0usize;
        let mut start: Option<u64> = None;
        self.store.scan_back_indexed(id, 0, before_seq, &skip, &mut |rec| {
            if rec.seq >= before_seq || rec.dir != "mux" || rec.kind != "user_message" {
                return true;
            }
            if rec.msg.get("steer") == Some(&Value::Bool(true)) {
                return true;
            }
            opened += 1;
            start = Some(rec.seq);
            opened < turns
        })?;
        // Fewer turns than asked: the window reads to the log's start.
        let after = match start {
            Some(seq) if opened >= turns => seq.saturating_sub(1),
            _ => 0,
        };
        let page = self.events_page(id, after, before, limit, max_bytes, true, filter)?;
        let oldest = page.events.first().map(|rec| rec.seq);
        let next = if page.has_more {
            oldest
        } else if after > 0 {
            Some(after + 1)
        } else {
            None
        };
        let has_more = next.is_some_and(|seq| seq > 1);
        Ok(TurnWindow {
            page: EventPage { events: page.events, has_more },
            before: next.filter(|_| has_more),
            turns: opened.min(turns),
        })
    }
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "turn_window_tests.rs"]
mod tests;
