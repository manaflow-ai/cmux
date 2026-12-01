//! The app's small schedules and decisions CmuxNextDesign made in Swift: the auto-retry
//! schedule, the dock badge label, the open panel's warm gate and made-ahead store, and the
//! frame notice hold.
//!
//! A schedule that Swift ran on timers and closures is a state machine here: its op takes
//! `{"state": S?, "events": [E]}` (no state: a new one) and answers
//! `{"state": S, "effects": [F], ...}`, the effects in the order the events made them. The app
//! keeps the state between calls and runs the effects (a retry, a badge write, a panel make).
//!
//! Ops: `app.NAME` (see [`call`]).

pub mod dock_badge;
pub mod frame_notice;
pub mod open_panel;
pub mod panel_store;
pub mod retry;

use crate::ops::{OpError, OpResult, parse, reply};
use serde::Deserialize;
use serde::de::DeserializeOwned;
use serde_json::{Map, Value, json};

/// Seconds to the machines' nanosecond clock, rounded to the nearest nanosecond (Swift's
/// `Duration.seconds(Double)` keeps attoseconds; no schedule here is finer than a nanosecond).
pub(crate) fn ns(seconds: f64) -> i64 {
    if seconds.is_nan() {
        return 0;
    }
    // `as` saturates at the i64 bounds (an infinite wait never fires).
    (seconds * 1e9).round() as i64
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", bound = "S: DeserializeOwned, E: DeserializeOwned")]
struct Run<S, E> {
    #[serde(default)]
    state: Option<S>,
    #[serde(default)]
    events: Vec<E>,
}

/// Runs a state machine's op: the request's state (else `fresh()`) through its events.
pub(crate) fn run_events<S, E, F>(
    request: &Value,
    fresh: impl FnOnce() -> S,
    mut apply: impl FnMut(&mut S, E, &mut Vec<F>),
) -> Result<(S, Vec<F>), OpError>
where
    S: DeserializeOwned,
    E: DeserializeOwned,
{
    let r: Run<S, E> = parse(request)?;
    let mut state = r.state.unwrap_or_else(fresh);
    let mut effects = Vec::new();
    for event in r.events {
        apply(&mut state, event, &mut effects);
    }
    Ok((state, effects))
}

/// A backoff as `Backoff.init` (or `fullJitter`) takes it; each field missing is Swift's default.
#[derive(Debug, Clone, Default, Deserialize)]
#[serde(rename_all = "camelCase", default)]
struct BackoffSpec {
    initial: Option<f64>,
    maximum: Option<f64>,
    multiplier: Option<f64>,
    jitter: Option<f64>,
    full_jitter: bool,
}

impl BackoffSpec {
    fn build(&self, fallback: retry::Backoff) -> retry::Backoff {
        if self.full_jitter {
            return retry::Backoff::full_jitter(
                self.initial.unwrap_or(fallback.initial),
                self.maximum.unwrap_or(fallback.maximum),
            );
        }
        retry::Backoff::new(
            self.initial.unwrap_or(fallback.initial),
            self.maximum.unwrap_or(fallback.maximum),
            self.multiplier.unwrap_or(fallback.multiplier),
            self.jitter.unwrap_or(fallback.jitter),
        )
    }
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct BackoffRequest {
    #[serde(flatten)]
    spec: BackoffSpec,
    #[serde(default)]
    attempt: u32,
    #[serde(default)]
    randoms: Vec<f64>,
}

#[derive(Deserialize, Default)]
#[serde(rename_all = "camelCase", default)]
struct AutoRetryNew {
    backoff: Option<BackoffSpec>,
    quiet: Option<f64>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct LabelRequest {
    #[serde(default)]
    enabled: bool,
    count: i64,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct TextsRequest {
    #[serde(default)]
    prompt: Option<String>,
    #[serde(default)]
    message: Option<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct IdleRequest {
    #[serde(default)]
    seconds_since_input: Option<f64>,
    run_loop_mode_is_default: bool,
}

#[derive(Deserialize)]
struct SessionsRequest {
    sessions: Vec<Map<String, Value>>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct HoldRequest {
    roots: Vec<frame_notice::NoticeView>,
    #[serde(default = "yes")]
    readers_hosted: bool,
}

fn yes() -> bool {
    true
}

#[derive(Deserialize)]
struct NoteRequest {
    readers: Vec<frame_notice::Reader>,
    now: Vec<frame_notice::Reader>,
}

/// Runs `app.NAME`.
pub fn call(name: &str, request: &Value) -> OpResult {
    match name {
        "backoff" => {
            let r: BackoffRequest = parse(request)?;
            let mut backoff = r.spec.build(retry::Backoff::default());
            backoff.attempt = r.attempt;
            let waits: Vec<f64> = r.randoms.iter().map(|&random| backoff.next(random)).collect();
            reply(&json!({"waits": waits, "backoff": backoff}))
        }
        "autoRetry" => {
            let new: AutoRetryNew = parse(request)?;
            let fresh = || {
                let backoff = new.backoff.as_ref().map_or_else(retry::Backoff::auto_retry, |b| {
                    b.build(retry::Backoff::auto_retry())
                });
                retry::AutoRetry::new(backoff, new.quiet.unwrap_or(retry::CONNECTION_QUIET))
            };
            let (state, effects) = run_events(request, fresh, retry::AutoRetry::apply)?;
            reply(&json!({"state": state, "effects": effects, "isScheduled": state.is_scheduled()}))
        }
        "dockBadge" => {
            let (state, writes) =
                run_events(request, dock_badge::DockBadge::default, dock_badge::DockBadge::apply)?;
            reply(&json!({"state": state, "writes": writes}))
        }
        "dockBadgeLabel" => {
            let r: LabelRequest = parse(request)?;
            reply(&dock_badge::unread_label(r.enabled, r.count))
        }
        "openPanelDefaults" => {
            let r: TextsRequest = parse(request)?;
            reply(&open_panel::OpenPanelDefaults::of(r.prompt.as_deref(), r.message.as_deref()))
        }
        "openPanelWarmCheck" => reply(&open_panel::check(&parse(request)?)),
        "personIsIdle" => {
            let r: IdleRequest = parse(request)?;
            reply(&open_panel::person_is_idle(r.seconds_since_input, r.run_loop_mode_is_default))
        }
        "consoleHolderUid" => {
            reply(&open_panel::console_holder_uid(&parse::<SessionsRequest>(request)?.sessions))
        }
        "panelStore" => {
            let (state, effects) = run_events(
                request,
                panel_store::PanelStore::default,
                panel_store::PanelStore::apply,
            )?;
            reply(&json!({
                "state": state,
                "effects": effects,
                "isMade": state.is_made(),
                "isWarming": state.is_warming(),
            }))
        }
        "frameNoticeHold" => {
            let r: HoldRequest = parse(request)?;
            reply(&frame_notice::hold(&r.roots, r.readers_hosted))
        }
        "frameNoticeNote" => {
            let r: NoteRequest = parse(request)?;
            reply(&frame_notice::note_frame(&r.readers, &r.now))
        }
        "constants" => reply(&json!({
            "connectionQuiet": retry::CONNECTION_QUIET,
            "panelFirstCheck": panel_store::FIRST_CHECK,
            "panelBusyRetry": panel_store::BUSY_RETRY,
            "panelTries": panel_store::TRIES,
        })),
        _ => Err(OpError::Unknown),
    }
}
