//! Hookable log-read pass observer for `store/forward_scan.rs` (`acpmux::perf_watch`).

use std::sync::OnceLock;
use std::time::{Duration, Instant};

type LogPassHook = (fn() -> bool, fn(&str, u64, u64, bool, Duration));

static HOOK: OnceLock<LogPassHook> = OnceLock::new();

/// Register `acpmux::perf_watch`'s global observer hooks.
pub fn register_log_pass_hook(is_on: fn() -> bool, on_read: fn(&str, u64, u64, bool, Duration)) {
    let _ = HOOK.set((is_on, on_read));
}

/// One pass over a chat's log: made only while on, reported to `Watch::log_read` when it is
/// dropped, so every early return of a scan reports it too.
pub struct LogPass {
    started: Instant,
    chat: String,
    whole: bool,
    records: u64,
    bytes: u64,
}

impl LogPass {
    /// A pass over `chat`'s log; `whole` when it reads from the first record.
    #[inline]
    pub fn start(chat: &str, whole: bool) -> Option<Self> {
        let (is_on, _) = HOOK.get()?;
        is_on().then(|| Self {
            started: Instant::now(),
            chat: chat.to_owned(),
            whole,
            records: 0,
            bytes: 0,
        })
    }

    /// One line of `len` bytes read.
    #[inline]
    pub fn line(pass: &mut Option<Self>, len: usize) {
        if let Some(pass) = pass {
            pass.records = pass.records.saturating_add(1);
            pass.bytes = pass.bytes.saturating_add(u64::try_from(len).unwrap_or(u64::MAX));
        }
    }
}

impl Drop for LogPass {
    fn drop(&mut self) {
        if let Some((_, on_read)) = HOOK.get() {
            on_read(&self.chat, self.records, self.bytes, self.whole, self.started.elapsed());
        }
    }
}
