//! Test-only hooks on the overlay: hold the next mutation at its gate.

use std::sync::PoisonError;
use std::sync::mpsc::{Receiver, Sender, channel};

use super::{MutationGate, Overlay, TestMutationPause};

impl MutationGate {
    #[cfg_attr(not(target_os = "linux"), allow(dead_code))]
    fn pause_next(&self) -> (Receiver<()>, Sender<()>) {
        let (entered, entered_rx) = channel();
        let (release_tx, release) = channel();
        *self.pause.lock().unwrap_or_else(PoisonError::into_inner) =
            Some(TestMutationPause { entered, release });
        (entered_rx, release_tx)
    }
}

impl Overlay {
    #[cfg_attr(not(target_os = "linux"), allow(dead_code))]
    pub(crate) fn pause_next_mutation(&self) -> (Receiver<()>, Sender<()>) {
        self.mutation.pause_next()
    }
}
