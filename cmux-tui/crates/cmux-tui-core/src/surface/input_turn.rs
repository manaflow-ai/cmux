//! Whose turn it is at a new prompt: a person's input, or the daemon's resume.
//!
//! A resume reads the screen, finds the prompt empty and writes a command with
//! Return. A key that reached the terminal between the two would be submitted
//! with it. So every client's input is counted here before it is written
//! ([`Surface::note_input_starts`]), and a resume is written only while no
//! input came since it looked ([`Surface::write_before_input`]). Input that
//! comes during that write is counted, and so written, after it.

use std::sync::{Mutex, PoisonError};

use super::super::input::InputTaken;
use super::super::*;

/// How often a client's input started on this terminal.
#[derive(Default)]
pub(crate) struct InputTurn {
    started: Mutex<u64>,
}

impl InputTurn {
    fn starts(&self) {
        let mut started = self.started.lock().unwrap_or_else(PoisonError::into_inner);
        *started = started.saturating_add(1);
    }

    fn count(&self) -> u64 {
        *self.started.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// Runs `write` unless input started after `seen` was counted; input that
    /// starts now waits for it.
    fn unless_moved<T>(&self, seen: u64, write: impl FnOnce() -> T) -> Option<T> {
        let started = self.started.lock().unwrap_or_else(PoisonError::into_inner);
        (*started == seen).then(write)
    }
}

impl Surface {
    /// A client's input is about to be written to this terminal.
    pub(crate) fn note_input_starts(&self) {
        if let Some(pty) = self.as_pty() {
            pty.input_port.turn.starts();
        }
    }

    /// How often a client's input started, for [`Self::write_before_input`].
    pub(crate) fn input_starts(&self) -> u64 {
        self.as_pty().map_or(0, |pty| pty.input_port.turn.count())
    }

    /// Writes `bytes` ahead of any input not counted in `seen`; `None`, with
    /// nothing written, when such input started already. On the input lane only
    /// taking the bytes keeps input waiting, not their write to the host.
    pub(crate) fn write_before_input(
        &self,
        seen: u64,
        bytes: &[u8],
        before_write: impl FnOnce(),
    ) -> Option<std::io::Result<()>> {
        let Some(pty) = self.as_pty() else { return Some(self.write_bytes(bytes)) };
        let taken = pty.input_port.turn.unless_moved(seen, || {
            before_write();
            self.take_bytes(bytes)
        })?;
        Some(taken.and_then(InputTaken::written))
    }
}
