//! When the app may make an open panel ahead of a click (CmuxNextDesign/OpenPanelWarmGate.swift,
//! OpenPanelWarmCheck.swift) and the texts a made panel keeps for its reuse
//! (OpenPanelDefaults.swift).
//!
//! Stays in Swift: the reads the gate weighs (`NSApp.isRunning`, the IORegistry's
//! `IOConsoleUsers` and `getuid()`, `CGEventSource.secondsSinceLastEventType`, the main run
//! loop's mode) and `NSOpenPanel` itself. The app reads each fact and this crate decides.

use serde::{Deserialize, Serialize};
use serde_json::{Map, Value};

/// `OpenPanelDefaults`: a working panel's prompt and message, put back on each reuse.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct OpenPanelDefaults {
    /// The panel's button title.
    pub prompt: String,
    /// The panel's message ("" when it had none).
    pub message: String,
}

impl OpenPanelDefaults {
    /// `init?(of:)`: none for a panel with no prompt (its view service never answered: a dead
    /// panel); a missing message is "".
    pub fn of(prompt: Option<&str>, message: Option<&str>) -> Option<Self> {
        Some(Self { prompt: prompt?.to_owned(), message: message.unwrap_or("").to_owned() })
    }
}

/// `OpenPanelWarmCheck`: whether a warm-up may make a panel now.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "camelCase")]
pub enum WarmCheck {
    /// Never in this process; the reason is logged once.
    Never { reason: String },
    /// Not now: the person is typing or tracking; ask again in a second.
    Busy,
    /// Now.
    Ready,
}

/// The facts `OpenPanelWarmGate.check` reads, in the order it reads them. A fact the check does
/// not reach may be left out (it reads no more than it needs).
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct WarmFacts {
    /// `NSApp.isRunning`.
    pub app_is_running: bool,
    /// This account is the console user (see [`console_holder_uid`]).
    pub session_is_on_console: bool,
    /// The person paused (see [`person_is_idle`]).
    pub person_is_idle: bool,
}

/// What `check` answers, and which facts it read.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct GateAnswer {
    /// The answer.
    pub check: WarmCheck,
    /// The facts read, in order: "running", "console", "idle".
    pub reads: Vec<String>,
}

/// `OpenPanelWarmGate.check()`: never outside a running event loop or off the console session,
/// else ready when the person paused and busy when not. Stops at the first fact that says no.
pub fn check(facts: &WarmFacts) -> GateAnswer {
    let mut reads = vec!["running".to_owned()];
    if !facts.app_is_running {
        let reason = "the app's event loop does not run".to_owned();
        return GateAnswer { check: WarmCheck::Never { reason }, reads };
    }
    reads.push("console".to_owned());
    if !facts.session_is_on_console {
        let reason = "this account is not the console user".to_owned();
        return GateAnswer { check: WarmCheck::Never { reason }, reads };
    }
    reads.push("idle".to_owned());
    let check = if facts.person_is_idle { WarmCheck::Ready } else { WarmCheck::Busy };
    GateAnswer { check, reads }
}

/// `personPausedOutsideTrackingLoop`: at least a second since the last input (an inactive app
/// counts as idle for ever: pass `None`) and the main run loop in its default mode (not a menu's
/// or a drag's tracking loop).
pub fn person_is_idle(seconds_since_input: Option<f64>, run_loop_mode_is_default: bool) -> bool {
    seconds_since_input.unwrap_or(f64::INFINITY) >= 1.0 && run_loop_mode_is_default
}

/// `value as? Bool` on a bridged CF value: a JSON bool, or the NSNumber 0 or 1.
fn as_bool(value: Option<&Value>) -> Option<bool> {
    match value? {
        Value::Bool(b) => Some(*b),
        Value::Number(n) => match n.as_f64()? {
            0.0 => Some(false),
            1.0 => Some(true),
            _ => None,
        },
        _ => None,
    }
}

/// `(value as? NSNumber)?.uint32Value`: a number (or a bool, a CFBoolean being an NSNumber),
/// truncated to 32 bits as `uint32Value` does.
fn as_uid(value: Option<&Value>) -> Option<u32> {
    match value? {
        Value::Bool(b) => Some(u32::from(*b)),
        Value::Number(n) => n
            .as_u64()
            .map(|u| u as u32)
            .or_else(|| n.as_i64().map(|i| i as u32))
            .or_else(|| n.as_f64().map(|f| f as u32)),
        _ => None,
    }
}

/// `OpenPanelWarmGate.consoleHolderUID(in:)`: the uid of the first session on the console whose
/// login is not still running (a missing `kCGSessionLoginDoneKey` counts as done); none when that
/// session is the login window or has no uid, or when no session is on the console.
pub fn console_holder_uid(sessions: &[Map<String, Value>]) -> Option<u32> {
    for session in sessions {
        if as_bool(session.get("kCGSSessionOnConsoleKey")) != Some(true)
            || as_bool(session.get("kCGSessionLoginDoneKey")) == Some(false)
        {
            continue;
        }
        if session.get("kCGSSessionUserNameKey").and_then(Value::as_str) == Some("loginwindow") {
            return None;
        }
        return as_uid(session.get("kCGSSessionUserIDKey"));
    }
    None
}
