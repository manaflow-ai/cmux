//! The bridging steps of a moved chat: what its folder is still doing behind it, once the chat
//! already runs at the new place (Leo, 2026-12-01, on showing folder sync in the move's status:
//! "we ought to do that as the bridging steps i think it should be able to go faster end to end").
//!
//! Move to Cloud projects the folder: the machine lists every file at once and the chat resumes
//! there, while the bytes arrive behind it. [`place`](super::place)'s steps end when the chat is
//! live; these begin there. Three, in order:
//!
//! - `listed`: the machine lists the whole folder (done as soon as it answers a status);
//! - `workingSet`: the files the chat uses are held there, so this Mac can go away;
//! - `rest`: every other file, copied behind at low priority.
//!
//! Pure. `cmux link project sync-status --follow` prints one line per change
//! (`{"chat", "status": cmux.sync-status.v1 | null, "unknown", "unreachable"?}`); the app hands
//! each line to [`read`] and draws [`view`]'s answer in the chip and the handoff divider. The
//! webview owns the words; this owns which step runs, its numbers, and who is waited for. Served
//! over the app FFI's JSON channel as op `cloud_move_bridge`.

use serde::{Deserialize, Serialize};
use serde_json::Value;

/// Files and bytes, and how many of them the machine holds.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Deserialize)]
pub struct Counts {
    #[serde(default)]
    pub files: u64,
    #[serde(default)]
    pub bytes: u64,
    #[serde(default)]
    pub held_files: u64,
    #[serde(default)]
    pub held_bytes: u64,
}

/// The whole folder's sync, as `cmux.sync-status.v1` says it.
#[derive(Clone, Debug, Default, PartialEq, Eq, Deserialize)]
pub struct Full {
    #[serde(default)]
    pub files: u64,
    #[serde(default)]
    pub bytes: u64,
    #[serde(default)]
    pub held_files: u64,
    #[serde(default)]
    pub held_bytes: u64,
    #[serde(default)]
    pub rate_bytes_per_s: u64,
    #[serde(default)]
    pub eta_s: Option<u64>,
    #[serde(default)]
    pub done: bool,
    /// `away` (the copy stopped because the Mac is away) or `stopped`.
    #[serde(default)]
    pub paused: Option<String>,
    /// The folder is larger than the machine will copy: past this many bytes it stays online-only.
    #[serde(default)]
    pub online_only_past_bytes: Option<u64>,
}

/// One chat's `cmux.sync-status.v1`.
#[derive(Clone, Debug, Default, PartialEq, Eq, Deserialize)]
pub struct Status {
    /// `ready` (the working set is held) or `syncing`.
    #[serde(default)]
    pub state: String,
    #[serde(default)]
    pub working_set: Counts,
    #[serde(default)]
    pub full: Full,
}

/// One line of the follower.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Line {
    pub chat: String,
    /// None when the machine could not say (not mounted there, or an older daemon).
    pub status: Option<Status>,
    /// This Mac could not reach the machine to ask.
    pub unreachable: bool,
}

/// The follower's line; none for any other line.
pub fn read(line: &str) -> Option<Line> {
    if !line.starts_with('{') {
        return None;
    }
    let Value::Object(mut object) = serde_json::from_str::<Value>(line).ok()? else {
        return None;
    };
    let Value::String(chat) = object.remove("chat")? else { return None };
    let status = object
        .remove("status")
        .filter(|status| !status.is_null())
        .and_then(|status| serde_json::from_value::<Status>(status).ok());
    let unreachable = object.get("unreachable").and_then(Value::as_bool).unwrap_or(false);
    Some(Line { chat, status, unreachable })
}

/// The bridging steps, in order.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub enum Step {
    Listed,
    WorkingSet,
    Rest,
}

impl Step {
    pub const ALL: [Step; 3] = [Step::Listed, Step::WorkingSet, Step::Rest];
}

/// One step's state.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub enum Progress {
    Pending,
    Running,
    /// Not moving until the device named in [`View::waiting_for`] is back.
    Waiting,
    Done,
    /// The rest stays on the Mac, read on demand: the folder is larger than the machine copies.
    OnlineOnly,
}

/// One step as the chip draws it.
#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct StepView {
    pub step: Step,
    pub progress: Progress,
    pub files_done: u64,
    pub files_total: u64,
    pub bytes_done: u64,
    pub bytes_total: u64,
}

/// What the app knows besides the line.
#[derive(Clone, Debug, Default, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct Names {
    /// The device the folder comes from, as the chat names it ("Leo's MacBook Pro").
    pub device: String,
    /// The place the chat runs now ("Cloud", or the machine's name).
    pub machine: String,
}

/// The bridge's state as a whole.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub enum Phase {
    /// Nothing known yet: no line read, or the machine could not say.
    Unknown,
    /// The files the chat uses are still arriving.
    WorkingSet,
    /// The chat's files are there; the rest is arriving.
    Rest,
    /// Not moving until [`View::waiting_for`] is back.
    Waiting,
    /// The whole folder is on the machine.
    Done,
    /// Everything that will be copied is; the rest stays online-only.
    OnlineOnly,
}

/// The bridging steps as the chip and the divider draw them.
#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct View {
    pub phase: Phase,
    /// Whether the chip still shows the bridge: false once done, or with nothing to show.
    pub active: bool,
    /// The device nothing moves without: the folder's device when the machine says it is away,
    /// the machine when this device cannot reach it.
    pub waiting_for: Option<String>,
    /// Whether the device the folder came from may go away now: the chat's files are held.
    pub safe_to_disconnect: bool,
    /// The running step's numbers (the whole folder's once the working set is held).
    pub files_done: u64,
    pub files_total: u64,
    pub bytes_done: u64,
    pub bytes_total: u64,
    /// Whole percent of the bytes, 0 to 100; 100 only when done.
    pub percent: u8,
    pub rate_bytes_per_s: u64,
    pub eta_s: Option<u64>,
    pub steps: Vec<StepView>,
}

fn percent(done: u64, total: u64, finished: bool) -> u8 {
    if finished {
        return 100;
    }
    if total == 0 {
        return 0;
    }
    let whole = (u128::from(done) * 100 / u128::from(total)).min(99);
    u8::try_from(whole).unwrap_or(99)
}

fn step(step: Step, progress: Progress, counts: Counts) -> StepView {
    StepView {
        step,
        progress,
        files_done: counts.held_files,
        files_total: counts.files,
        bytes_done: counts.held_bytes,
        bytes_total: counts.bytes,
    }
}

fn unknown(waiting_for: Option<String>) -> View {
    let waiting = waiting_for.is_some();
    let pending = if waiting { Progress::Waiting } else { Progress::Pending };
    View {
        phase: if waiting { Phase::Waiting } else { Phase::Unknown },
        active: waiting,
        waiting_for,
        safe_to_disconnect: false,
        files_done: 0,
        files_total: 0,
        bytes_done: 0,
        bytes_total: 0,
        percent: 0,
        rate_bytes_per_s: 0,
        eta_s: None,
        steps: vec![
            step(Step::Listed, pending, Counts::default()),
            step(Step::WorkingSet, Progress::Pending, Counts::default()),
            step(Step::Rest, Progress::Pending, Counts::default()),
        ],
    }
}

/// The bridge for the follower's last `line` (none before its first).
pub fn view(line: Option<&Line>, names: &Names) -> View {
    let Some(line) = line else { return unknown(None) };
    let Some(status) = &line.status else {
        // The machine could not be asked: nothing is known to move until it answers.
        return unknown(line.unreachable.then(|| names.machine.clone()));
    };
    let full = &status.full;
    let whole = Counts {
        files: full.files,
        bytes: full.bytes,
        held_files: full.held_files,
        held_bytes: full.held_bytes,
    };
    let set = status.working_set;
    let set_held = full.done || status.state == "ready";
    let online_only = !full.done && full.online_only_past_bytes.is_some();
    let away = !full.done && full.paused.as_deref() == Some("away");
    // This device not reaching the machine outranks the machine's last word about the Mac.
    let waiting_for = if line.unreachable {
        Some(names.machine.clone())
    } else if away {
        Some(names.device.clone())
    } else {
        None
    };
    let waiting = waiting_for.is_some();
    let phase = if full.done {
        Phase::Done
    } else if waiting {
        Phase::Waiting
    } else if !set_held {
        Phase::WorkingSet
    } else if online_only {
        Phase::OnlineOnly
    } else {
        Phase::Rest
    };
    let moving = if waiting { Progress::Waiting } else { Progress::Running };
    let set_progress = if set_held { Progress::Done } else { moving };
    let rest_progress = if full.done {
        Progress::Done
    } else if !set_held {
        Progress::Pending
    } else if online_only && !waiting {
        Progress::OnlineOnly
    } else {
        moving
    };
    // The running step's numbers: the working set until it is held, then the whole folder.
    let shown = if set_held { whole } else { set };
    View {
        phase,
        active: !matches!(phase, Phase::Done),
        waiting_for,
        safe_to_disconnect: set_held,
        files_done: shown.held_files,
        files_total: shown.files,
        bytes_done: shown.held_bytes,
        bytes_total: shown.bytes,
        percent: percent(shown.held_bytes, shown.bytes, full.done),
        rate_bytes_per_s: if waiting { 0 } else { full.rate_bytes_per_s },
        eta_s: if waiting || online_only { None } else { full.eta_s },
        steps: vec![
            step(Step::Listed, Progress::Done, whole_listed(full)),
            step(Step::WorkingSet, set_progress, set),
            step(Step::Rest, rest_progress, whole),
        ],
    }
}

/// The listing's counts: every file is listed, none of its bytes counted as held.
fn whole_listed(full: &Full) -> Counts {
    Counts { files: full.files, bytes: full.bytes, held_files: full.files, held_bytes: 0 }
}

#[cfg(test)]
#[path = "bridge_tests.rs"]
mod tests;
