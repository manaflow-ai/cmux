//! Explicit wakeup latch shared by terminal-stream and exit waiters.

use std::sync::{Condvar, Mutex};
use std::time::Instant;

pub struct ResourceWaitWake {
    pub notified: Mutex<bool>,
    pub changed: Condvar,
}

impl Default for ResourceWaitWake {
    fn default() -> Self {
        Self { notified: Mutex::new(false), changed: Condvar::new() }
    }
}

impl ResourceWaitWake {
    pub fn notify(&self) {
        let mut notified = self.notified.lock().unwrap_or_else(|e| e.into_inner());
        *notified = true;
        self.changed.notify_all();
    }

    /// Returns true for an explicit wake and false when the deadline expires.
    pub fn wait_until(&self, deadline: Option<Instant>) -> bool {
        let mut notified = self.notified.lock().unwrap_or_else(|e| e.into_inner());
        while !*notified {
            match deadline {
                Some(deadline) => {
                    let Some(remaining) = deadline.checked_duration_since(Instant::now()) else {
                        return false;
                    };
                    let (next, timeout) = self
                        .changed
                        .wait_timeout(notified, remaining)
                        .unwrap_or_else(|e| e.into_inner());
                    notified = next;
                    if timeout.timed_out() && !*notified {
                        return false;
                    }
                }
                None => notified = self.changed.wait(notified).unwrap_or_else(|e| e.into_inner()),
            }
        }
        true
    }
}
