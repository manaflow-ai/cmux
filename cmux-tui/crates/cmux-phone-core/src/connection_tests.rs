//! Cable's checks read from real `devicectl` output (fixtures captured from Xcode 27's devicectl
//! 699.4 with identifiers replaced), its checklist and the choice between Cable and Bluetooth.
use super::*;
use serde_json::json;

fn fixture(name: &str) -> String {
    std::fs::read_to_string(format!("{}/tests/fixtures/{name}", env!("CARGO_MANIFEST_DIR")))
        .unwrap_or_else(|error| panic!("{name}: {error}"))
}

const UDID: &str = "00008140-0000000000000001";

/// Every reading of a ready phone: Xcode opened, trusted, Developer Mode on, DDI usable.
fn ready_readings() -> CableReadings {
    CableReadings {
        core_device_framework: true,
        devicectl_version: Some("699.4\n".into()),
        trusted: Some(true),
        lockdown_developer_mode: None,
        details: Some(fixture("devicectl-details-cable.json")),
        ddi_services: Some(fixture("devicectl-ddi-services.json")),
        list: Some(fixture("devicectl-list-cable.json")),
        udid: Some(UDID.into()),
    }
}

/// `details` with one field of its result replaced (`pointer` a JSON pointer).
fn details_with(pointer: &str, value: Value) -> String {
    let mut root: Value = serde_json::from_str(&fixture("devicectl-details-cable.json")).unwrap();
    *root.pointer_mut(pointer).unwrap() = value;
    root.to_string()
}

fn states(facts: &CableFacts) -> Vec<(CableStep, StepState)> {
    cable_steps(facts).into_iter().map(|row| (row.id, row.state)).collect()
}

#[test]
fn details_read_developer_mode_ddi_and_every_feature() {
    let details = parse_details(&fixture("devicectl-details-cable.json")).unwrap();
    assert_eq!(details.developer_mode, Some(true));
    assert_eq!(details.ddi_services_available, Some(true));
    assert_eq!(details.paired, Some(true));
    for feature in CABLE_FEATURES {
        assert!(details.features.iter().any(|f| f == feature), "{feature}");
    }
    let off = parse_details(&details_with(
        "/result/deviceProperties/developerModeStatus",
        json!("disabled"),
    ));
    assert_eq!(off.unwrap().developer_mode, Some(false));
    // A failed run's error document has no result.
    assert_eq!(parse_details(r#"{"info":{"outcome":"failed"},"error":{"code":4000}}"#), None);
    assert_eq!(parse_details("not json"), None);
}

#[test]
fn ddi_services_read_is_usable() {
    assert_eq!(parse_ddi_usable(&fixture("devicectl-ddi-services.json")), Some(true));
    let mut root: Value = serde_json::from_str(&fixture("devicectl-ddi-services.json")).unwrap();
    root["result"]["ddiMetadata"]["isUsable"] = json!(false);
    assert_eq!(parse_ddi_usable(&root.to_string()), Some(false));
    assert_eq!(parse_ddi_usable(r#"{"result":{}}"#), None);
}

/// The list names a phone whose tunnel is down with only a few capabilities (captured so): the
/// list alone can't say developer tools are ready, details can.
#[test]
fn the_list_finds_the_phone_by_udid_or_identifier_with_its_few_capabilities() {
    let list = fixture("devicectl-list-cable.json");
    let by_udid = list_features(&list, UDID).unwrap();
    assert!(by_udid.iter().any(|f| f == "com.apple.coredevice.feature.connectdevice"));
    assert!(!by_udid.iter().any(|f| f == CABLE_FEATURES[0]));
    assert_eq!(list_features(&list, "e4058da9-f4c7-52dd-951d-0354061b8e89"), Some(by_udid));
    assert_eq!(list_features(&list, "00008140-FFFF"), None);
}

#[test]
fn a_ready_phone_has_every_cable_step_done() {
    let facts = cable_facts(&ready_readings());
    assert_eq!(
        facts,
        CableFacts {
            xcode: Some(true),
            trusted: Some(true),
            developer_mode: Some(true),
            developer_tools: Some(true),
            missing_features: vec![],
        }
    );
    assert!(states(&facts).iter().all(|(_, state)| *state == StepState::Done));
    assert!(facts.is_ready());
}

#[test]
fn xcode_needs_both_the_framework_and_an_answering_devicectl() {
    for (framework, version) in [(false, Some("699.4")), (true, None), (true, Some("  "))] {
        let readings = CableReadings {
            core_device_framework: framework,
            devicectl_version: version.map(str::to_owned),
            ..ready_readings()
        };
        let facts = cable_facts(&readings);
        assert_eq!(facts.xcode, Some(false), "{framework} {version:?}");
        // Without Xcode the later steps are unread, not missing.
        assert_eq!(
            states(&facts),
            vec![
                (CableStep::Xcode, StepState::Current),
                (CableStep::Trust, StepState::Todo),
                (CableStep::DeveloperMode, StepState::Todo),
                (CableStep::DeveloperTools, StepState::Todo),
            ]
        );
        assert_eq!(facts.trusted, None);
        assert_eq!(facts.developer_tools, None);
    }
}

#[test]
fn an_untrusted_phone_stops_at_trust() {
    let facts =
        cable_facts(&CableReadings { trusted: Some(false), details: None, ..ready_readings() });
    assert_eq!(facts.blocker(), Some((CableStep::Trust, StepState::Current)));
    assert_eq!(facts.developer_mode, None);
    // Without lockdown's answer, details' pairing state says it.
    let paired = cable_facts(&CableReadings { trusted: None, ..ready_readings() });
    assert_eq!(paired.trusted, Some(true));
}

#[test]
fn developer_mode_off_is_the_step_and_lockdown_answers_without_details() {
    let readings = CableReadings {
        details: Some(details_with(
            "/result/deviceProperties/developerModeStatus",
            json!("disabled"),
        )),
        ..ready_readings()
    };
    let facts = cable_facts(&readings);
    assert_eq!(facts.blocker(), Some((CableStep::DeveloperMode, StepState::Current)));
    assert_eq!(facts.developer_tools, None);
    let lockdown = cable_facts(&CableReadings {
        details: None,
        lockdown_developer_mode: Some(false),
        ..ready_readings()
    });
    assert_eq!(lockdown.developer_mode, Some(false));
    // Neither says: unread, the step shows as unknown, never as off.
    let unread = cable_facts(&CableReadings { details: None, ..ready_readings() });
    assert_eq!(unread.blocker(), Some((CableStep::DeveloperMode, StepState::Unknown)));
}

#[test]
fn developer_tools_need_a_usable_ddi_and_both_features() {
    let mut ddi: Value = serde_json::from_str(&fixture("devicectl-ddi-services.json")).unwrap();
    ddi["result"]["ddiMetadata"]["isUsable"] = json!(false);
    let unusable =
        cable_facts(&CableReadings { ddi_services: Some(ddi.to_string()), ..ready_readings() });
    assert_eq!(unusable.blocker(), Some((CableStep::DeveloperTools, StepState::Current)));

    // The digitizer missing from details and from the list.
    let mut details: Value =
        serde_json::from_str(&fixture("devicectl-details-cable.json")).unwrap();
    details["result"]["capabilities"]
        .as_array_mut()
        .unwrap()
        .retain(|c| c["featureIdentifier"] != CABLE_FEATURES[1]);
    let missing =
        cable_facts(&CableReadings { details: Some(details.to_string()), ..ready_readings() });
    assert_eq!(missing.developer_tools, Some(false));
    assert_eq!(missing.missing_features, vec![CABLE_FEATURES[1].to_owned()]);

    // No ddiServices answer: details' ddiServicesAvailable decides.
    let from_details = cable_facts(&CableReadings { ddi_services: None, ..ready_readings() });
    assert_eq!(from_details.developer_tools, Some(true));
    let none = cable_facts(&CableReadings {
        ddi_services: None,
        details: Some(details_with("/result/deviceProperties/ddiServicesAvailable", json!(null))),
        ..ready_readings()
    });
    assert_eq!(none.blocker(), Some((CableStep::DeveloperTools, StepState::Unknown)));
}

fn facts_blocked_at(step: Option<CableStep>, state: StepState) -> CableFacts {
    let mut facts = CableFacts {
        xcode: Some(true),
        trusted: Some(true),
        developer_mode: Some(true),
        developer_tools: Some(true),
        missing_features: vec![],
    };
    let value = if state == StepState::Unknown { None } else { Some(false) };
    match step {
        Some(CableStep::Xcode) => facts.xcode = value,
        Some(CableStep::Trust) => facts.trusted = value,
        Some(CableStep::DeveloperMode) => facts.developer_mode = value,
        Some(CableStep::DeveloperTools) => facts.developer_tools = value,
        None => {}
    }
    facts
}

#[test]
fn automatic_uses_cable_when_every_step_is_done() {
    let choice = choose(Preference::Automatic, &facts_blocked_at(None, StepState::Done), true);
    assert_eq!(
        choice,
        Choice {
            connection: Connection::Cable,
            preference: Preference::Automatic,
            reason: Reason::CableReady,
            step: None,
            cable_ready: true,
        }
    );
}

#[test]
fn automatic_uses_bluetooth_and_names_the_cable_step_left() {
    for step in CableStep::ALL {
        let choice =
            choose(Preference::Automatic, &facts_blocked_at(Some(step), StepState::Current), true);
        assert_eq!(choice.connection, Connection::Bluetooth, "{step:?}");
        assert_eq!(choice.reason, Reason::CableStep, "{step:?}");
        assert_eq!(choice.step, Some(step));
        assert!(!choice.cable_ready);
    }
    let checking = choose(
        Preference::Automatic,
        &facts_blocked_at(Some(CableStep::DeveloperMode), StepState::Unknown),
        true,
    );
    assert_eq!(
        (checking.connection, checking.reason),
        (Connection::Bluetooth, Reason::CableChecking)
    );
    assert_eq!(message(&checking), "Bluetooth while cmux checks the Cable steps.");
    let dev_mode = choose(
        Preference::Automatic,
        &facts_blocked_at(Some(CableStep::DeveloperMode), StepState::Current),
        true,
    );
    assert_eq!(message(&dev_mode), "Bluetooth, because Developer Mode is off on the iPhone.");
}

/// Until this app has the Cable driver, Automatic stays on Bluetooth even with every step done.
#[test]
fn automatic_without_the_cable_driver_is_bluetooth() {
    let choice = choose(Preference::Automatic, &facts_blocked_at(None, StepState::Done), false);
    assert_eq!(
        (choice.connection, choice.reason),
        (Connection::Bluetooth, Reason::CableNotAvailable)
    );
    assert!(choice.cable_ready);
    assert!(message(&choice).contains("can't use Cable yet"));
}

/// The person's choice holds: Cable stays Cable while a step is left (no silent Bluetooth), and
/// Bluetooth stays Bluetooth when Cable is ready.
#[test]
fn a_chosen_connection_is_kept() {
    let blocked = facts_blocked_at(Some(CableStep::Trust), StepState::Current);
    let cable = choose(Preference::Cable, &blocked, true);
    assert_eq!(
        (cable.connection, cable.reason, cable.step),
        (Connection::Cable, Reason::Chosen, Some(CableStep::Trust))
    );
    assert!(
        message(&cable).contains("not ready: the iPhone is not plugged in and trusted"),
        "{}",
        message(&cable)
    );
    let missing_driver = choose(Preference::Cable, &blocked, false);
    assert_eq!(missing_driver.reason, Reason::CableNotAvailable);
    let bluetooth = choose(Preference::Bluetooth, &facts_blocked_at(None, StepState::Done), true);
    assert_eq!(
        (bluetooth.connection, bluetooth.reason, bluetooth.step),
        (Connection::Bluetooth, Reason::Chosen, None)
    );
    assert!(bluetooth.cable_ready);
}

#[test]
fn preferences_parse_their_setting_values() {
    for preference in Preference::ALL {
        assert_eq!(Preference::parse(preference.as_str()), Some(preference));
    }
    assert_eq!(Preference::parse("usb"), Some(Preference::Cable));
    assert_eq!(Preference::parse("wifi"), None);
    assert_eq!(Preference::default(), Preference::Automatic);
}

/// The app's door: `iphone_cable_facts` reads the raw answers, `iphone_connection` answers the
/// checklist and the choice in the wire names Swift decodes.
#[test]
fn the_ops_answer_facts_steps_and_the_choice() {
    let request = json!({
        "op": "iphone_cable_facts",
        "core_device_framework": true,
        "devicectl_version": "699.4",
        "trusted": true,
        "details": details_with("/result/deviceProperties/developerModeStatus", json!("disabled")),
        "udid": UDID,
    });
    let reply: Value =
        serde_json::from_slice(&crate::respond(request.to_string().as_bytes()).unwrap()).unwrap();
    assert_eq!(
        reply["facts"],
        json!({"xcode": true, "trusted": true, "developer_mode": false, "developer_tools": null, "missing_features": []})
    );
    let request = json!({"op": "iphone_connection", "preference": "automatic", "facts": reply["facts"], "cable_driver": true});
    let reply: Value =
        serde_json::from_slice(&crate::respond(request.to_string().as_bytes()).unwrap()).unwrap();
    assert_eq!(
        reply["steps"],
        json!([
            {"id": "xcode", "state": "done"},
            {"id": "trust", "state": "done"},
            {"id": "developerMode", "state": "current"},
            {"id": "developerTools", "state": "todo"},
        ])
    );
    assert_eq!(
        reply["choice"],
        json!({"connection": "bluetooth", "preference": "automatic", "reason": "cable_step", "step": "developerMode", "cable_ready": false})
    );
    assert_eq!(reply["message"], "Bluetooth, because Developer Mode is off on the iPhone.");
    // No preference or an unknown one is Automatic.
    let request = json!({"op": "iphone_connection", "preference": "wifi"});
    let reply: Value =
        serde_json::from_slice(&crate::respond(request.to_string().as_bytes()).unwrap()).unwrap();
    assert_eq!(reply["choice"]["preference"], "automatic");
    assert_eq!(reply["choice"]["reason"], "cable_not_available");
}
