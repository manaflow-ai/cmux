//! The composer machine chip on the phone: the same state and dot as the Mac's chip, decided by
//! `cmux-cloud-start-core` `machine_chip` (the rules the Mac's `machineChipModel.ts` draws). Swift
//! hands over what it holds about the chat's Cloud machine and draws the answer's word and dot; it
//! decides nothing. A stopped machine says Asleep on the chip, as on its card.

use cmux_cloud_start_core::machine_chip::{MachineChipFacts, machine_chip_dot, machine_chip_state};

/// The chip's state key (`ready`, `asleep`, `waking`, `machineFailed`, `leaving`, `reconnecting`,
/// `settingUp`, `copying`, `switching`, `capturing`, `restoring`, `partial`, `failed`) and its dot
/// (`none` at rest, `busy`, `idle`, `error`).
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct MachineChip {
    pub state: String,
    pub dot: String,
}

fn key<T: serde::Serialize>(value: T) -> String {
    serde_json::to_value(value).ok().and_then(|v| v.as_str().map(str::to_owned)).unwrap_or_default()
}

/// The chip for a chat's machine: `stage` is the account's record of it (`paused`, `booting`, ...),
/// `phase` the app's status phase for the chat's place, `moving_to_mac` whether a running move
/// comes back to the Mac.
#[uniffi::export]
pub fn machine_chip(stage: Option<String>, phase: Option<String>, moving_to_mac: bool) -> MachineChip {
    let facts = MachineChipFacts {
        move_state: None,
        phase: phase.as_deref(),
        moving_to_mac,
        stage: stage.as_deref(),
    };
    let state = machine_chip_state(&facts);
    MachineChip { state: key(state), dot: key(machine_chip_dot(state)) }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn chip(stage: Option<&str>, phase: Option<&str>) -> (String, String) {
        let c = machine_chip(stage.map(str::to_owned), phase.map(str::to_owned), false);
        (c.state, c.dot)
    }

    #[test]
    fn the_phone_draws_the_macs_states() {
        assert_eq!(chip(Some("paused"), None), ("asleep".into(), "idle".into()));
        assert_eq!(chip(Some("booting"), None), ("waking".into(), "busy".into()));
        assert_eq!(chip(Some("failed"), None), ("machineFailed".into(), "error".into()));
        assert_eq!(chip(Some("deleting"), None), ("leaving".into(), "idle".into()));
        assert_eq!(chip(Some("ready"), None), ("ready".into(), "none".into()));
        assert_eq!(chip(Some("ready"), Some("reconnecting")), ("reconnecting".into(), "busy".into()));
    }
}
