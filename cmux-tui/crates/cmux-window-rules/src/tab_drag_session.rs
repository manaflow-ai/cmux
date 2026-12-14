//! The tab drag session's pure decisions, ported from the app's `TabDragSession` and
//! `TabDragSession+Commit` (step A of the Swift-to-Rust move in RFD why-swift; the Swift stays
//! until the app-ffi re-pin, then goes). No I/O, no indexing. The in-strip rules are
//! `tab_strip_drag`; the drop and move rules are `cmux-layout-reducer`'s.
//!
//! - [`sample_velocity`]: the pointer velocity after a sample (smoothed).
//! - [`release_velocity`]: the velocity carried into a release (zero once the pointer stopped).
//! - [`commit_path`]: whether an outcome runs a daemon command for the dragged item, or settles at once as not landed.
//! - [`gap_slot`]: where a new workspace goes for the sidebar's last drop.
//! - [`refuses_generic`]: whether a move that did not land says the generic reason.
//! - [`restores_early_reveal`]: whether a refused move puts the window back on the workspace it showed.
//! - [`reveals_landed`]: whether a landed drop's view change applies (not across machines).

use serde::{Deserialize, Serialize};

/// A pointer velocity in points per second.
#[derive(Clone, Copy, Debug, Default, PartialEq, Deserialize, Serialize)]
pub struct Velocity {
    pub dx: f64,
    pub dy: f64,
}

/// A pointer sample: screen point and the time it was taken, in seconds.
#[derive(Clone, Copy, Debug, Default, PartialEq, Deserialize, Serialize)]
pub struct Sample {
    pub x: f64,
    pub y: f64,
    pub time: f64,
}

/// The velocity after `now`, given the `previous` velocity and the `last` sample: the instant
/// velocity weighs 0.6, the previous 0.4. Unchanged without a last sample or when time did not advance.
pub fn sample_velocity(previous: Velocity, last: Option<Sample>, now: Sample) -> Velocity {
    let Some(last) = last else { return previous };
    if now.time <= last.time {
        return previous;
    }
    let dt = now.time - last.time;
    Velocity {
        dx: previous.dx * 0.4 + (now.x - last.x) / dt * 0.6,
        dy: previous.dy * 0.4 + (now.y - last.y) / dt * 0.6,
    }
}

/// The velocity to carry into a release at `time`: zero when the pointer had stopped
/// (no sample in the last 50 ms) or never moved.
pub fn release_velocity(velocity: Velocity, last: Option<Sample>, time: f64) -> Velocity {
    match last {
        Some(last) if time - last.time <= 0.05 => velocity,
        _ => Velocity::default(),
    }
}

/// What is dragged.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub enum Item {
    /// A daemon tab.
    Tab,
    /// A tab group.
    Group,
    /// Sidebar workspaces.
    Workspaces,
}

/// How a tab drag ends (the kind of `TabDragOutcome`).
#[derive(Clone, Copy, Debug, PartialEq, Eq, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub enum Outcome {
    Strip,
    NewSplit,
    NewColumn,
    NewDock,
    NewWorkspace,
    Workspace,
    TearOff,
    MoveWindow,
    MoveWorkspaceToNewWindow,
    MoveWorkspace,
    Cancel,
}

/// What a commit does for an item and an outcome.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub enum Commit {
    /// One daemon command runs; its response settles the drag.
    Run,
    /// No command: the drag settles as not landed (the source strip is restored).
    Springs,
}

/// Whether `outcome` runs a command for `item`. A workspaces item has none here (its own path
/// commits); a group has no dock; the window moves and a cancel send nothing.
pub fn commit_path(item: Item, outcome: Outcome) -> Commit {
    match (item, outcome) {
        (Item::Workspaces, _) => Commit::Springs,
        (_, Outcome::MoveWindow | Outcome::MoveWorkspaceToNewWindow | Outcome::MoveWorkspace) => {
            Commit::Springs
        }
        (_, Outcome::Cancel) => Commit::Springs,
        (Item::Group, Outcome::NewDock) => Commit::Springs,
        _ => Commit::Run,
    }
}

/// The sidebar's last drop, as the new workspace's slot reads it.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub enum LastDrop {
    /// A new workspace at a gap; `resolves` when the gap exists in the sidebar's sections.
    NewWorkspace {
        resolves: bool,
    },
    IntoGroup,
    IntoWorkspace,
}

/// The slot a new workspace takes.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub enum Slot {
    /// No slot: the workspace is placed where the window puts a new one.
    None,
    Gap,
    EndOfGroup,
}

/// The slot for the sidebar's `last` drop (none when the sidebar had no drop).
pub fn gap_slot(last: Option<LastDrop>) -> Slot {
    match last {
        Some(LastDrop::NewWorkspace { resolves: true }) => Slot::Gap,
        Some(LastDrop::IntoGroup) => Slot::EndOfGroup,
        Some(LastDrop::NewWorkspace { resolves: false } | LastDrop::IntoWorkspace) | None => {
            Slot::None
        }
    }
}

/// Whether a move that did not land (`ok` false) says the generic reason: not for a cancel, and
/// not when the layer that refused already showed one (`shown_now` moved past `shown_before`).
pub fn refuses_generic(ok: bool, outcome: Outcome, shown_before: u64, shown_now: u64) -> bool {
    !ok && outcome != Outcome::Cancel && shown_now == shown_before
}

/// Facts of a refused move the drop already showed.
#[derive(Clone, Copy, Debug, Default, PartialEq, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct EarlyReveal {
    pub ok: bool,
    pub revealed_early: bool,
    /// The workspace the window showed before the drop.
    pub has_revealed_from: bool,
    /// The window still shows the workspace the tabs landed in.
    pub shows_landed: bool,
    /// The workspace shown before still exists.
    pub from_exists: bool,
}

/// Whether the window selects the workspace it showed before: the move was refused after the
/// drop showed it, the window still shows the landing, and the earlier workspace still exists.
pub fn restores_early_reveal(facts: EarlyReveal) -> bool {
    !facts.ok
        && facts.revealed_early
        && facts.has_revealed_from
        && facts.shows_landed
        && facts.from_exists
}

/// Whether a landed drop's view change applies: not when the workspace it landed in is on
/// another machine's daemon than the source pane's.
pub fn reveals_landed(landed_on_other_machine: bool) -> bool {
    !landed_on_other_machine
}

#[cfg(test)]
#[path = "tab_drag_session_tests.rs"]
mod tests;
