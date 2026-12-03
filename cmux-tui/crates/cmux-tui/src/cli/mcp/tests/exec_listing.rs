//! A new `cmux mcp serve` answers its first code-mode `tools/list` from the last answer stored
//! (`exec_listing`), or with what it knows when none is stored, so a chat's first turn no longer
//! waits on the app's action catalog or its other servers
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
    r#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"clientInfo":{"name":"claude-code"}}}"#,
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
    let changed = lines[at + 1..].iter().any(|m| m["method"] == "notifications/tools/list_changed");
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
    let (_, changed) = start(&mut first);
    assert!(asked_actions(&first));
    assert!(changed, "the first answer lacked the app's families");
    let listed =
        first.handle(&serde_json::from_str(START[2]).unwrap()).unwrap()["result"]["tools"].clone();
    assert_eq!(listed[0]["name"], "cmux_exec");

    // The next serve answers with it before it asks the app anything.
    let mut next = server(Fake::with_actions(), &dir);
    next.handle(&serde_json::from_str(START[0]).unwrap());
    next.handle(&serde_json::from_str(START[1]).unwrap());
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
    quiet.handle(&serde_json::from_str(START[1]).unwrap());
    quiet.handle(&serde_json::from_str(START[2]).unwrap());
    assert!(asked_actions(&quiet));
}

fn first_list_asks_the_app(server: &mut Server<Fake>, lines: &[&str]) -> bool {
    for line in lines {
        server.handle(&serde_json::from_str(line).unwrap());
    }
    asked_actions(server)
}

/// A client that keeps its first list (Codex, opencode: no `list_changed` re-list) never gets a
/// stored answer: it would keep it for its whole thread. Nor does a client that lists before it
/// is initialized, which the server cannot yet tell the list changed (review of cmux#66218).
#[test]
fn only_an_initialized_client_that_relists_gets_a_stored_answer() {
    let home = tempfile::tempdir().unwrap();
    let dir = home.path().join("mcp-upstreams");
    start(&mut server(Fake::with_actions(), &dir));
    let codex = r#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"clientInfo":{"name":"codex-mcp-client"}}}"#;
    assert!(first_list_asks_the_app(
        &mut server(Fake::with_actions(), &dir),
        &[codex, START[1], START[2]]
    ));
    assert!(first_list_asks_the_app(
        &mut server(Fake::with_actions(), &dir),
        &[START[0], START[2]]
    ));
    assert!(!first_list_asks_the_app(&mut server(Fake::with_actions(), &dir), START));
}

/// An answer worked out while the app does not answer lacks its families: it never replaces the
/// whole one stored, nor tells the client the list changed.
#[test]
fn an_answer_without_the_app_is_never_stored() {
    let home = tempfile::tempdir().unwrap();
    let dir = home.path().join("mcp-upstreams");
    let (whole, _) = start(&mut server(Fake::with_actions(), &dir));
    let down = || Fake { fail_apps: true, ..Fake::with_actions() };
    let (sent, changed) = start(&mut server(down(), &dir));
    assert_eq!(sent, whole, "the stored answer goes out");
    assert!(!changed, "a list without the app is not news");
    let (again, _) = start(&mut server(Fake::with_actions(), &dir));
    assert_eq!(again, whole, "the whole answer is still the one stored");
}

/// With nothing stored (a fresh Cloud VM), Claude's first turn does not wait on the app or the
/// other servers: the first answer is what is known without asking, the whole one is worked
/// out once it is sent, stored, and told.
#[test]
fn with_nothing_stored_the_first_answer_asks_nothing() {
    let home = tempfile::tempdir().unwrap();
    let dir = home.path().join("mcp-upstreams");
    let mut fresh = server(Fake::with_actions(), &dir);
    assert!(!first_list_asks_the_app(&mut fresh, START), "the first answer waited on the app");
    let sent = fresh.handle(&serde_json::from_str(START[2]).unwrap()).unwrap();
    assert_eq!(sent["result"]["tools"][0]["name"], "cmux_exec");

    let mut whole = server(Fake::with_actions(), &dir);
    let (known, changed) = start(&mut whole);
    assert!(changed, "the whole answer differs from the known one: the client is told");
    let now = whole.handle(&serde_json::from_str(START[2]).unwrap()).unwrap();
    assert_ne!(known, now["result"]["tools"]);
    // Stored: the next serve answers with the whole one and has nothing to tell.
    let (next, changed) = start(&mut server(Fake::with_actions(), &dir));
    assert_eq!(next, now["result"]["tools"]);
    assert!(!changed);
}
