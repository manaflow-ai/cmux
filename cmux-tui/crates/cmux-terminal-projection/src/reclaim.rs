//! Hold a terminal's host-grid replay while a hidden phone reclaims its grid.
//!
//! The phone knows the grid it is about to claim, so it can discard the
//! host-grid replay when that claim succeeds instead of drawing the same
//! terminal twice. The state machine is portable; the iOS FFI only converts
//! its events to the phone session's types.

/// How long a claim may take to bring the phone's grid back.
pub const RECLAIM_WAIT_MS: u64 = 1_500;
/// The most output bytes held before the stream is shown in order.
pub const MAX_BYTES: usize = 8 << 20;

/// A terminal grid, columns by rows.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Grid {
    pub columns: i32,
    pub rows: i32,
}

/// An event that can be held during a reclaim.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Event {
    Output(Vec<u8>),
    AlternateScreen(bool),
    HostGrid(Grid),
}

/// The hidden terminal replay hold.
#[derive(Debug, Default)]
pub struct ReclaimHold {
    held: Option<Vec<Event>>,
    held_bytes: usize,
    held_grid: Option<Grid>,
    shown_alternate: bool,
}

impl ReclaimHold {
    pub fn is_holding(&self) -> bool {
        self.held.is_some()
    }

    pub fn held(&self) -> Option<&[Event]> {
        self.held.as_deref()
    }

    pub fn shown_alternate(&self) -> bool {
        self.shown_alternate
    }

    /// Takes an event and returns the events that should be shown now.
    pub fn take(
        &mut self,
        event: Event,
        claims: bool,
        phone_grid: Option<Grid>,
        alternate: bool,
    ) -> Vec<Event> {
        let Some(mut events) = self.held.take() else {
            if let Event::HostGrid(grid) = event
                && !claims
                && phone_grid.is_some_and(|phone| phone != grid)
            {
                self.held = Some(vec![event]);
                self.held_grid = Some(grid);
                self.held_bytes = 0;
                return Vec::new();
            }
            return self.shown(vec![event]);
        };

        if let Event::HostGrid(grid) = event
            && claims
            && phone_grid == Some(grid)
        {
            self.held_grid = None;
            self.held_bytes = 0;
            let mut output = Vec::new();
            if alternate != self.shown_alternate {
                output.push(Event::AlternateScreen(alternate));
            }
            output.push(Event::HostGrid(grid));
            output.push(Event::Output(b"\x1bc".to_vec()));
            return self.shown(output);
        }

        match &event {
            Event::HostGrid(grid) => self.held_grid = Some(*grid),
            Event::Output(data) => self.held_bytes += data.len(),
            Event::AlternateScreen(_) => {}
        }
        events.push(event);
        self.held = Some(events);
        if self.held_bytes > MAX_BYTES { self.release(None) } else { Vec::new() }
    }

    /// Releases the held events. When `grid` is supplied, the latest matching
    /// host-grid replay supersedes everything before it.
    pub fn release(&mut self, grid: Option<Grid>) -> Vec<Event> {
        let Some(mut events) = self.held.take() else { return Vec::new() };

        if let Some(grid) = grid
            && let Some(start) = events.iter().rposition(
                |event| matches!(event, Event::HostGrid(event_grid) if *event_grid == grid),
            )
            && start > 0
        {
            let mut alternate = self.shown_alternate;
            for event in events.iter().take(start) {
                if let Event::AlternateScreen(on) = event {
                    alternate = *on;
                }
            }
            events = events.split_off(start);
            events.insert(1, Event::Output(b"\x1bc".to_vec()));
            if alternate != self.shown_alternate {
                events.insert(0, Event::AlternateScreen(alternate));
            }
        }

        self.held_grid = None;
        self.held_bytes = 0;
        self.shown(events)
    }

    /// Starts a new stream replay while retaining the held grid and screen
    /// state already known to the phone.
    pub fn restart(&mut self, alternate: bool) {
        if self.held.is_none() {
            return;
        }
        let mut kept = Vec::new();
        if let Some(grid) = self.held_grid {
            kept.push(Event::HostGrid(grid));
        }
        if alternate != self.shown_alternate {
            kept.push(Event::AlternateScreen(alternate));
        }
        self.held = Some(kept);
        self.held_bytes = 0;
    }

    fn shown(&mut self, events: Vec<Event>) -> Vec<Event> {
        for event in &events {
            if let Event::AlternateScreen(on) = event {
                self.shown_alternate = *on;
            }
        }
        events
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const PHONE: Grid = Grid { columns: 50, rows: 20 };
    const WIDE: Grid = Grid { columns: 120, rows: 40 };

    fn output(text: &str) -> Event {
        Event::Output(text.as_bytes().to_vec())
    }

    #[test]
    fn hidden_build_log_is_never_held_past_cap() {
        let mut hold = ReclaimHold::default();
        assert!(hold.take(Event::HostGrid(WIDE), false, Some(PHONE), false).is_empty());
        let chunk = vec![b'A'; 1 << 20];
        let mut shown = Vec::new();
        for _ in 0..9 {
            shown = hold.take(Event::Output(chunk.clone()), false, Some(PHONE), false);
            if !shown.is_empty() {
                break;
            }
        }
        assert!(!hold.is_holding());
        assert_eq!(shown.first(), Some(&Event::HostGrid(WIDE)));
        assert_eq!(shown.len(), 10);
    }

    #[test]
    fn without_a_measured_grid_nothing_is_held() {
        let mut hold = ReclaimHold::default();
        let event = Event::HostGrid(WIDE);
        assert_eq!(hold.take(event.clone(), false, None, false), vec![event]);
        assert!(!hold.is_holding());
    }

    #[test]
    fn reattach_supersedes_old_bytes_but_keeps_the_grid() {
        let mut hold = ReclaimHold::default();
        hold.take(Event::HostGrid(WIDE), false, Some(PHONE), false);
        hold.take(output("old"), false, Some(PHONE), false);
        hold.restart(false);
        assert_eq!(hold.held(), Some([Event::HostGrid(WIDE)].as_slice()));
        hold.take(Event::Output(b"\x1bc".to_vec()), false, Some(PHONE), false);
        assert_eq!(
            hold.release(None),
            vec![Event::HostGrid(WIDE), Event::Output(b"\x1bc".to_vec())]
        );
    }

    #[test]
    fn released_at_the_phone_grid_keeps_only_the_current_replay() {
        let mut hold = ReclaimHold::default();
        hold.take(Event::HostGrid(WIDE), false, Some(PHONE), false);
        hold.take(Event::AlternateScreen(true), false, Some(PHONE), true);
        hold.take(output("wide"), false, Some(PHONE), true);
        hold.take(Event::HostGrid(PHONE), false, Some(PHONE), true);
        hold.take(output("narrow"), false, Some(PHONE), true);
        assert_eq!(
            hold.release(Some(PHONE)),
            vec![
                Event::AlternateScreen(true),
                Event::HostGrid(PHONE),
                Event::Output(b"\x1bc".to_vec()),
                output("narrow"),
            ]
        );
    }

    #[test]
    fn a_claim_at_the_phone_grid_supersedes_the_hold() {
        let mut hold = ReclaimHold::default();
        hold.take(Event::HostGrid(WIDE), false, Some(PHONE), false);
        hold.take(output("wide"), false, Some(PHONE), false);
        assert_eq!(
            hold.take(Event::HostGrid(PHONE), true, Some(PHONE), false),
            vec![Event::HostGrid(PHONE), Event::Output(b"\x1bc".to_vec())]
        );
        assert!(!hold.is_holding());
    }

    #[test]
    fn a_claim_reconciles_the_alternate_screen_state() {
        let mut hold = ReclaimHold::default();
        hold.take(Event::HostGrid(WIDE), false, Some(PHONE), false);
        hold.take(Event::AlternateScreen(true), false, Some(PHONE), true);

        assert_eq!(
            hold.take(Event::HostGrid(PHONE), true, Some(PHONE), true),
            vec![
                Event::AlternateScreen(true),
                Event::HostGrid(PHONE),
                Event::Output(b"\x1bc".to_vec()),
            ]
        );
        assert!(hold.shown_alternate());
    }
}
