//! Whether a person uses a session, which is what may start a paused machine again.
//!
//! A frame sent is no sign of it: a session's programs send by themselves all day. Whoever reads
//! what a person does says so ([`ClientConnection::person_acts`]); by default nothing counts.

use std::sync::{Mutex, PoisonError};
use std::time::Duration;

use tokio::time::Instant;

use super::ClientConnection;

/// A person who acted this shortly before the link dropped was using it.
const IN_USE_FOR: Duration = Duration::from_secs(10);

/// When a person last acted on a session, if one did.
#[derive(Default)]
pub(super) struct LastAct(Mutex<Option<Instant>>);

impl LastAct {
    fn now(&self) {
        *self.0.lock().unwrap_or_else(PoisonError::into_inner) = Some(Instant::now());
    }

    /// Whether a person acted shortly before `dropped`, or since.
    pub(super) fn around(&self, dropped: Instant) -> bool {
        self.0
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .is_some_and(|at| at + IN_USE_FOR > dropped)
    }
}

impl ClientConnection {
    /// A person acts on this session now: something they type or paste, a click, a message. Said
    /// before what they did is sent, so a redial that send begins counts as theirs.
    pub fn person_acts(&self) {
        self.person_acted.now();
    }
}
