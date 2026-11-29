//! A new `cmux mcp serve` answers its first code-mode `tools/list` from the last answer stored
//! (`exec_listing`), so a chat's first turn no longer waits on the app's action catalog
//! (cmux#65869), then works the answer out again and tells the client when it changed.

use serde_json::{Value, json};

use super::{Fake, SharedBuffer};
use crate::cli::mcp::{Server, watch};

fn server(fake: Fake, dir: &std::path::Path) -> Server<Fake> {
    let mut server = Server::new(fake, None);
    server.code_mode = true;
    server.list_changed = true;
    server.exec_listings = Some(dir.to_path_buf());
    server
}

const START: &[&str] = &[
    r#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}"#,
    r#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#,
    r#"{"jsonrpc":"2.0","id":2,"method":"tools/list"}"#,
];

/// What `run` wrote for `START`: the `tools/list` answer, and whether it told the client the
/// list changed after it.
fn start(server: &mut Server<Fake>) -> (Value, bool) {
    let input = START.join("\n") + "\n";
    let buffer = SharedBuffer::default();
    assert_eq!(server.run(input.as_bytes(), &watch::Output::new(buffer.clone())), 0);
    let lines: Vec<Value> =
        buffer.text().lines().map(|line| serde_json::from_str(line).unwrap()).collect();
    let at = lines.iter().position(|m| m["id"] == 2).unwrap();
    let changed = lines[at + 1..]
        .iter()
        .any(|m| m["method"] == "notifications/tools/list_changed");
    (lines[at]["result"]["tools"].clone(), changed)
}

fn asked_actions(server: &Server<Fake>) -> bool {
    server.backend.sent.borrow().iter().any(|m| m["method"] == "action.list")
}

#[test]
fn the_first_answer_comes_from_the_last_one_and_is_checked_after() {
    let home = tempfile::tempdir().unwrap();
    let dir = home.path().join("mcp-upstreams");
    // No entry yet: worked out (the app asked) and stored.
    let mut first = server(Fake::with_actions(), &dir);
    let (listed, changed) = start(&mut first);
    assert!(asked_actions(&first));
    assert!(!changed);
    assert_eq!(listed[0]["name"], "cmux_exec");

    // The next serve answers with it before it asks the app anything.
    let mut next = server(Fake::with_actions(), &dir);
    next.handle(&serde_json::from_str(START[0]).unwrap());
    let answer = next.handle(&serde_json::from_str(START[2]).unwrap()).unwrap();
    assert_eq!(answer["result"]["tools"], listed);
    assert!(!asked_actions(&next), "the stored answer waited on the app");

    // Run whole: the same catalog, so the check after the answer finds nothing to tell.
    let mut same = server(Fake::with_actions(), &dir);
    let (again, changed) = start(&mut same);
    assert_eq!(again, listed);
    assert!(asked_actions(&same), "the stored answer is checked once it is sent");
    assert!(!changed);
}

#[test]
fn a_changed_catalog_is_told_once_and_stored() {
    let home = tempfile::tempdir().unwrap();
    let dir = home.path().join("mcp-upstreams");
    let (listed, _) = start(&mut server(Fake::with_actions(), &dir));
    // The app now has no actions: the stored answer goes out, then list_changed, and the next
    // list (the client's, after list_changed) is the app's as it is now.
    let mut changed_app = server(Fake::default(), &dir);
    let (stale, changed) = start(&mut changed_app);
    assert_eq!(stale, listed);
    let now = changed_app.handle(&serde_json::from_str(START[2]).unwrap()).unwrap();
    assert_ne!(now["result"]["tools"], listed, "the fake catalogs must differ");
    assert!(changed);
    // The entry is the new answer: the next serve neither sends a stale one nor tells.
    let (fresh, changed) = start(&mut server(Fake::default(), &dir));
    assert_eq!(fresh, now["result"]["tools"]);
    assert!(!changed);
}

/// A serve that cannot tell its client the list changed (Computer Use only) never answers from
/// the store.
#[test]
fn no_stored_answer_without_list_changed() {
    let home = tempfile::tempdir().unwrap();
    let dir = home.path().join("mcp-upstreams");
    start(&mut server(Fake::with_actions(), &dir));
    let mut quiet = server(Fake::with_actions(), &dir);
    quiet.list_changed = false;
    quiet.handle(&serde_json::from_str(START[0]).unwrap());
    quiet.handle(&serde_json::from_str(START[2]).unwrap());
    assert!(asked_actions(&quiet));
}
