use super::*;

fn state(stage: Option<&str>, phase: Option<&str>) -> MachineChipState {
    machine_chip_state(&MachineChipFacts { stage, phase, ..Default::default() })
}

#[test]
fn a_stopped_machine_is_asleep_on_the_chip_as_on_its_card() {
    assert_eq!(state(Some("paused"), None), MachineChipState::Asleep);
    assert_eq!(state(Some("pausing"), None), MachineChipState::Asleep);
    assert_eq!(state(None, Some("sleeping")), MachineChipState::Asleep);
    assert_eq!(state(None, Some("paused_spend_cap")), MachineChipState::Asleep);
    assert_eq!(machine_chip_dot(MachineChipState::Asleep), MachineChipDot::Idle);
    assert_eq!(serde_json::to_value(MachineChipState::Asleep).unwrap(), "asleep");
}

#[test]
fn the_machines_stage_says_waking_failed_or_leaving_when_nothing_else_does() {
    for stage in ["requesting", "creating", "booting", "connecting", "resuming"] {
        assert_eq!(state(Some(stage), None), MachineChipState::Waking, "{stage}");
    }
    assert_eq!(state(Some("failed"), None), MachineChipState::MachineFailed);
    assert_eq!(state(Some("deleting"), None), MachineChipState::Leaving);
    assert_eq!(state(Some("ready"), None), MachineChipState::Ready);
    assert_eq!(state(None, None), MachineChipState::Ready);
    assert_eq!(machine_chip_dot(MachineChipState::Waking), MachineChipDot::Busy);
    assert_eq!(machine_chip_dot(MachineChipState::MachineFailed), MachineChipDot::Error);
    assert_eq!(machine_chip_dot(MachineChipState::Leaving), MachineChipDot::Idle);
    assert_eq!(machine_chip_dot(MachineChipState::Ready), MachineChipDot::None);
}

#[test]
fn a_move_wins_over_the_status_and_the_status_over_the_stage() {
    let moving = MachineChipFacts {
        move_state: Some(ChipState::Copying),
        phase: Some("reconnecting"),
        stage: Some("paused"),
        ..Default::default()
    };
    assert_eq!(machine_chip_state(&moving), MachineChipState::Copying);
    assert_eq!(state(Some("paused"), Some("reconnecting")), MachineChipState::Reconnecting);
    let back =
        MachineChipFacts { phase: Some("moving"), moving_to_mac: true, ..Default::default() };
    assert_eq!(machine_chip_state(&back), MachineChipState::Capturing);
    assert_eq!(state(None, Some("moving")), MachineChipState::Copying);
    assert_eq!(state(None, Some("preparing")), MachineChipState::SettingUp);
    assert_eq!(state(None, Some("move_failed")), MachineChipState::Failed);
    let partial = MachineChipFacts { move_state: Some(ChipState::Partial), ..Default::default() };
    assert_eq!(machine_chip_dot(machine_chip_state(&partial)), MachineChipDot::Error);
}

/// The one table the Mac webview runs too (machineChipModel.test.ts): the composer chip and Session Info's
/// machine row read the same answers as this module, so the three cannot drift.
#[test]
fn every_client_draws_the_shared_table() {
    let table: serde_json::Value =
        serde_json::from_str(include_str!("machine_chip_cases.json")).unwrap();
    let cases = table["cases"].as_array().unwrap();
    assert!(cases.len() > 20);
    for case in cases {
        let facts = &case["facts"];
        let move_state =
            facts.get("move").map(|m| serde_json::from_value::<ChipState>(m.clone()).unwrap());
        let got = machine_chip_state(&MachineChipFacts {
            move_state,
            phase: facts.get("phase").and_then(|v| v.as_str()),
            moving_to_mac: facts.get("movingToMac").and_then(|v| v.as_bool()).unwrap_or(false),
            stage: facts.get("stage").and_then(|v| v.as_str()),
        });
        assert_eq!(serde_json::to_value(got).unwrap(), case["state"], "{case}");
        assert_eq!(serde_json::to_value(machine_chip_dot(got)).unwrap(), case["dot"], "{case}");
    }
}
