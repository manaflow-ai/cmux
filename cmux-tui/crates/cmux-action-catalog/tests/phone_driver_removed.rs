//! Bluetooth is the only real-iPhone driver iPhone Use offers (owner decision, 2026-12-11): the
//! XCTest runner and iPhone Mirroring drivers stay in the app's code but no caller may pick them.
//! So no `phone.*` action takes a `driver` argument, and none says it has a choice of drivers.

use cmux_action_catalog::actions;

#[test]
fn no_phone_action_takes_a_driver() {
    let phone: Vec<_> = actions().filter(|action| action.id.starts_with("phone.")).collect();
    assert!(phone.iter().any(|action| action.id == "phone.tap"), "the phone actions are listed");
    let offering: Vec<&str> = phone
        .iter()
        .filter(|action| action.arguments.iter().any(|argument| argument.name == "driver"))
        .map(|action| action.id)
        .collect();
    assert!(offering.is_empty(), "these phone actions still take driver: {offering:?}");
}

#[test]
fn phone_status_names_only_the_bluetooth_driver() {
    let status = cmux_action_catalog::find("phone.status").expect("phone.status is in the catalog");
    let text = status.description.unwrap_or_default();
    assert!(text.contains("Bluetooth"), "{text}");
    for other in ["xctest", "XCTest", "mirroring", "Mirroring"] {
        assert!(!text.contains(other), "{text}");
    }
}
