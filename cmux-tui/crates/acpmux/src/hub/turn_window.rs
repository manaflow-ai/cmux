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
    /// person scrolls up. It reads the newest records before `before` that `max_bytes` allows, a
    /// few at first and twice as many until they hold `turns` turns or reach `limit`, reads the
    /// log's copies of the prompts in that span (`store/kind_index.rs`, as [`Hub::prompt_index`]
    /// does), and starts the window at the
    /// `turns`-th prompt that opens a turn, so one read costs the window, never the chat:
    /// opening a chat of 7.5M records read and sent the same newest page as one of a thousand
    /// only after the app had walked back turn by turn, page by page (Leo, 2026-11-30: "the
    /// mango gui chat is just insanely slow"). A turn bigger than the page bounds allow splits;
    /// such a window ends at its oldest record, and the next read goes on from there.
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
        // The newest records before `before`, a few at first and twice as many each time the
        // span holds fewer than `turns` turn starts, up to `limit`: a read costs the window it
        // returns (at most twice it), never `limit` records or the chat.
        let skip = |dir: &[u8], kind: &[u8]| dir != b"mux" || kind != b"user_message";
        let mut take = (turns * 64).clamp(64, limit.max(1));
        let (page, opened, start) = loop {
            let page = self.events_page(id, 0, before, take, max_bytes, true, filter)?;
            let Some(oldest) = page.events.first().map(|rec| rec.seq) else {
                return Ok(TurnWindow::default());
            };
            // The prompts that open a turn in the page's span, newest first, from the log's
            // copies of them: the `turns`-th is where the window starts.
            let mut opened = 0usize;
            let mut start: Option<u64> = None;
            self.store.scan_back_indexed(id, oldest - 1, before_seq, &skip, &mut |rec| {
                if rec.seq >= before_seq || rec.seq < oldest {
                    return rec.seq >= oldest;
                }
                if rec.dir != "mux" || rec.kind != "user_message" {
                    return true;
                }
                if rec.msg.get("steer") == Some(&Value::Bool(true)) {
                    return true;
                }
                opened += 1;
                start = Some(rec.seq);
                opened < turns
            })?;
            // Enough turns, the log's start, the byte bound, or `limit`: this page is the window.
            let bounded = page.events.len() < take;
            if opened >= turns || !page.has_more || bounded || take >= limit {
                break (page, opened, start);
            }
            take = (take * 2).min(limit);
        };
        let mut events = page.events;
        let mut has_more = page.has_more;
        if let Some(seq) = start.filter(|_| opened >= turns) {
            let cut = events.partition_point(|rec| rec.seq < seq);
            has_more |= cut > 0;
            events.drain(..cut);
        }
        let next = events.first().map(|rec| rec.seq).filter(|seq| has_more && *seq > 1);
        let page = EventPage { events, has_more: next.is_some() };
        Ok(TurnWindow { page, before: next, turns: opened.min(turns) })
    }
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "turn_window_tests.rs"]
mod tests;
