//! Another machine of this person with this machine's own host name (macOS takes such a name from
//! the network, so two Macs often share one): the daemon key says which one is this machine.

use super::*;

fn named(host: &str) {
    crate::hand::pair::TEST_HOSTNAME.with_borrow_mut(|name| *name = Some(host.to_owned()));
}

/// This machine, another one of this person and a teammate's, all under one host name.
fn one_name() -> AddressBook {
    let mut book = book();
    book.daemons = vec![
        daemon("d-a", "studio", "person-1"),
        daemon("d-b", "studio", "person-1"),
        daemon("d-t", "studio", "person-2"),
    ];
    book.sessions = vec![session(B_ID, "fix-login", "studio", "d-b", "running")];
    book
}

fn listed(key: &str, host: &str) -> Vec<(String, String)> {
    vec![(key.to_owned(), host.to_owned())]
}

/// The other machine keeps its route and is let in when it dials; a teammate's never is.
#[tokio::test]
async fn a_machine_of_this_machines_host_name_keeps_its_route() {
    named("Studio.local");
    let hub = hub();
    hub.apply_mesh_book(one_name(), "person-1", Some("d-a"));
    assert_eq!(hub.mesh_book_route_machines(), listed("d-b", "studio"));
    assert_eq!(hub.mesh_book_machine("d-b").as_deref(), Some("studio"));
    assert_eq!(hub.mesh_book_machine("d-t"), None, "another person's machine");
    assert_eq!(hub.mesh_book_machine("d-a"), None, "this machine");
}

/// A second cmux on this very box has the same name too, and is no other machine.
#[test]
fn another_install_on_this_box_is_still_left_out() {
    named("studio");
    let here = |key: &str| key == "d-b";
    let machines = mine_by_key(&one_name(), "person-1", Some("d-a"), &here);
    assert!(machines.is_empty(), "{machines:?}");
    // Under a name of its own it is listed, as before.
    let mut book = one_name();
    book.daemons[1].host = "studio-trial".into();
    let machines = mine_by_key(&book, "person-1", Some("d-a"), &here);
    assert_eq!(machines.into_iter().collect::<Vec<_>>(), listed("d-b", "studio-trial"));
}

/// The network renames this machine while the daemon runs: no route is lost.
#[tokio::test]
async fn a_new_host_name_of_this_machine_drops_no_route() {
    named("laptop");
    let hub = hub();
    let mut book = one_name();
    book.daemons[0].host = "laptop".into();
    hub.apply_mesh_book(book.clone(), "person-1", Some("d-a"));
    assert_eq!(hub.mesh_book_route_machines(), listed("d-b", "studio"));
    named("studio");
    hub.apply_mesh_book(book, "person-1", Some("d-a"));
    assert_eq!(hub.mesh_book_route_machines(), listed("d-b", "studio"));
}

/// Until the hub has said which daemon this one is, only the name can tell it.
#[tokio::test]
async fn with_no_own_key_yet_the_name_still_leaves_this_machine_out() {
    named("studio");
    let hub = hub();
    hub.apply_mesh_book(one_name(), "person-1", None);
    assert!(hub.mesh_book_route_machines().is_empty());
}

/// The shared name means this machine or the other one: a call, a file or a chat by that name
/// goes to neither. The other machine goes by its id.
#[tokio::test]
async fn the_shared_name_names_neither_machine() {
    named("studio");
    let hub = hub();
    hub.apply_mesh_book(one_name(), "person-1", Some("d-a"));
    let machines = hub.mesh_book_machines();
    for name in ["studio", "Studio"] {
        assert_eq!(crate::machine_call_service::machine_key(&machines, name), None, "{name}");
        assert_eq!(crate::cmux_tui_service::book_machine(&machines, name), None, "{name}");
        let found = hub.mesh_book_find_settled(name, true, std::time::Duration::ZERO).await;
        assert_eq!(found, None, "{name}");
    }
    assert_eq!(crate::machine_call_service::machine_key(&machines, "d-b").as_deref(), Some("d-b"));
    let by_id = hub.mesh_book_find_settled("d-b", true, std::time::Duration::ZERO).await;
    assert_eq!(by_id, Some(("d-b".to_owned(), "studio".to_owned())));
    // Its chats would be listed as this machine's own (`studio/ID`), so they stay out.
    assert!(hub.mesh_book_row(&format!("studio/{B_ID}")).is_none());
}
