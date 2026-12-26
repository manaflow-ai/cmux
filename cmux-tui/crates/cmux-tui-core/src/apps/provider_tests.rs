use super::*;

#[test]
fn families_and_methods() {
    assert_eq!(family_of("app.settings.set"), "app.settings");
    assert_eq!(family_of("fs.pick"), "fs");
    assert!(FAMILIES.contains(&family_of("agent_cli.list")));
    assert!(FAMILIES.contains(&family_of("agent_chat.list")));
    assert!(FAMILIES.contains(&family_of("agent_tree.list")));
    assert_eq!(family_of("system_calendar.request_access"), "system_calendar");
    assert!(
        WAITS_FOR_USER.contains(&"system_calendar.request_access"),
        "the macOS prompt gets the user deadline, not a read's"
    );
    assert!(FAMILIES.contains(&family_of("system_calendar.events")));
    assert!(
        !FAMILIES.contains(&family_of("calendar.events.list")),
        "Google Calendar is not the Mac's"
    );
    assert!(!FAMILIES.contains(&family_of("agent.list")), "the daemon owns agent.*");
    let mut params = json!({ "provider": "github" });
    normalize_method(&mut params);
    assert_eq!(params["method"], "GET");
    let mut post = json!({ "method": "post" });
    normalize_method(&mut post);
    assert_eq!(post["method"], "POST");
}

/// A new `app.*` op must be a decision: the supervisor answers the ones
/// `calls::supervisor_app_op` names (storage, the pane flow, a view's kept
/// state); anything else in the catalog would silently go to the provider's
/// `app` family. The list is the one the call path routes by, so an op the
/// supervisor answers can never fail this test for want of a second copy.
#[test]
fn every_app_op_in_the_scope_table_has_a_known_owner() {
    for op in super::super::grants::ScopeTable::get().known_ops() {
        if family_of(&op) == "app" {
            assert!(
                super::super::calls::supervisor_app_op(&op),
                "{op}: decide its owner before adding it"
            );
        }
    }
    assert!(super::super::calls::supervisor_app_op("app.pane.close"));
    assert!(!super::super::calls::supervisor_app_op("app.settings.set"));
}
