use std::io::{BufRead, BufReader, Write};
use std::os::unix::net::UnixListener;
use std::path::Path;

use serde_json::json;

use super::*;
use crate::github_cli::{ask_agent, credential_get, refused};

fn denied(reason: &str) -> Refused {
    let mut e = refused("policy.denied", "no");
    e.reason = Some(reason.to_owned());
    e
}

#[test]
fn a_team_with_no_connection_is_told_how_to_connect_and_the_machine_is_not_refused() {
    let none = from_answers(Ok(json!({"ok": true, "connected": false})), None, 7);
    assert_eq!(none.connection, Connection::NotConnected);
    let said = note(&none).expect("a note");
    assert!(said.contains("GitHub is not connected"), "{said}");
    assert!(said.contains(CONNECT_GITHUB), "the connect action, in the words every surface uses");
    assert!(said.contains("Everything else on this machine works"), "{said}");
    // The agent's refusal answer for a team with no installation reads the same.
    let refusal = json!({"ok": false, "error": {"code": "integration.not_found", "message": "x"}});
    assert_eq!(from_answers(Ok(refusal), None, 7).connection, Connection::NotConnected);
    assert_eq!(
        from_answers(Err(refused("integration.not_found", "x")), None, 7).connection,
        Connection::NotConnected
    );
}

#[test]
fn an_owner_without_the_app_names_the_owner_and_the_install() {
    let status = Ok(json!({"ok": true, "connected": true, "login": "me"}));
    let state = from_answers(status, Some(("acme/site", Err(denied("owner_not_connected")))), 7);
    assert_eq!(state.connection, Connection::Connected);
    assert_eq!(state.repo_access.as_deref(), Some("policy.denied"));
    let said = note(&state).expect("a note");
    assert!(said.contains("not installed on acme"), "{said}");
    assert!(said.contains("acme/site"), "{said}");
}

#[test]
fn a_working_connection_or_an_unknown_one_says_nothing() {
    let status = Ok(json!({"ok": true, "connected": true, "login": "me"}));
    let ok = from_answers(status, Some(("me/r", Ok(()))), 7);
    assert_eq!(ok.connection, Connection::Connected);
    assert_eq!(ok.repo_access.as_deref(), Some("ok"));
    assert_eq!(note(&ok), None);
    let outage = Err(refused("integration.unavailable", "down"));
    let unknown = from_answers(outage, None, 7);
    assert_eq!(unknown.connection, Connection::Unknown);
    assert_eq!(note(&unknown), None, "an outage is not 'not connected'");
    // A token for the repo proves the connection, whatever the status read said.
    let proved = from_answers(Err(refused("vm.agent_unreachable", "x")), Some(("me/r", Ok(()))), 7);
    assert_eq!(proved.connection, Connection::Connected);
}

#[test]
fn the_warm_ask_is_the_first_one_a_push_makes() {
    let ask = warm_ask("o/r").unwrap();
    assert_eq!(ask, credential_asks("o/r", GitOp::Push, false)[0]);
    assert_eq!(ask.permissions.get("contents").and_then(Value::as_str), Some("write"));
    assert!(warm_ask("not a repo").is_none());
}

#[test]
fn a_later_token_marks_a_stale_not_connected_file_connected() {
    let none = from_answers(Ok(json!({"ok": true, "connected": false})), None, 7);
    let fixed = after_mint(&none, "me/r", 9).expect("rewritten");
    assert_eq!(fixed.connection, Connection::Connected);
    assert_eq!(note(&fixed), None);
    let status = Ok(json!({"ok": true, "connected": true, "login": "me"}));
    let owner = from_answers(status, Some(("acme/site", Err(denied("owner_not_connected")))), 7);
    assert!(after_mint(&owner, "other/x", 9).is_none(), "another owner's token proves nothing");
    let fixed = after_mint(&owner, "acme/site", 9).expect("rewritten");
    assert_eq!(note(&fixed), None);
    assert!(after_mint(&fixed, "acme/site", 10).is_none(), "a connected file stays as it is");
}

#[test]
fn the_file_round_trips_and_keeps_only_its_fields() {
    let home = tempfile::tempdir().unwrap();
    assert_eq!(read(home.path()), None);
    let state = from_answers(Ok(json!({"ok": true, "connected": false})), None, 7);
    write(home.path(), &state).unwrap();
    assert_eq!(read(home.path()), Some(state));
    let mut bad = denied("owner_not_connected");
    bad.code = "Policy Denied; ghs_x".to_owned();
    let odd = from_answers(Ok(json!({"ok": true})), Some(("o/r", Err(bad))), 7);
    assert_eq!(odd.repo_access, None, "a code outside the API's characters is not kept");
}

/// One fake Cloud agent on `socket`: answers each line, `github_status` with `connected` and a
/// token ask with `token`, for `lines` connections.
fn fake_agent(socket: &Path, token: &'static str, lines: usize) -> std::thread::JoinHandle<()> {
    let listener = UnixListener::bind(socket).unwrap();
    std::thread::spawn(move || {
        for stream in listener.incoming().take(lines) {
            let mut stream = stream.unwrap();
            let mut line = String::new();
            BufReader::new(&stream).read_line(&mut line).unwrap();
            let reply = if line.contains("github_status") {
                json!({"ok": true, "connected": true, "login": "me"})
            } else {
                json!({"ok": true, "token": token})
            };
            writeln!(stream, "{reply}").unwrap();
        }
    })
}

/// Every file under `dir`, read.
fn every_file(dir: &Path, out: &mut Vec<String>) {
    for entry in std::fs::read_dir(dir).unwrap().flatten() {
        let path = entry.path();
        if path.is_dir() {
            every_file(&path, out);
        } else {
            out.push(std::fs::read_to_string(&path).unwrap_or_default());
        }
    }
}

fn copy_tree(from: &Path, to: &Path) {
    std::fs::create_dir_all(to).unwrap();
    for entry in std::fs::read_dir(from).unwrap().flatten() {
        let target = to.join(entry.file_name());
        if entry.path().is_dir() {
            copy_tree(&entry.path(), &target);
        } else {
            std::fs::copy(entry.path(), target).unwrap();
        }
    }
}

/// A fork or snapshot of a machine comes up with no GitHub token: the check at create minted one
/// and kept none, so the copied home holds no token, and the fork's first git call mints its own
/// through the fork's agent.
#[test]
fn a_fork_comes_up_with_no_token_and_mints_its_own() {
    let dir = tempfile::tempdir().unwrap();
    let home = dir.path().join("home");
    let socket = dir.path().join("agent.sock");
    let agent = fake_agent(&socket, "ghs_ORIGINALMACHINETOKEN", 2);
    let state = check(&socket, &home, Some("me/r"));
    agent.join().unwrap();
    assert_eq!(state.connection, Connection::Connected);
    assert_eq!(state.repo_access.as_deref(), Some("ok"));
    assert_eq!(read(&home), Some(state.clone()), "the state is on the machine");
    let mut files = Vec::new();
    every_file(&home, &mut files);
    assert!(!files.is_empty());
    assert!(files.iter().all(|text| !text.contains("ghs_")), "no token on the machine's disk");

    // The fork: the same disk, its own agent.
    let fork_home = dir.path().join("fork-home");
    copy_tree(&home, &fork_home);
    let fork_socket = dir.path().join("fork-agent.sock");
    let fork_agent = fake_agent(&fork_socket, "ghs_FORKSOWNTOKEN", 1);
    let input = "protocol=https\nhost=github.com\npath=me/r.git\n\n";
    let (out, _) =
        credential_get(input, GitOp::Push, false, &mut |ask| ask_agent(&fork_socket, ask));
    fork_agent.join().unwrap();
    assert!(out.contains("password=ghs_FORKSOWNTOKEN"), "the fork mints its own: {out}");
    assert!(!out.contains("ORIGINALMACHINE"));
    assert_eq!(read(&fork_home), Some(state), "the fork reads the state, never a token");
}
