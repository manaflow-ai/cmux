//! `dev.faults`: a slow, failing or stalled daemon on demand, so the app's client takes its retry
//! and timeout paths while a person watches (the Dev Knobs' Daemon section, cmux-config
//! `dev_knobs.rs`; Leo, 2026-12-10: "really easy to run through some debug/dev build specific
//! settings that would be useful, e.g. at high load or whatever as options").
//!
//! ```text
//! {"id":1,"cmd":"dev.faults.set","delay_ms":300,"fail_pct":10,"stall":false,"log":"debug"}
//! {"id":2,"cmd":"dev.faults.get"}
//! ```
//!
//! `set` replaces every field (a missing one is its zero, so `{}` clears them); the fields may also
//! sit in a `params` object. Both answer the faults now, with `allowed`. They live in memory only:
//! a new daemon starts healthy.
//!
//! Each line a connection reads, except the exempt ones, then:
//! - waits `delay_ms` on its connection's reader before it runs. The connection's later lines wait
//!   behind it, as behind a slow request; other connections do not wait;
//! - with chance `fail_pct` in 100 is answered with an injected error (`dev_fault_injected`, or the
//!   v2 `operation.failed` with that reason) and never runs;
//! - with `stall`, is never answered and never runs, so its client runs to its own timeout. The
//!   connection stays open and reads on.
//!
//! Exempt, so the faults can always be turned off and the daemon swapped or found: `dev.faults.*`,
//! `ping`, `identify`, `shutdown-daemon` (the handoff) and v2 `session.ping`. `client-hello` is
//! answered before this point.
//!
//! `log`: the daemon has no runtime log level (it writes plain stderr lines, no `tracing`
//! subscriber to reload), so `log` is this layer's own: `info` writes a line when the faults
//! change, `debug` also one per injected fault, `trace` also one per line passed through.
//!
//! Only a DEV build's daemon, or a debug build, takes `set` ([`allow`], called at the owner's start
//! for a `com.cmuxterm.app.debug[.<tag>]` bundle); any other answers `dev_faults.not_dev_build`.
//! With no fault set, the cost on each line is one atomic load.

use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Mutex, PoisonError};
use std::time::Duration;

use serde_json::{Value, json};

use super::line_value::LineValue;
use super::{MessageWriter, ResourceError, Response, send_resource_response, send_response};

/// The error code of an injected failure.
pub const INJECTED_CODE: &str = "dev_fault_injected";
const INJECTED_MESSAGE: &str = "dev fault injected";
/// The longest delay a line can be given: past a minute every client has long timed out.
pub const MAX_DELAY_MS: u64 = 60_000;

/// This layer's own log level (see the module's doc).
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, PartialOrd, Ord)]
pub enum Log {
    #[default]
    Off,
    Info,
    Debug,
    Trace,
}

impl Log {
    fn parse(value: &Value) -> Result<Self, String> {
        match value {
            Value::Null => Ok(Self::Off),
            Value::String(text) => match text.as_str() {
                "off" | "default" | "" => Ok(Self::Off),
                "info" => Ok(Self::Info),
                "debug" => Ok(Self::Debug),
                "trace" => Ok(Self::Trace),
                other => Err(format!("log takes null, info, debug or trace, not {other:?}")),
            },
            _ => Err("log takes null, info, debug or trace".to_owned()),
        }
    }

    fn to_json(self) -> Value {
        match self {
            Self::Off => Value::Null,
            Self::Info => json!("info"),
            Self::Debug => json!("debug"),
            Self::Trace => json!("trace"),
        }
    }
}

/// The faults a daemon injects; the default injects none.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct Faults {
    pub delay_ms: u64,
    pub fail_pct: u8,
    pub stall: bool,
    pub log: Log,
}

/// What happens to one line once its delay has passed.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Outcome {
    Run,
    Fail,
    Stall,
}

impl Faults {
    /// `dev.faults.set`'s fields: from `params` when the line has one, else from the line itself.
    pub fn parse(line: &Value) -> Result<Self, String> {
        let fields = line.get("params").filter(|params| params.is_object()).unwrap_or(line);
        let field = |key: &str| fields.get(key).filter(|value| !value.is_null());
        let delay_ms = match field("delay_ms") {
            None => 0,
            Some(value) => value
                .as_u64()
                .filter(|ms| *ms <= MAX_DELAY_MS)
                .ok_or_else(|| format!("delay_ms takes 0 to {MAX_DELAY_MS}"))?,
        };
        let fail_pct = match field("fail_pct") {
            None => 0,
            Some(value) => value
                .as_u64()
                .filter(|pct| *pct <= 100)
                .and_then(|pct| u8::try_from(pct).ok())
                .ok_or("fail_pct takes 0 to 100")?,
        };
        let stall = match field("stall") {
            None => false,
            Some(value) => value.as_bool().ok_or("stall takes true or false")?,
        };
        let log = Log::parse(fields.get("log").unwrap_or(&Value::Null))?;
        Ok(Self { delay_ms, fail_pct, stall, log })
    }

    /// Whether any line is touched: a delay, a failure chance, a stall, or `trace`'s line per pass.
    pub fn touches_lines(&self) -> bool {
        self.delay_ms > 0 || self.fail_pct > 0 || self.stall || self.log == Log::Trace
    }

    /// What happens to a line, given `roll`, a number in `0..100` drawn for it.
    pub fn outcome(&self, roll: u64) -> Outcome {
        if self.stall {
            Outcome::Stall
        } else if roll < u64::from(self.fail_pct) {
            Outcome::Fail
        } else {
            Outcome::Run
        }
    }

    pub fn to_json(&self) -> Value {
        json!({
            "delay_ms": self.delay_ms,
            "fail_pct": self.fail_pct,
            "stall": self.stall,
            "log": self.log.to_json(),
            "allowed": allowed(),
        })
    }
}

/// The faults and the draw of the lines' rolls. One per process; a test thread has its own, so
/// tests that run in parallel never inject into each other's lines.
struct Shared {
    /// `faults.touches_lines()`, read on every line without the lock.
    active: AtomicBool,
    faults: Mutex<Faults>,
    /// SplitMix64's state (the generator of `cmux-fault`'s `Rng`), advanced without a lock.
    rng: AtomicU64,
}

impl Shared {
    const fn new() -> Self {
        Self {
            active: AtomicBool::new(false),
            faults: Mutex::new(Faults { delay_ms: 0, fail_pct: 0, stall: false, log: Log::Off }),
            rng: AtomicU64::new(0x9E37_79B9_7F4A_7C15),
        }
    }

    fn get(&self) -> Faults {
        *self.faults.lock().unwrap_or_else(PoisonError::into_inner)
    }

    fn set(&self, faults: Faults) {
        let mut held = self.faults.lock().unwrap_or_else(PoisonError::into_inner);
        *held = faults;
        self.active.store(faults.touches_lines(), Ordering::Relaxed);
    }
}

#[cfg(not(test))]
static SHARED: Shared = Shared::new();
#[cfg(test)]
thread_local! {
    static SHARED: Shared = const { Shared::new() };
}

fn with_shared<R>(f: impl FnOnce(&Shared) -> R) -> R {
    #[cfg(not(test))]
    {
        f(&SHARED)
    }
    #[cfg(test)]
    {
        SHARED.with(f)
    }
}

static ALLOWED: AtomicBool = AtomicBool::new(false);

/// Lets `dev.faults.set` take effect: the owner calls it at start in a DEV build.
pub fn allow() {
    ALLOWED.store(true, Ordering::Relaxed);
}

/// Whether `dev.faults.set` takes effect here: a DEV build's daemon, or any debug build.
pub fn allowed() -> bool {
    cfg!(debug_assertions) || ALLOWED.load(Ordering::Relaxed)
}

/// The next roll, `0..100`, from SplitMix64's step on `state`.
fn roll(state: &AtomicU64) -> u64 {
    let mut z = state
        .fetch_add(0x9E37_79B9_7F4A_7C15, Ordering::Relaxed)
        .wrapping_add(0x9E37_79B9_7F4A_7C15);
    z = (z ^ (z >> 30)).wrapping_mul(0xBF58_476D_1CE4_E5B9);
    z = (z ^ (z >> 27)).wrapping_mul(0x94D0_49BB_1331_11EB);
    (z ^ (z >> 31)) % 100
}

/// A line's name: its legacy `cmd`, or its v2 `operation`.
fn line_name(line: &Value) -> Option<&str> {
    line.get("cmd").or_else(|| line.get("operation")).and_then(Value::as_str)
}

/// Lines that always run as they would with no fault: the ones that turn the faults off, and the
/// ones the app needs to find, check and swap its daemon.
pub fn is_exempt(name: &str) -> bool {
    name.starts_with("dev.faults.")
        || matches!(name, "ping" | "identify" | "shutdown-daemon" | "session.ping")
}

/// Applies the faults to one line before anything else reads it: None to go on with the line
/// (after its delay), or whether to keep the connection open when it was answered or stalled here.
// perf-hot: one atomic load with no fault set
pub(super) fn apply(message: &str, writer: &MessageWriter) -> Option<bool> {
    if !with_shared(|shared| shared.active.load(Ordering::Relaxed)) {
        return None;
    }
    apply_set(message, writer)
}

#[cold]
fn apply_set(message: &str, writer: &MessageWriter) -> Option<bool> {
    let line = serde_json::from_str::<Value>(message).ok()?;
    let name = line_name(&line).unwrap_or("other");
    if is_exempt(name) {
        return None;
    }
    let (faults, roll) = with_shared(|shared| (shared.get(), roll(&shared.rng)));
    let outcome = faults.outcome(roll);
    match outcome {
        Outcome::Run if faults.log >= Log::Trace => {
            eprintln!("cmux-tui: dev.faults: {name} passed after {} ms", faults.delay_ms);
        }
        Outcome::Run => {}
        Outcome::Fail | Outcome::Stall if faults.log >= Log::Debug => {
            let what = if outcome == Outcome::Fail { "failed" } else { "stalled" };
            eprintln!("cmux-tui: dev.faults: {name} {what} after {} ms", faults.delay_ms);
        }
        Outcome::Fail | Outcome::Stall => {}
    }
    // A stalled line is never answered: no wait for it either.
    if outcome != Outcome::Stall && faults.delay_ms > 0 {
        std::thread::sleep(Duration::from_millis(faults.delay_ms));
    }
    match outcome {
        Outcome::Run => None,
        Outcome::Stall => Some(true),
        Outcome::Fail => answer_injected(message, &line, writer),
    }
}

/// The injected error, in the line's own protocol; None (the line runs) for a line that has no
/// request to answer, so the real path answers it as it would.
fn answer_injected(message: &str, line: &Value, writer: &MessageWriter) -> Option<bool> {
    if let Some(envelope) = crate::resource_router::parse_resource_line(message) {
        let request = envelope
            .and_then(|envelope| {
                // Refused here, never dispatched: the actor is not recorded.
                crate::resource_router::validate_resource_envelope(
                    envelope,
                    crate::Actor::local_user(),
                )
            })
            .ok()?;
        let operation = request.envelope.operation;
        let error = ResourceError::new(
            "operation.failed",
            INJECTED_MESSAGE,
            json!({"operation": operation.wire_name(), "reason": INJECTED_CODE}),
            false,
        );
        return Some(send_resource_response(writer, request.envelope.id, operation, Err(error)));
    }
    let id = line.as_object()?.get("id").cloned();
    Some(send_response(
        writer,
        Response {
            id,
            ok: false,
            data: None,
            error: Some(INJECTED_MESSAGE.to_owned()),
            error_code: Some(INJECTED_CODE.to_owned()),
            error_delivery: None,
        },
    ))
}

/// `dev.faults.set` and `dev.faults.get`; None for any other line. A remote client's line never
/// comes here: the frame path sends it to the remote relay first.
pub(super) fn try_handle(line: &LineValue<'_>, writer: &MessageWriter) -> Option<bool> {
    let verb = line.cmd()?.strip_prefix("dev.faults.")?;
    let line = line.value()?;
    let id = line.get("id").cloned();
    let result = match verb {
        "get" => Ok(with_shared(Shared::get)),
        "set" if !allowed() => Err((
            "dev_faults.not_dev_build",
            "dev.faults takes effect only in a DEV build's daemon".to_owned(),
        )),
        "set" => Faults::parse(line).map_err(|message| ("dev_faults.bad_request", message)).map(
            |faults| {
                let before = with_shared(|shared| {
                    let before = shared.get();
                    shared.set(faults);
                    before
                });
                if faults.log >= Log::Info || before.log >= Log::Info {
                    eprintln!("cmux-tui: dev.faults: set {}", faults.to_json());
                }
                faults
            },
        ),
        _ => Err(("dev_faults.bad_request", format!("no verb dev.faults.{verb}; use get or set"))),
    };
    let response = match result {
        Ok(faults) => Response {
            id,
            ok: true,
            data: Some(faults.to_json()),
            error: None,
            error_code: None,
            error_delivery: None,
        },
        Err((code, message)) => Response {
            id,
            ok: false,
            data: None,
            error: Some(message),
            error_code: Some(code.to_owned()),
            error_delivery: None,
        },
    };
    Some(send_response(writer, response))
}

#[cfg(test)]
#[path = "dev_faults_tests.rs"]
mod tests;
