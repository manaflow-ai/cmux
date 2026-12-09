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
    /// person scrolls up.
    ///
    /// Uses the per-segment turn-to-byte-offset index ([`Store::turn_offsets_before`],
    /// `store/turn_index.rs`) to find the exact opening prompt `seq` of the `turns`-th newest turn
    /// before `before` by walking the turn index backward, then reads only that span in one
    /// [`Hub::events_page`] call (no overshoot on short turns, no doubling retries on long turns,
    /// no `scan_back_indexed` rescan). A turn bigger than `limit` or `max_bytes` splits; such a
    /// window ends at its oldest record, and the next read continues from there.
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
        let mut cursor = before;
        loop {
            let before_seq = cursor.unwrap_or(u64::MAX);
            // Ask for `turns + 1` turn openers so we also know immediately whether an older turn
            // precedes the window without reading past `start`.
            let offsets =
                self.store.turn_offsets_before(id, before_seq, turns.saturating_add(1))?;
            let has_earlier_turns = offsets.len() > turns;
            let start = if offsets.len() >= turns {
                offsets.get(offsets.len() - turns).map(|entry| entry.seq)
            } else {
                None
            };
            // When an older turn precedes `start`, stop the backward read right at `start - 1` so
            // we never read or parse records from earlier turns. When this is the oldest window
            // (`!has_earlier_turns`), read down to seq 0 so any pre-first-prompt records keep the
            // exact `has_more` behavior of cutting at `start`.
            let after =
                if has_earlier_turns { start.map_or(0, |seq| seq.saturating_sub(1)) } else { 0 };
            let page =
                self.events_page(id, after, cursor, limit.max(1), max_bytes, true, filter)?;
            let mut events = page.events;
            if events.is_empty() {
                // A filtered read (e.g. kinds omitting `user_message`, or a subagent filter) can
                // find zero matching records inside `[start, before_seq)` even though older turns
                // before `start` hold matching records. Step past `start` and continue.
                if let Some(seq) = start.filter(|seq| has_earlier_turns && *seq < before_seq) {
                    cursor = Some(seq);
                    continue;
                }
                return Ok(TurnWindow::default());
            }
            let mut has_more = page.has_more || has_earlier_turns;
            if let Some(seq) = start {
                let cut = events.partition_point(|rec| rec.seq < seq);
                // Keep pre-first-prompt records when the window holds nothing at or after `seq`.
                if cut < events.len() {
                    has_more |= cut > 0;
                    events.drain(..cut);
                }
            }
            let Some(oldest) = events.first().map(|rec| rec.seq) else {
                return Ok(TurnWindow::default());
            };
            // Count how many turn-opening prompts lie inside the returned window
            // `[oldest, before_seq)`.
            let opened =
                offsets.len().saturating_sub(offsets.partition_point(|entry| entry.seq < oldest));
            let next = Some(oldest).filter(|seq| has_more && *seq > 1);
            let page = EventPage { events, has_more: next.is_some() };
            return Ok(TurnWindow { page, before: next, turns: opened.min(turns) });
        }
    }

    /// The prompt that opened the turn active right before `before`
    /// (`server/requests/turn_opener.rs`): the newest non-steer `mux` `user_message` with
    /// `seq < before`, with [`Hub::display_logged`] applied.
    ///
    /// Uses [`Store::turn_offsets_before`] (`store/turn_index.rs`) to locate the exact opener via
    /// the per-segment turn index and reads only that one record via a direct forward
    /// seek. Never gives up after 16 intermediate steers and never scans the turn body or builds a
    /// `kind_index` copy.
    pub fn turn_opener_before(&self, id: &str, before: u64) -> Result<Option<EventRecord>> {
        let session = self.session_get(id);
        let mut cursor = before;
        // Walk past hidden retry/bookkeeping continuations (`auto_resume`, `cache_compact`,
        // `bg-done`) so a mid-turn page anchors to the real visible user prompt that opened the
        // logical turn.
        const BATCH: usize = 16;
        const MAX_STEPS: usize = 64;
        let mut scanned = 0usize;
        while cursor > 0 && scanned < MAX_STEPS {
            let entries = self.store.turn_offsets_before(id, cursor, BATCH)?;
            if entries.is_empty() {
                return Ok(None);
            }
            for entry in entries.iter().rev() {
                scanned += 1;
                let mut found = None;
                let after = entry.seq.saturating_sub(1);
                let may_match = |line: &[u8]| {
                    crate::store::line_head(line).is_none_or(|(seq, dir, kind)| {
                        seq > entry.seq
                            || (seq == entry.seq && dir == b"mux" && kind == b"user_message")
                    })
                };
                self.store.scan_from_offset(
                    id,
                    entry.segment,
                    entry.offset,
                    after,
                    entry.seq.saturating_add(1),
                    Some(&may_match),
                    &mut |mut rec| {
                        if rec.seq < entry.seq {
                            return true;
                        }
                        if rec.seq == entry.seq
                            && rec.dir == "mux"
                            && rec.kind == "user_message"
                            && rec.msg.get("steer") != Some(&Value::Bool(true))
                            && !crate::hub::paging::is_hidden_prompt_record(&rec.msg)
                        {
                            self.display_logged(session.as_deref(), &mut rec);
                            found = Some(rec);
                        }
                        false
                    },
                )?;
                if found.is_some() {
                    return Ok(found);
                }
                if scanned >= MAX_STEPS {
                    break;
                }
            }
            let oldest = entries.first().map(|e| e.seq).unwrap_or(0);
            if oldest >= cursor {
                break;
            }
            cursor = oldest;
        }
        Ok(None)
    }
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "turn_window_tests.rs"]
mod tests;
