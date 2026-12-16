//! Hidden terminal replay retention for the phone's grid reclaim.
//!
//! The state machine is shared with the Mac-side terminal projection crate;
//! this module only converts its events to the phone's UniFFI types.

use std::sync::{Mutex, MutexGuard, PoisonError};

use cmux_terminal_projection::reclaim::{Event, Grid, ReclaimHold};

/// A terminal grid, columns by rows.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Record)]
pub struct TerminalReclaimGrid {
    pub columns: i32,
    pub rows: i32,
}

/// An event retained while a hidden terminal reclaims its grid.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Enum)]
pub enum TerminalReclaimEvent {
    Output { data: Vec<u8> },
    AlternateScreen { on: bool },
    HostGrid { grid: TerminalReclaimGrid },
}

impl From<TerminalReclaimGrid> for Grid {
    fn from(value: TerminalReclaimGrid) -> Self {
        Self {
            columns: value.columns,
            rows: value.rows,
        }
    }
}

impl From<Grid> for TerminalReclaimGrid {
    fn from(value: Grid) -> Self {
        Self {
            columns: value.columns,
            rows: value.rows,
        }
    }
}

impl From<TerminalReclaimEvent> for Event {
    fn from(value: TerminalReclaimEvent) -> Self {
        match value {
            TerminalReclaimEvent::Output { data } => Self::Output(data),
            TerminalReclaimEvent::AlternateScreen { on } => Self::AlternateScreen(on),
            TerminalReclaimEvent::HostGrid { grid } => Self::HostGrid(grid.into()),
        }
    }
}

impl From<Event> for TerminalReclaimEvent {
    fn from(value: Event) -> Self {
        match value {
            Event::Output(data) => Self::Output { data },
            Event::AlternateScreen(on) => Self::AlternateScreen { on },
            Event::HostGrid(grid) => Self::HostGrid { grid: grid.into() },
        }
    }
}

fn events(values: Vec<Event>) -> Vec<TerminalReclaimEvent> {
    values.into_iter().map(Into::into).collect()
}

/// One terminal's hidden replay hold.
#[derive(uniffi::Object)]
pub struct TerminalReclaimEngine {
    hold: Mutex<ReclaimHold>,
}

impl TerminalReclaimEngine {
    fn hold(&self) -> MutexGuard<'_, ReclaimHold> {
        self.hold.lock().unwrap_or_else(PoisonError::into_inner)
    }
}

#[uniffi::export]
impl TerminalReclaimEngine {
    #[uniffi::constructor]
    pub fn new() -> Self {
        Self {
            hold: Mutex::new(ReclaimHold::default()),
        }
    }

    /// Whether events are currently retained.
    pub fn is_holding(&self) -> bool {
        self.hold().is_holding()
    }

    /// The retained events, in order.
    pub fn held(&self) -> Option<Vec<TerminalReclaimEvent>> {
        self.hold()
            .held()
            .map(|held| held.iter().cloned().map(Into::into).collect())
    }

    /// The alternate-screen state last shown to the terminal surface.
    pub fn shown_alternate(&self) -> bool {
        self.hold().shown_alternate()
    }

    /// Feeds one session event and returns events to show immediately.
    pub fn take(
        &self,
        event: TerminalReclaimEvent,
        claims: bool,
        phone_grid: Option<TerminalReclaimGrid>,
        alternate: bool,
    ) -> Vec<TerminalReclaimEvent> {
        let mut hold = self.hold();
        events(hold.take(
            event.into(),
            claims,
            phone_grid.map(Into::into),
            alternate,
        ))
    }

    /// Releases retained events, optionally superseding them from a grid.
    pub fn release(&self, grid: Option<TerminalReclaimGrid>) -> Vec<TerminalReclaimEvent> {
        events(self.hold().release(grid.map(Into::into)))
    }

    /// Starts a new stream replay while retaining the current held grid.
    pub fn restart(&self, alternate: bool) {
        self.hold().restart(alternate);
    }
}
