//! A wired iPhone's live screen in the phone pane, the way QuickTime Player's New Movie Recording
//! shows it: macOS lists each wired, trusted iPhone as a capture device once a process allows
//! CoreMediaIO's screen capture devices (`kCMIOHardwarePropertyAllowScreenCaptureDevices`), an
//! external muxed `AVCaptureDevice` whose model id is `iOS Device`. The app (`CmuxNextPhone`
//! `IPhoneScreenStream` and its AVFoundation source) runs the capture session and the one deadline
//! timer; this side picks the phone's capture device ([`pick`]) and decides, event by event, when
//! the pane streams and when it stays on `devicectl`'s still frames ([`step`]).
//!
//! Phases: `off` -> (Camera allowed) `finding` -> (the phone's device listed) `starting` ->
//! (first frame) `live`. `asking` waits for macOS's Camera answer. Every way it can fail (Camera
//! refused, no device in [`FIND_WAIT_MS`], no frame in [`FIRST_FRAME_WAIT_MS`], the session
//! stopping) is `stills`: the pane keeps loading still frames, as it does for every real iPhone
//! today, and a later `want` (the pane shown again, a change on the phone) tries again only after
//! `retry_at_ms`. A capture that never delivers (macOS 27 with iOS 27.2: Apple's capture assistant
//! threw "valeria connection not seen") so costs one attempt per back-off, never a stuck pane.

use serde::{Deserialize, Serialize};

/// How long the phone's capture device may take to be listed after screen capture devices are
/// allowed: macOS publishes them a moment later.
pub const FIND_WAIT_MS: u64 = 3_000;
/// How long a started session may take to deliver its first frame: macOS first switches the
/// phone's USB link into its screen capture mode, then waits for the phone's stream.
pub const FIRST_FRAME_WAIT_MS: u64 = 6_000;
/// The first wait after a failed start; each further failure in a row doubles it.
pub const RETRY_FIRST_MS: u64 = 30_000;
/// The longest wait between attempts.
pub const RETRY_MAX_MS: u64 = 600_000;
/// The model id macOS gives an iPhone's screen capture device.
pub const MODEL_ID: &str = "iOS Device";

/// One capture device as AVFoundation lists it.
#[derive(Clone, Debug, PartialEq, Eq, Deserialize)]
pub struct CaptureDevice {
    pub unique_id: String,
    pub model_id: String,
    pub name: String,
}

/// The capture device of the phone `udid` named `device_name` (its lockdown `DeviceName`): the
/// iOS device whose unique id is the UDID (dashes and case aside), else the one iOS device with
/// that name. Two phones with one name and no id match pick none.
pub fn pick(udid: &str, device_name: &str, devices: &[CaptureDevice]) -> Option<String> {
    let bare = |id: &str| id.chars().filter(|c| *c != '-').collect::<String>().to_ascii_lowercase();
    let phones: Vec<&CaptureDevice> = devices.iter().filter(|d| d.model_id == MODEL_ID).collect();
    let udid = bare(udid);
    if let Some(device) = phones.iter().find(|d| !udid.is_empty() && bare(&d.unique_id) == udid) {
        return Some(device.unique_id.clone());
    }
    let mut named = phones.iter().filter(|d| !device_name.is_empty() && d.name == device_name);
    match (named.next(), named.next()) {
        (Some(device), None) => Some(device.unique_id.clone()),
        _ => None,
    }
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Phase {
    #[default]
    Off,
    Asking,
    Finding,
    Starting,
    Live,
    Stills,
}

/// One pane's stream, kept by the app between events.
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct State {
    #[serde(default)]
    pub phase: Phase,
    /// When the phase began (the app's monotonic milliseconds).
    #[serde(default)]
    pub since_ms: u64,
    /// Failed starts in a row since the last frame.
    #[serde(default)]
    pub failures: u32,
    /// `stills`: the earliest `want` that tries again; none: once Camera is allowed.
    #[serde(default)]
    pub retry_at_ms: Option<u64>,
    /// Why the pane is on still frames (`camera_denied`, `no_capture_device`, `no_frame`, or the
    /// session's own word), for the log.
    #[serde(default)]
    pub reason: Option<String>,
}

/// macOS's Camera grant for the app (`AVCaptureDevice.authorizationStatus(for: .video)`).
#[derive(Clone, Copy, Debug, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Camera {
    Granted,
    NotDetermined,
    Denied,
    Restricted,
}

#[derive(Clone, Debug, PartialEq, Eq, Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum Event {
    /// The pane shows this wired, ready iPhone (it became visible, or the phone changed).
    Want { camera: Camera },
    /// macOS answered the Camera question.
    CameraAnswered { granted: bool },
    /// The phone's capture device is listed ([`pick`]).
    Found { unique_id: String },
    /// The session delivered a frame (the app sends only the first).
    Frame,
    /// The session could not start or stopped (`input_refused`, `disconnected`, `runtime_error`).
    Failed { why: String },
    /// The deadline the last [`Action::Deadline`] armed came.
    Deadline,
    /// The pane no longer shows this phone (hidden, closed, another phone, unplugged).
    Unwanted,
}

/// What the app does, in order.
#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
#[serde(tag = "do", rename_all = "snake_case")]
pub enum Action {
    /// Ask macOS for the Camera (its alert, the first time), then send `camera_answered`.
    AskCamera,
    /// Allow screen capture devices and send `found` once the phone's device is listed.
    FindDevice,
    /// Stream that capture device; send `frame` with the first frame, `failed` if it stops.
    Start { unique_id: String },
    /// Stop the session and the device watch.
    Stop,
    /// Show the stream's frames; stop loading still frames.
    ShowLive,
    /// Load still frames again.
    ShowStills { reason: String },
    /// Send `deadline` at this time, replacing any deadline armed before.
    Deadline { at_ms: u64 },
}

/// The next state and what to do for `event` at `now_ms`.
pub fn step(state: &State, event: &Event, now_ms: u64) -> (State, Vec<Action>) {
    use Phase::*;
    match (state.phase, event) {
        (Off, Event::Want { camera }) => begin(state, *camera, now_ms),
        (Stills, Event::Want { camera }) => {
            let due = match state.retry_at_ms {
                Some(at) => now_ms >= at,
                None => !matches!(camera, Camera::Denied | Camera::Restricted),
            };
            if due { begin(state, *camera, now_ms) } else { (state.clone(), vec![]) }
        }
        (Asking, Event::CameraAnswered { granted: true }) => find(state, now_ms),
        (Asking, Event::CameraAnswered { granted: false }) => camera_denied(state),
        (Finding, Event::Found { unique_id }) => (
            State { phase: Starting, since_ms: now_ms, ..state.clone() },
            vec![
                Action::Start { unique_id: unique_id.clone() },
                Action::Deadline { at_ms: now_ms + FIRST_FRAME_WAIT_MS },
            ],
        ),
        (Finding, Event::Deadline) if now_ms >= state.since_ms + FIND_WAIT_MS => {
            fail(state, "no_capture_device", now_ms)
        }
        (Starting, Event::Deadline) if now_ms >= state.since_ms + FIRST_FRAME_WAIT_MS => {
            fail(state, "no_frame", now_ms)
        }
        (Finding | Starting, Event::Failed { why }) => fail(state, why, now_ms),
        (Starting, Event::Frame) => (
            State { phase: Live, since_ms: now_ms, failures: 0, retry_at_ms: None, reason: None },
            vec![Action::ShowLive],
        ),
        // It worked: a stream that stops (the phone unplugged, locked away) tries again at once.
        (Live, Event::Failed { why }) => (
            State {
                phase: Stills,
                since_ms: now_ms,
                failures: 0,
                retry_at_ms: Some(now_ms),
                reason: Some(why.clone()),
            },
            vec![Action::Stop, Action::ShowStills { reason: why.clone() }],
        ),
        (Live, Event::Unwanted) => (
            State { phase: Off, since_ms: now_ms, ..State::default() },
            vec![Action::Stop, Action::ShowStills { reason: "unwanted".into() }],
        ),
        (Asking | Finding | Starting, Event::Unwanted) => (
            State { phase: Off, since_ms: now_ms, failures: state.failures, ..State::default() },
            vec![Action::Stop],
        ),
        // Late or repeated events (a deadline already passed, a frame after a stop) change nothing.
        _ => (state.clone(), vec![]),
    }
}

fn begin(state: &State, camera: Camera, now_ms: u64) -> (State, Vec<Action>) {
    match camera {
        Camera::Granted => find(state, now_ms),
        Camera::NotDetermined => (
            State { phase: Phase::Asking, since_ms: now_ms, ..state.clone() },
            vec![Action::AskCamera],
        ),
        Camera::Denied | Camera::Restricted => camera_denied(state),
    }
}

fn find(state: &State, now_ms: u64) -> (State, Vec<Action>) {
    (
        State {
            phase: Phase::Finding,
            since_ms: now_ms,
            retry_at_ms: None,
            reason: None,
            ..state.clone()
        },
        vec![Action::FindDevice, Action::Deadline { at_ms: now_ms + FIND_WAIT_MS }],
    )
}

/// Camera refused: still frames until a `want` sees it allowed (no back-off; nothing to retry).
fn camera_denied(state: &State) -> (State, Vec<Action>) {
    (
        State {
            phase: Phase::Stills,
            retry_at_ms: None,
            reason: Some("camera_denied".into()),
            ..state.clone()
        },
        vec![],
    )
}

fn fail(state: &State, why: &str, now_ms: u64) -> (State, Vec<Action>) {
    let failures = state.failures.saturating_add(1);
    let wait = RETRY_FIRST_MS.saturating_mul(1 << (failures - 1).min(16)).min(RETRY_MAX_MS);
    (
        State {
            phase: Phase::Stills,
            since_ms: now_ms,
            failures,
            retry_at_ms: Some(now_ms + wait),
            reason: Some(why.to_owned()),
        },
        vec![Action::Stop],
    )
}

#[cfg(test)]
#[path = "live_screen_tests.rs"]
mod tests;
