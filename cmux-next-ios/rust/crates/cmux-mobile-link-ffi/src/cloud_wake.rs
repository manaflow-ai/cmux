//! Wake on intent on the phone: the phone unlocked (the app became active) with a Cloud
//! machine's chat in front, so a paused machine starts its restore before the first key.
//!
//! Every decision is the Mac's own rules (`cmux-cloud-handlers` `wake_hint`, the same
//! [`WakeHints`] ledger the Mac app asks over `cloud_handler_wake_*`): which signal counts, the
//! debounce, the per-machine cap, and the re-pause of a machine a hint woke that nobody used.
//! This module holds the process's one ledger on a monotonic clock and says each answer in
//! uniffi types. Swift only forwards the raw signal with the facts it holds, runs the resume or
//! pause these answer, and reports input from the chat's submit path.

use std::sync::{LazyLock, Mutex, MutexGuard, PoisonError};
use std::time::Instant;

use cmux_cloud_handlers::wake_hint::{self, Hint, HintDecision, IdleDecision, Outcome, Signal, WakeHints};

static WAKE_HINTS: LazyLock<Mutex<WakeHints>> = LazyLock::new(Mutex::default);
static EPOCH: LazyLock<Instant> = LazyLock::new(Instant::now);

fn ledger() -> MutexGuard<'static, WakeHints> {
    WAKE_HINTS.lock().unwrap_or_else(PoisonError::into_inner)
}

fn now_ms() -> u64 {
    u64::try_from(EPOCH.elapsed().as_millis()).unwrap_or(u64::MAX)
}

/// The wake hint's protocol version the phone sends (`WAKE_HINT_VERSION`).
#[uniffi::export]
pub fn cloud_wake_version() -> u32 {
    wake_hint::WAKE_HINT_VERSION
}

/// A hint as the phone forwards it: the raw signal (`focus`, `terminal`, `unlock`) and the
/// facts its models hold.
#[derive(Debug, Clone, uniffi::Record)]
pub struct CloudWakeHint {
    pub v: u32,
    pub machine: String,
    pub signal: String,
    /// The hidden setting (default off).
    pub enabled: bool,
    /// The phone may call Cloud (signed in).
    pub allowed: bool,
    /// The machine's status was read.
    pub loaded: bool,
    pub status: Option<String>,
}

/// What a hint does: resume the machine now, or skip it for `reason`.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct CloudWakeAnswer {
    pub resume: bool,
    pub reason: Option<String>,
}

/// How a hint wake ended, for the wake log.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct CloudWakeOutcome {
    /// `used` (input followed; `ms` from the resume's answer to it) or `false` (no input within
    /// the bound; `ms` awake).
    pub tag: String,
    pub signal: String,
    pub ms: u64,
}

/// What to do about a machine a hint woke when its idle check comes due.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Enum)]
pub enum CloudWakeIdle {
    /// Ask again this much later.
    Wait { check_after_ms: u64 },
    /// Pause it (script-originated); the wake was false.
    Pause { outcome: CloudWakeOutcome },
    /// Nothing more to do.
    Done,
}

/// Decides one hint. On `resume`, run the resume and tell [`cloud_wake_resumed`].
#[uniffi::export]
pub fn cloud_wake_hint(hint: CloudWakeHint) -> CloudWakeAnswer {
    answer(ledger().hint(&to_hint(hint), now_ms()))
}

/// The hint's resume answered; accepted: the idle check is due in the returned ms.
#[uniffi::export]
pub fn cloud_wake_resumed(machine: String, ok: bool) -> Option<u64> {
    ledger().resumed(&machine, ok, now_ms())
}

/// The person used `machine` (sent a prompt in its chat): a hint wake it had is `used`, once.
#[uniffi::export]
pub fn cloud_wake_input(machine: String) -> Option<CloudWakeOutcome> {
    ledger().input(&machine, now_ms()).map(outcome)
}

/// The idle check of a machine a hint woke, with its status now.
#[uniffi::export]
pub fn cloud_wake_idle(machine: String, status: Option<String>) -> CloudWakeIdle {
    idle(ledger().idle(&machine, status.as_deref(), now_ms()))
}

fn to_hint(hint: CloudWakeHint) -> Hint {
    // The raw name as the Mac's page sends it; an unknown one is the rules' `unknownSignal`.
    let signal = serde_json::from_value::<Signal>(serde_json::Value::String(hint.signal)).ok();
    Hint {
        v: hint.v,
        machine: hint.machine,
        signal,
        enabled: hint.enabled,
        allowed: hint.allowed,
        loaded: hint.loaded,
        status: hint.status,
        // Fields the iPhone does not send yet (`readsWithoutWake`, RFD 0144 piece 2) take the
        // value an absent JSON field gets, so the hint wakes as before and a new field never
        // breaks this crate's build.
        ..Hint::default()
    }
}

fn answer(decision: HintDecision) -> CloudWakeAnswer {
    match decision {
        HintDecision::Resume => CloudWakeAnswer { resume: true, reason: None },
        HintDecision::Skip(reason) => CloudWakeAnswer { resume: false, reason: Some(reason.to_owned()) },
    }
}

fn signal_name(signal: Signal) -> String {
    serde_json::to_value(signal).ok().and_then(|value| value.as_str().map(str::to_owned)).unwrap_or_default()
}

fn outcome(outcome: Outcome) -> CloudWakeOutcome {
    match outcome {
        Outcome::Used { signal, lead_ms } => {
            CloudWakeOutcome { tag: "used".into(), signal: signal_name(signal), ms: lead_ms }
        }
        Outcome::False { signal, awake_ms } => {
            CloudWakeOutcome { tag: "false".into(), signal: signal_name(signal), ms: awake_ms }
        }
    }
}

fn idle(decision: IdleDecision) -> CloudWakeIdle {
    match decision {
        IdleDecision::Wait { check_after_ms } => CloudWakeIdle::Wait { check_after_ms },
        IdleDecision::Pause { outcome: ended } => CloudWakeIdle::Pause { outcome: outcome(ended) },
        IdleDecision::Done => CloudWakeIdle::Done,
    }
}

#[cfg(test)]
#[path = "cloud_wake_tests.rs"]
mod tests;
