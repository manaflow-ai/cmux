//! Always-on counters of the chat packs (`hub/transfer_history.rs`, `hub/pack_as_it_grows.rs`,
//! `hub/compaction_outline.rs`): how many packs ran, how many found nothing to do, how many
//! bytes of log lines they rendered, how many checked a pack against the whole log, and the CPU
//! time the packing threads spent. Read by `_acpmux/perf {op: "pack"}`, so a perf doctor run shows
//! the same number before and after a change to the packs.
//!
//! Leo, 2026-11-30: his computer was lagging badly, and the app has plenty of room to go before
//! it is immaculately performant. A profile of his daemon had two packing threads at a whole
//! core each, re-rendering chats' whole logs that had not changed.
//!
//! A few relaxed atomic adds per pack, never per line; nothing waits on them.

use serde_json::{Value, json};
use std::sync::atomic::{AtomicU64, Ordering::Relaxed};

/// Packs run (`pack_through`, a seal of a growing chat).
pub static PACKS: AtomicU64 = AtomicU64::new(0);
/// Of [`PACKS`], those that found the pack already through the asked seq and did nothing.
pub static PACKS_UNCHANGED: AtomicU64 = AtomicU64::new(0);
/// Passes over a chat's whole log: a check of its pack's sealed segments (no trust held) or a
/// whole pack.
pub static WHOLE_CHECKS: AtomicU64 = AtomicU64::new(0);
/// Bytes of log lines rendered for a pack or its check.
pub static RENDERED_BYTES: AtomicU64 = AtomicU64::new(0);
/// Lines rendered, and of them those whose message was parsed and written again (the rest
/// are copied as the log holds them).
pub static RENDERED_LINES: AtomicU64 = AtomicU64::new(0);
pub static REWRITTEN_LINES: AtomicU64 = AtomicU64::new(0);
/// CPU time of the threads while they packed, in microseconds.
pub static CPU_US: AtomicU64 = AtomicU64::new(0);

/// The calling thread's CPU time, in microseconds (0 where it cannot be read).
pub fn thread_cpu_us() -> u64 {
    let mut ts = libc::timespec { tv_sec: 0, tv_nsec: 0 };
    // SAFETY: `ts` is a valid timespec for the call to fill.
    let ok = unsafe { libc::clock_gettime(libc::CLOCK_THREAD_CPUTIME_ID, &mut ts) } == 0;
    if !ok {
        return 0;
    }
    let secs = u64::try_from(ts.tv_sec).unwrap_or(0);
    let nanos = u64::try_from(ts.tv_nsec).unwrap_or(0);
    secs.saturating_mul(1_000_000).saturating_add(nanos / 1_000)
}

/// Counts one pack and, when dropped, adds the thread's CPU time since it was made to
/// [`CPU_US`]. A pack inside another (a seal that packs through) is not counted twice: only
/// the outermost one on a thread counts.
pub struct PackTimer {
    started: Option<u64>,
}

thread_local! {
    static DEPTH: std::cell::Cell<u32> = const { std::cell::Cell::new(0) };
}

impl PackTimer {
    pub fn start() -> Self {
        let outer = DEPTH.with(|d| {
            let n = d.get();
            d.set(n + 1);
            n == 0
        });
        if outer {
            PACKS.fetch_add(1, Relaxed);
        }
        Self { started: outer.then(thread_cpu_us) }
    }
}

impl Drop for PackTimer {
    fn drop(&mut self) {
        DEPTH.with(|d| d.set(d.get().saturating_sub(1)));
        if let Some(started) = self.started {
            CPU_US.fetch_add(thread_cpu_us().saturating_sub(started), Relaxed);
        }
    }
}

/// The counters as `_acpmux/perf {op: "pack"}` answers them.
pub fn read() -> Value {
    json!({
        "packs": PACKS.load(Relaxed),
        "packsUnchanged": PACKS_UNCHANGED.load(Relaxed),
        "wholeChecks": WHOLE_CHECKS.load(Relaxed),
        "renderedBytes": RENDERED_BYTES.load(Relaxed),
        "renderedLines": RENDERED_LINES.load(Relaxed),
        "rewrittenLines": REWRITTEN_LINES.load(Relaxed),
        "cpuMs": CPU_US.load(Relaxed) / 1_000,
    })
}
