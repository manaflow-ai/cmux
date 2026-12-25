//! Event-driven stop handle for [`crate::machine::MachineUpdateStream`].
//!
//! Wraps the stream's `AtomicBool` flag with an optional one-shot wake callback so setting
//! `store(true, ...)` wakes blocked provider/overlay workers immediately instead of relying on
//! 250 ms polling loops.

use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};

type WakeCallback = Box<dyn FnOnce() + Send>;

#[derive(Clone)]
pub(crate) struct MachineUpdateStop {
    flag: Arc<AtomicBool>,
    wake: Arc<Mutex<Option<WakeCallback>>>,
}

impl MachineUpdateStop {
    pub(crate) fn from_flag(flag: Arc<AtomicBool>) -> Self {
        Self { flag, wake: Arc::new(Mutex::new(None)) }
    }

    pub(crate) fn set_wake(&self, wake: impl FnOnce() + Send + 'static) {
        if self.flag.load(Ordering::Acquire) {
            wake();
            return;
        }
        let mut slot = self.wake.lock().unwrap_or_else(|e| e.into_inner());
        if self.flag.load(Ordering::Acquire) {
            drop(slot);
            wake();
            return;
        }
        *slot = Some(Box::new(wake));
    }

    pub(crate) fn store(&self, value: bool, ordering: Ordering) {
        self.flag.store(value, ordering);
        if value {
            let wake = self.wake.lock().unwrap_or_else(|e| e.into_inner()).take();
            if let Some(wake) = wake {
                wake();
            }
        }
    }

    pub(crate) fn load(&self, ordering: Ordering) -> bool {
        self.flag.load(ordering)
    }
}
