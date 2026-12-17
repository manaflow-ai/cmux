//! The make-before-break update relaunch of the cmux macOS app (RFD 0082
//! path 1), in Rust, asked over the app FFI (`include/cmux_update_handoff.h`,
//! linked through cmux-app-ffi). No I/O, no clock: the app reads the time,
//! posts the notes and moves the windows.
//!
//! Before this, Restart to Update quit the app and only then opened the
//! installed build: from the moment the old windows left the screen until
//! the new build drew its first window, no cmux window was on screen (the
//! whole launch, restore included). Now the old copy opens the installed
//! build beside itself with `--cmux-handoff-from <pid>` ([`ARGUMENT`]). The
//! new copy restores every window with its windows held invisible (no
//! activation, no clicks), says it is ready, and the old copy only then
//! leaves the screen and quits with its sessions kept. The new copy shows
//! its windows as the old ones leave, so a window of one copy or the other
//! is always on screen. Any step that does not happen in time falls back
//! to the plain quit and relaunch.
//!
//! The pieces:
//! - [`plan`]: whether a relaunch tries the hand-off at all.
//! - [`ready`]: when the new copy is ready (its readiness rule).
//! - [`old_next`] and [`new_next`]: each copy's state machine.
//! - [`drawn`]: when the new copy's shown windows say `shown` (every visible
//!   pane drew a frame, live or the old copy's saved still, or [`DRAWN_CAP_MS`]).
//!
//! [`ops::call`] is the one JSON entry point.

pub mod ffi;
pub mod ops;

use serde::{Deserialize, Serialize};

/// The argument the old copy opens the installed build with, followed by its pid.
pub const ARGUMENT: &str = "--cmux-handoff-from";

/// How long the old copy waits for the new copy's ready note before it falls back to
/// the plain quit and relaunch. A warm launch restores in about 1-2 s; a cold first exec
/// of a new build pays about 2 s more in syspolicyd (the staged pre-warm pays most of it).
pub const READY_DEADLINE_MS: u64 = 10_000;
/// How long the new copy, once it shows, waits for every visible pane's first frame
/// ([`drawn`]) before it says `shown` anyway and logs which panes had not drawn.
pub const DRAWN_CAP_MS: u64 = 5_000;
/// How long the old copy waits, after it said it is leaving, for the new copy's shown
/// note before it leaves anyway. Past [`DRAWN_CAP_MS`] (plus the note's way), so the
/// old windows never leave while the new copy still waits for a pane's first frame:
/// at 500 ms they left before the new panes drew, and the person saw empty panes.
pub const SHOWN_DEADLINE_MS: u64 = 5_500;
const _: () = assert!(SHOWN_DEADLINE_MS > DRAWN_CAP_MS);
/// How long the new copy waits for anything from the old copy, once ready, before it
/// gives up and exits (the old copy fell back and its abort note was lost).
pub const NEW_GIVE_UP_MS: u64 = READY_DEADLINE_MS + 5_000;

/// What the old copy knows when a relaunch the person asked for starts.
#[derive(Debug, Clone, Default, PartialEq, Eq, Deserialize)]
pub struct PlanInput {
    /// The person or a test turned the hand-off off (`CMUX_NEXT_UPDATE_HANDOFF=0`).
    #[serde(default)]
    pub disabled: bool,
    /// The installed bundle is on disk and readable (`cmux app relaunch`, a build replaced
    /// under the running app, Restart to Update for an installed build).
    #[serde(default)]
    pub has_bundle: bool,
    /// Sparkle staged an update: its installer swaps the bundle only once this copy
    /// exited, so there is nothing new to open beside it yet.
    #[serde(default)]
    pub sparkle_staged: bool,
    /// A document asks to be saved: the quit asks on screen, as before.
    #[serde(default)]
    pub unsaved_documents: bool,
    /// A relaunch nobody clicked (an automatic install): it relaunches behind, as before.
    #[serde(default)]
    pub automatic: bool,
}

/// Whether a relaunch tries the hand-off, and why not.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct Plan {
    pub beside: bool,
    /// `beside`, or why the relaunch stays the plain one.
    pub reason: &'static str,
}

/// Whether a relaunch opens the installed build beside this copy.
pub fn plan(input: &PlanInput) -> Plan {
    let plain = |reason| Plan { beside: false, reason };
    if input.disabled {
        return plain("disabled");
    }
    if !input.has_bundle {
        return plain("no_bundle");
    }
    if input.sparkle_staged {
        return plain("sparkle_staged");
    }
    if input.unsaved_documents {
        return plain("unsaved_documents");
    }
    if input.automatic {
        return plain("automatic");
    }
    Plan { beside: true, reason: "beside" }
}

/// Where the new copy's window restore is (`WindowManager.restorePhase`).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Deserialize, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum RestorePhase {
    /// Not started, or still reading or applying the saved windows.
    Restoring,
    /// Waiting on the launch window.
    WaitingLaunch,
    /// Every saved window is built.
    Restored,
    /// Nothing was saved, or the restore gave up: the windows it has are the ones it shows.
    GaveUp,
}

/// What the new copy knows of its own launch.
#[derive(Debug, Clone, PartialEq, Eq, Deserialize)]
pub struct ReadyInput {
    /// The daemon's first tree applied (`DaemonStore.whenLoaded`).
    pub daemon_loaded: bool,
    pub restore: RestorePhase,
    /// The windows built and held invisible.
    pub windows: u32,
}

/// The new copy's readiness: whether its windows can take the old ones' place.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct Ready {
    pub ready: bool,
    /// `ready`, or what it still waits for.
    pub reason: &'static str,
}

/// Ready once the daemon's tree applied, the restore ended (restored, gave up, or kept the launch
/// window when it found nothing to apply) and at least one window is built:
/// then the first frame the person sees is the restored one, never a connecting window.
pub fn ready(input: &ReadyInput) -> Ready {
    let waiting = |reason| Ready { ready: false, reason };
    if !input.daemon_loaded {
        return waiting("daemon");
    }
    if input.restore == RestorePhase::Restoring {
        return waiting("restore");
    }
    if input.windows == 0 {
        return waiting("windows");
    }
    Ready { ready: true, reason: "ready" }
}

/// The old copy's states.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Deserialize, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum OldState {
    /// The installed build was opened beside this copy; its windows stay as they are.
    WaitingReady,
    /// It said it is leaving; waits for the new copy's windows to show.
    WaitingShown,
    /// Its windows left and it quits, sessions kept.
    Quitting,
    /// The plain quit and relaunch took over.
    FellBack,
}

/// What reaches the old copy.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Deserialize, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum OldEvent {
    /// The new copy's ready note.
    Ready,
    /// The new copy's shown note.
    Shown,
    /// The new copy's process ended.
    NewExited,
    /// Time passed (a deadline timer fired).
    Tick,
}

/// What the old copy does next.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(tag = "action", rename_all = "snake_case")]
pub enum OldAction {
    Wait,
    /// Post the leaving note: the new copy shows its windows.
    PostLeaving,
    /// Order its windows out and quit with its sessions kept.
    HideAndQuit,
    /// Post the abort note (the new copy exits) and run the plain quit and relaunch.
    FallBack {
        reason: &'static str,
    },
}

/// The old copy's next state and action, `elapsed_ms` after it entered `state`.
pub fn old_next(state: OldState, event: OldEvent, elapsed_ms: u64) -> (OldState, OldAction) {
    use OldAction::*;
    use OldState::*;
    let fall_back = |reason| (FellBack, FallBack { reason });
    match (state, event) {
        (WaitingReady, OldEvent::Ready) => (WaitingShown, PostLeaving),
        (WaitingReady, OldEvent::NewExited) => fall_back("new_exited"),
        (WaitingReady, OldEvent::Tick) if elapsed_ms >= READY_DEADLINE_MS => {
            fall_back("ready_timeout")
        }
        (WaitingShown, OldEvent::Shown) => (Quitting, HideAndQuit),
        (WaitingShown, OldEvent::Tick) if elapsed_ms >= SHOWN_DEADLINE_MS => {
            (Quitting, HideAndQuit)
        }
        // Its windows are still on screen: the plain relaunch brings the installed build back.
        (WaitingShown, OldEvent::NewExited) => fall_back("new_exited"),
        (state, _) => (state, Wait),
    }
}

/// The new copy's states.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Deserialize, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum NewState {
    /// Restoring with its windows held invisible.
    Restoring,
    /// It said it is ready; waits for the old copy to leave.
    ReadySent,
    /// Its windows are on screen; waits for the old copy's exit to take the claim.
    Shown,
    /// The old copy ended: this copy holds the claim and is the app.
    Owner,
    /// It exits: the old copy stayed or fell back.
    Gone,
}

/// What reaches the new copy.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Deserialize, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum NewEvent {
    /// Its readiness rule ([`ready`]) holds.
    Ready,
    /// The old copy's leaving note.
    Leaving,
    /// The old copy's abort note (it fell back, or its quit was refused).
    Abort,
    /// The old copy's process ended.
    OldExited,
    Tick,
}

/// What the new copy does next.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(tag = "action", rename_all = "snake_case")]
pub enum NewAction {
    Wait,
    /// Post the ready note.
    PostReady,
    /// Show the held windows, activate, post the shown note.
    Show,
    /// Take the single-instance claim and start what waited for it (Chromium, the control socket).
    Claim,
    /// Show the held windows and take the claim (the old copy ended before it left).
    ShowAndClaim,
    /// Exit without showing anything.
    Exit {
        reason: &'static str,
    },
}

/// The new copy's next state and action, `elapsed_ms` after it entered `state`.
pub fn new_next(state: NewState, event: NewEvent, elapsed_ms: u64) -> (NewState, NewAction) {
    use NewAction::*;
    use NewState::*;
    let exit = |reason| (Gone, Exit { reason });
    match (state, event) {
        (Restoring | ReadySent, NewEvent::Abort) => exit("abort"),
        (Restoring | ReadySent, NewEvent::OldExited) => (Owner, ShowAndClaim),
        (Restoring, NewEvent::Ready) => (ReadySent, PostReady),
        (Restoring | ReadySent, NewEvent::Tick) if elapsed_ms >= NEW_GIVE_UP_MS => {
            exit("old_silent")
        }
        (ReadySent, NewEvent::Leaving) => (Shown, Show),
        (Shown, NewEvent::OldExited) => (Owner, Claim),
        // The old copy's quit was refused and its windows came back: this copy leaves.
        (Shown, NewEvent::Abort) => exit("quit_refused"),
        (state, _) => (state, Wait),
    }
}

/// One visible pane of the new copy's shown windows, as the app reads it.
#[derive(Debug, Clone, Default, PartialEq, Eq, Deserialize)]
pub struct PaneFact {
    /// How the timeout log names it (`browser pane-3`, `home`).
    pub name: String,
    /// It draws a still of its last frame (the old copy's saved picture) over its content.
    #[serde(default)]
    pub still: bool,
    /// Its live content drew a frame (a terminal's grid, a chat's page, Home's first page,
    /// a Chromium page's first paint).
    #[serde(default)]
    pub painted: bool,
}

impl PaneFact {
    /// It shows something other than an empty pane.
    pub fn drew(&self) -> bool {
        self.still || self.painted
    }
}

/// Whether the new copy says `shown` now.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(tag = "verdict", rename_all = "snake_case")]
pub enum Drawn {
    /// A visible pane has drawn nothing yet: the old windows stay in front.
    Wait,
    /// Every visible pane drew: the new windows take the old ones' place.
    Show,
    /// [`DRAWN_CAP_MS`] passed with these panes still empty: show anyway, and log them.
    ShowOnTimeout { pending: Vec<String> },
}

/// The new copy's windows swap in once every visible pane drew a frame, live or a still
/// (make before break means the frame, not only the window: RFD 0082), at most
/// [`DRAWN_CAP_MS`] after they were shown (see-through) on the leaving note.
pub fn drawn(panes: &[PaneFact], elapsed_ms: u64) -> Drawn {
    let pending: Vec<String> = panes.iter().filter(|p| !p.drew()).map(|p| p.name.clone()).collect();
    if pending.is_empty() {
        Drawn::Show
    } else if elapsed_ms >= DRAWN_CAP_MS {
        Drawn::ShowOnTimeout { pending }
    } else {
        Drawn::Wait
    }
}
