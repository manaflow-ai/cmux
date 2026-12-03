//! The composer machine chip's state and dot, decided once for every client.
//!
//! The Mac's chip (`webviews/src/agent-session/acpmux/machine/machineChipModel.ts`) and the phone's
//! (cmux-next-ios, through cmux-mobile-link-ffi `machine_chip`) draw the same states from the same
//! facts: a move in flight ([`ChipState`], `moves::place::chip_state`), the app's status phase for the
//! chat's place, and the account's record of the chat's Cloud machine (its `stage`). A move wins, then
//! the app's status, then the machine's own stage. A stopped machine says Asleep everywhere: the chip
//! and its card use one word.
//!
//! Leo, 2026-12-01: "that area is where we can have our machine sort of drop down thing".

use serde::{Deserialize, Serialize};

use crate::moves::place::ChipState;

/// What the chip says. `Ready` draws no word (the machine's name says it); `Leaving` is a grey dot
/// with no word.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum MachineChipState {
    Ready,
    SettingUp,
    Copying,
    Switching,
    Capturing,
    Restoring,
    Partial,
    Failed,
    /// The destination refused the move (Rust `ChipState::NotMoved`): the chat never left.
    NotMoved,
    /// The machine is stopped: the chip and its card say Asleep.
    Asleep,
    Reconnecting,
    Waking,
    MachineFailed,
    Leaving,
}

/// The dot: none at rest (the machine's own icon says it is there), one steady yellow dot for
/// every busy state (no pulse), grey while asleep or leaving, red on a failure.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum MachineChipDot {
    None,
    Busy,
    Idle,
    Error,
}

/// The facts a client holds about the chat's machine.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct MachineChipFacts<'a> {
    /// The move in flight or the one that just failed (`View::chip_state`).
    pub move_state: Option<ChipState>,
    /// The app's status phase for the chat's place (`preparing`, `moving`, `move_failed`,
    /// `reconnecting`, `sleeping`, `paused_spend_cap`, `paused_pool_spent`).
    pub phase: Option<&'a str>,
    /// With phase `moving`: the move comes back to the Mac.
    pub moving_to_mac: bool,
    /// The account's record of the chat's Cloud machine (`paused`, `booting`, `failed`, ...).
    pub stage: Option<&'a str>,
}

/// Stages of a machine on its way up (the card says Waking).
const WAKING: &[&str] = &["requesting", "creating", "booting", "connecting", "resuming"];

impl From<ChipState> for MachineChipState {
    fn from(state: ChipState) -> Self {
        match state {
            ChipState::SettingUp => Self::SettingUp,
            ChipState::Copying => Self::Copying,
            ChipState::Switching => Self::Switching,
            ChipState::Capturing => Self::Capturing,
            ChipState::Restoring => Self::Restoring,
            ChipState::Partial => Self::Partial,
            ChipState::Failed => Self::Failed,
            ChipState::NotMoved => Self::NotMoved,
        }
    }
}

/// The chip's state: a move first, then the app's status, then the machine's own stage.
pub fn machine_chip_state(facts: &MachineChipFacts<'_>) -> MachineChipState {
    if let Some(state) = facts.move_state {
        return state.into();
    }
    let from_phase = match facts.phase {
        Some("preparing") => MachineChipState::SettingUp,
        Some("moving") if facts.moving_to_mac => MachineChipState::Capturing,
        Some("moving") => MachineChipState::Copying,
        Some("move_failed") => MachineChipState::Failed,
        Some("reconnecting") => MachineChipState::Reconnecting,
        Some("sleeping" | "paused_spend_cap" | "paused_pool_spent") => MachineChipState::Asleep,
        _ => MachineChipState::Ready,
    };
    if from_phase != MachineChipState::Ready {
        return from_phase;
    }
    match facts.stage {
        Some("paused" | "pausing") => MachineChipState::Asleep,
        Some(stage) if WAKING.contains(&stage) => MachineChipState::Waking,
        Some("failed") => MachineChipState::MachineFailed,
        Some("deleting") => MachineChipState::Leaving,
        _ => MachineChipState::Ready,
    }
}

/// The dot for `state`.
pub fn machine_chip_dot(state: MachineChipState) -> MachineChipDot {
    match state {
        MachineChipState::Ready => MachineChipDot::None,
        MachineChipState::Asleep | MachineChipState::Leaving => MachineChipDot::Idle,
        MachineChipState::Failed
        | MachineChipState::Partial
        | MachineChipState::NotMoved
        | MachineChipState::MachineFailed => MachineChipDot::Error,
        _ => MachineChipDot::Busy,
    }
}

#[cfg(test)]
#[path = "machine_chip_tests.rs"]
mod tests;
