use super::super::display_sender;
use super::*;
/// An authenticated sender whose label is its name reads as the name alone: `NAME (label: NAME)`
/// read as an address an agent replied to and bounced (2026-11-29, leo-relay). A label that is
/// not the name still shows, and the shown string maps back to the address it decorates; a
/// self-declared label never does.
#[test]
fn a_shown_sender_is_its_address_or_maps_back_to_it() {
    let name = "lane-host-b/start-matrix-phone";
    let sender = json!({"label": name, "labelDeclared": true, "authenticated": true});
    assert_eq!(display_sender(&sender, name), name);
    let other = json!({"label": "Riley", "labelDeclared": true, "authenticated": true});
    let shown = display_sender(&other, name);
    assert_eq!(shown, format!("{name} (label: Riley)"));
    assert_eq!(address_of_shown(&shown), Some(name));
    assert_eq!(address_of_shown(&format!("{name} (label: {name})")), Some(name));
    assert_eq!(address_of_shown(name), None);
    assert_eq!(address_of_shown("dot (self-declared, unauthenticated)"), None);
    assert_eq!(address_of_shown(" (label: x)"), None);
}
