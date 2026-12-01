//! Telling a caller why its work machine stopped answering (RFD 0144: the agent's machine is
//! separate from the machine it works on, so a work machine that runs out of memory, fills its
//! disk or wedges must leave the agent alive and told why, and no command may hang silently).
//!
//! The host watches every guest call in flight (see `Host::guest`): it checks the machine's
//! Firecracker is still there and pings the guest agent on a second vsock connection. A
//! Firecracker that is gone, or a guest that misses [`WATCHDOG_STRIKES`] pings in a row, ends the
//! call at once with [`Lost`]: a reason ([`LostReason`]), a sentence for the agent, and the tail
//! of the guest's console. The machine keeps that record until it is deleted or replaced, so
//! every later call answers with the same reason in milliseconds instead of hanging.

use std::time::Duration;

use serde::{Deserialize, Serialize};

use crate::proto::GuestHealth;

/// How often the watchdog checks a machine with a guest call in flight.
pub const WATCHDOG_INTERVAL: Duration = Duration::from_secs(2);
/// How long one watchdog ping may take before it counts as missed.
pub const WATCHDOG_PING_TIMEOUT: Duration = Duration::from_secs(3);
/// Missed pings in a row before a machine is called wedged: about 5 x (2 + 3) = 25 s at most of
/// silence, against a ping that answers in milliseconds on a healthy guest.
pub const WATCHDOG_STRIKES: u32 = 5;

/// Free memory under this share of the total, at the last ping, reads as out of memory.
const LOW_MEMORY_PERMILLE: u64 = 20;
/// Free root disk under this share (or under 16 MiB), at the last ping, reads as disk full.
const LOW_DISK_PERMILLE: u64 = 5;
const LOW_DISK_KIB: u64 = 16 * 1024;

/// Bytes of console kept with a [`Lost`] record.
pub const CONSOLE_TAIL_BYTES: usize = 4000;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum LostReason {
    /// The guest ran out of memory: its kernel's OOM killer fired, or memory was nearly gone at
    /// the last ping before it went silent.
    Oom,
    /// The guest's root disk was full.
    DiskFull,
    /// The guest stopped answering while its VM process stayed up (a hung kernel, a fork bomb,
    /// thrashing).
    Wedged,
    /// The VM process ended (a kernel panic, a power-off) for a reason the console does not name.
    Crashed,
}

impl LostReason {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Oom => "oom",
            Self::DiskFull => "disk_full",
            Self::Wedged => "wedged",
            Self::Crashed => "crashed",
        }
    }

    fn words(self) -> &'static str {
        match self {
            Self::Oom => "ran out of memory",
            Self::DiskFull => "filled its disk",
            Self::Wedged => "stopped answering",
            Self::Crashed => "crashed",
        }
    }
}

/// What the watchdog saw.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Symptom {
    /// The machine's Firecracker is gone.
    ProcessGone,
    /// Firecracker is up but the guest agent missed every ping for the strike window.
    Unresponsive,
}

/// A work machine the host has given up on, kept on the machine until it is deleted or replaced.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Lost {
    pub reason: LostReason,
    /// One sentence for the agent: what happened and what to do.
    pub message: String,
    pub at_unix_ms: u64,
    /// Guest memory and disk at the last ping that answered, when one did.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub last_health: Option<GuestHealth>,
    #[serde(default)]
    pub console_tail: String,
}

impl Lost {
    pub fn new(
        id: &str,
        symptom: Symptom,
        console: &str,
        last_health: Option<GuestHealth>,
        at_unix_ms: u64,
    ) -> Self {
        let reason = classify(symptom, console, last_health.as_ref());
        let seen = match symptom {
            Symptom::ProcessGone => "its VM process ended",
            Symptom::Unresponsive => "its guest missed every health ping for about 25 s",
        };
        let message = format!(
            "work machine {id} {} ({seen}); the command did not finish and the machine is \
             unusable. Your session is fine. POST /v1/machines/{id}/replace gives a new machine \
             of the same image{}.",
            reason.words(),
            if reason == LostReason::Oom { " with twice the memory" } else { "" },
        );
        let start = console.len().saturating_sub(CONSOLE_TAIL_BYTES);
        let start = (start..console.len()).find(|i| console.is_char_boundary(*i)).unwrap_or(0);
        Self {
            reason,
            message,
            at_unix_ms,
            last_health,
            console_tail: console.get(start..).unwrap_or_default().to_owned(),
        }
    }
}

/// Why a machine was lost: the console first (the kernel names an OOM or a full disk), then
/// memory and disk at the last ping, then what the watchdog saw.
pub fn classify(symptom: Symptom, console: &str, last: Option<&GuestHealth>) -> LostReason {
    if let Some(r) = classify_console(console) {
        return r;
    }
    if let Some(h) = last {
        if h.low_memory() {
            return LostReason::Oom;
        }
        if h.low_disk() {
            return LostReason::DiskFull;
        }
    }
    match symptom {
        Symptom::ProcessGone => LostReason::Crashed,
        Symptom::Unresponsive => LostReason::Wedged,
    }
}

/// What the guest kernel's console says about how it died, when it says so.
pub fn classify_console(console: &str) -> Option<LostReason> {
    // Only the end matters: a guest that recovered from an old OOM kill and then panicked for
    // another reason should not read as out of memory from a line an hour old.
    let start = console.len().saturating_sub(16 * 1024);
    let start = (start..console.len()).find(|i| console.is_char_boundary(*i)).unwrap_or(0);
    let tail = console.get(start..).unwrap_or_default();
    let oom =
        ["Out of memory", "oom-kill:", "invoked oom-killer", "System is deadlocked on memory"];
    if oom.iter().any(|p| tail.contains(p)) {
        return Some(LostReason::Oom);
    }
    let disk = ["No space left on device", "ENOSPC"];
    if disk.iter().any(|p| tail.contains(p)) {
        return Some(LostReason::DiskFull);
    }
    None
}

impl GuestHealth {
    pub fn low_memory(&self) -> bool {
        self.mem_total_kib > 0
            && self.mem_available_kib * 1000 < self.mem_total_kib * LOW_MEMORY_PERMILLE
    }

    pub fn low_disk(&self) -> bool {
        self.root_total_kib > 0
            && (self.root_free_kib < LOW_DISK_KIB
                || self.root_free_kib * 1000 < self.root_total_kib * LOW_DISK_PERMILLE)
    }
}

/// Facts a finished exec carries back so the agent is told why it failed, not only that it did.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct ExecFacts {
    /// The signal that ended the process, when one did.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub signal: Option<i32>,
    /// The guest kernel's OOM killer fired while the command ran.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub oom_killed: bool,
    /// The guest's root disk was full when the command ended.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub disk_full: bool,
    /// One sentence for the agent, when one of the above holds.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub note: Option<String>,
}

impl ExecFacts {
    pub fn new(signal: Option<i32>, oom_killed: bool, disk_full: bool, stderr: &[u8]) -> Self {
        let disk_full = disk_full || stderr.windows(23).any(|w| w == b"No space left on device");
        let note = if oom_killed {
            Some(
                "the work machine ran out of memory and its kernel killed a process of this \
                 command; rerun it on a machine with more memory (POST .../replace doubles it)"
                    .to_owned(),
            )
        } else if disk_full {
            Some(
                "the work machine's disk is full; free space (build output, caches) or replace \
                 the machine"
                    .to_owned(),
            )
        } else {
            signal.map(|s| format!("the command was ended by signal {s}"))
        };
        Self { signal, oom_killed, disk_full, note }
    }

    pub fn is_empty(&self) -> bool {
        *self == Self::default()
    }
}

#[cfg(test)]
#[path = "health_tests.rs"]
mod tests;
