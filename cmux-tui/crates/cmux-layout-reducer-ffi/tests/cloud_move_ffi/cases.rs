//! `cloud_move_*` through the C ABI: the shapes the app's Swift decodes (cmux-cloud-start-core
//! `moves` holds the rules and their cases).

use cmux_layout_reducer_ffi::{ERR_INVALID, OK, cmux_layout_reducer_json};
use serde_json::{Value, json};
use std::ffi::CStr;

fn call(operation: &CStr, request: &Value) -> (i32, Value) {
    let request = serde_json::to_vec(request).unwrap();
    let mut output = vec![0u8; 1 << 14];
    let mut len = 0usize;
    let code = unsafe {
        cmux_layout_reducer_json(
            request.as_ptr(),
            request.len(),
            operation.as_ptr(),
            output.as_mut_ptr(),
            output.len(),
            &mut len,
        )
    };
    let body =
        if code == OK { serde_json::from_slice(&output[..len]).unwrap() } else { Value::Null };
    (code, body)
}

fn ok(operation: &CStr, request: Value) -> Value {
    let (code, body) = call(operation, &request);
    assert_eq!(code, OK, "{operation:?}");
    body
}

#[test]
fn a_cli_answer_reads_with_the_apps_field_names() {
    let body = ok(
        c"cloud_move_cli_read",
        json!({"reading": "plain", "stdout": "{\"ok\":true,\"session_id\":\"s\",\"not_older\":true}\n", "stderr": "", "status": 0}),
    );
    assert_eq!(body["answer"]["ok"], true);
    assert_eq!(body["answer"]["sessionID"], "s");
    assert_eq!(body["answer"]["notOlder"], true);
    assert_eq!(body["answer"]["conflicts"], json!([]));
    let plan = ok(
        c"cloud_move_cli_read",
        json!({"reading": "start-chat-plan", "stdout": "{\"ok\":true,\"create_key\":\"c\",\"tab_key\":\"t\"}", "stderr": "", "status": 0}),
    );
    assert_eq!(plan["plan"]["createKey"], "c");
    assert_eq!(plan["plan"]["createSent"], false);
    let copy = ok(
        c"cloud_move_cli_read",
        json!({"reading": "start-chat-copy", "stdout": "", "stderr": "boom", "status": 1}),
    );
    assert_eq!(copy["answer"]["errorCode"], "bad_answer");
    assert_eq!(copy["copy"]["sourceTrusted"], false);
    let restarted = ok(
        c"cloud_move_restarted_daemon",
        json!({"ok": false, "errorCode": "machine_update_busy"}),
    );
    assert_eq!(restarted["restarted"], false);
}

#[test]
fn a_call_names_its_arguments() {
    let body = ok(
        c"cloud_move_cli_invocation",
        json!({"verb": "start-chat-create-sent", "key": "k", "account": "a", "team": "t", "createKey": "c"}),
    );
    assert_eq!(
        body["args"],
        json!([
            "link",
            "start-chat",
            "create-sent",
            "--key",
            "k",
            "--account",
            "a",
            "--team",
            "t",
            "--create-key",
            "c"
        ])
    );
    // A ledger verb: a minute (cmux-cloud-start-core START_CHAT_LEDGER_TIMEOUT_SECONDS).
    assert_eq!(body["timeoutSeconds"], json!(60));
    assert_eq!(call(c"cloud_move_cli_invocation", &json!({"verb": "rm"})).0, ERR_INVALID);
}

#[test]
fn a_folder_is_read_from_this_disk() {
    let base = std::env::temp_dir().join(format!("cloud-move-ffi-{}", std::process::id()));
    std::fs::create_dir_all(base.join("app/.git")).unwrap();
    std::fs::create_dir_all(base.join("app/src/ui")).unwrap();
    let chat = base.join("app/src/ui");
    let body = ok(c"cloud_move_folder", json!({"chat": chat.to_str().unwrap()}));
    assert_eq!(body["folder"]["root"], base.join("app").to_str().unwrap());
    assert_eq!(body["folder"]["subpath"], "src/ui");
    assert_eq!(body["folder"]["git"], true);
    assert_eq!(ok(c"cloud_move_folder", json!({"chat": "relative"}))["folder"], Value::Null);
    std::fs::remove_dir_all(&base).unwrap();
}

#[test]
fn the_ledgers_round_trip_through_the_defaults_text() {
    let set = ok(
        c"cloud_move_retries",
        json!({"tab": "t1", "set": true, "retry": {"show": {"_0": {"session": "s", "machineID": "m", "folder": "/f", "key": "k"}}}}),
    );
    assert_eq!(set["changed"], true);
    let stored = set["stored"].as_str().unwrap().to_owned();
    let read = ok(c"cloud_move_retries", json!({"stored": stored}));
    assert_eq!(read["retries"]["t1"]["show"]["_0"]["machineID"], "m");
    let cleared = ok(c"cloud_move_retries", json!({"stored": stored, "tab": "t1", "set": true}));
    assert_eq!(cleared, json!({"changed": true, "stored": null}));

    let entry = json!({"machineID": "m", "host": "h", "session": "", "localRoot": "/l", "localChat": "/l", "remoteFolder": "/r", "remoteChat": "/r"});
    let copied = ok(c"cloud_move_moved_chats", json!({"action": "copied", "entry": entry}));
    let starting = copied["write"]["starting"]["value"].as_str().unwrap().to_owned();
    let started = ok(
        c"cloud_move_moved_chats",
        json!({"action": "started", "starting": starting, "host": "h", "session": "s", "remoteChat": "/r"}),
    );
    assert_eq!(started["started"], true);
    assert_eq!(started["write"]["starting"], json!({"value": null}));
    let moved = started["write"]["moved"]["value"].as_str().unwrap().to_owned();
    assert_eq!(
        ok(
            c"cloud_move_moved_chats",
            json!({"action": "entry", "moved": moved, "host": "h", "session": "s"})
        )["entry"]["session"],
        "s"
    );

    let scope =
        json!({"userID": "u", "teamID": "t", "cloudOrigin": "https://cmux.com", "folder": "/w"});
    let mut remember = scope.clone();
    remember["action"] = json!("remember");
    remember["always"] = json!(true);
    let stored = ok(c"cloud_move_grants", remember)["stored"].as_str().unwrap().to_owned();
    let mut contains = scope;
    contains["action"] = json!("contains");
    contains["stored"] = json!(stored);
    assert_eq!(ok(c"cloud_move_grants", contains)["granted"], true);
    assert_eq!(
        ok(c"cloud_move_grants", json!({"action": "scope", "userID": "u", "cloudOrigin": "o"}))["valid"],
        false
    );
}

#[test]
fn the_rest_answer_in_the_shapes_the_app_reads() {
    let seed = ok(
        c"cloud_move_seed_read",
        json!({"reader": {}, "line": "{\"progress\":{\"phase\":\"clone\",\"objects\":1}}", "nowMs": 5.0}),
    );
    assert_eq!(seed["progress"]["phase"], "clone");
    assert_eq!(seed["reader"]["phase"], "clone");
    let pick = ok(
        c"cloud_move_work_pick",
        json!({"folder": "/p", "names": ["package.json"], "text": "run tests"}),
    );
    assert_eq!(pick["taskKind"], "test");
    assert_eq!(pick["rootFiles"], json!(["package.json"]));
    assert_eq!(pick["repo"], Value::Null, "no remote names no repo");
    let github = ok(
        c"cloud_move_work_pick",
        json!({"folder": "/p", "top": "/p", "remote": "git@github.com:octo/paint.git",
               "upstream": "refs/heads/it's\u{0}\u{0}origin"}),
    );
    assert_eq!(github["repo"]["owner"], "octo");
    assert_eq!(github["repo"]["ref"], Value::Null, "an unquotable branch clones the default");
    assert_eq!(github["cloneRef"], Value::Null);
    assert_eq!(
        ok(c"cloud_move_autosize_body", json!({"taskKind": "build"}))["body"],
        json!({"taskKind": "build"})
    );
    assert_eq!(ok(c"cloud_move_deadlines", json!({}))["startRedialInitialMs"], 1000);
    assert_eq!(
        ok(c"cloud_move_start_redial", json!({"ended": true, "running": true, "redials": 0})),
        json!({"redial": "connect"})
    );
    assert_eq!(
        ok(c"cloud_move_start_redial", json!({"paused": true, "resumed": false})),
        json!({"redial": "resume"})
    );
    assert_eq!(ok(c"cloud_move_start_redial", json!({})), json!({"redial": "nothing"}));
    assert_eq!(
        ok(c"cloud_move_rereads_record", json!({"running": true, "answeredAgoMs": 12})),
        json!({"rereads": false})
    );
    assert_eq!(ok(c"cloud_move_rereads_record", json!({})), json!({"rereads": true}));
    assert_eq!(
        ok(c"cloud_move_new_workspace_route", json!({"signedIn": false, "hasWindow": true})),
        json!({"route": "thisMac", "refusal": {"kind": "signedOut"}})
    );
    assert_eq!(
        ok(c"cloud_move_new_workspace_machine", json!({"named": "vm-1", "byPerson": false})),
        json!({"kind": "named", "id": "vm-1"})
    );
    assert_eq!(
        ok(c"cloud_move_new_workspace_machine", json!({"byPerson": false})),
        json!({"kind": "new"})
    );
    assert_eq!(
        ok(
            c"cloud_move_copy_step",
            json!({"ok": false, "errorCode": "machine_outdated", "last": true})
        ),
        json!({"step": "outdated"})
    );
    assert_eq!(ok(c"cloud_move_shell_quoted", json!({"text": "a b"}))["word"], "'a b'");
    let pin = ok(
        c"cloud_move_pin",
        json!({"answer": format!("{{\"ok\":true,\"commit\":\"{}\",\"sha256\":\"{}\",\"target\":\"x86_64-unknown-linux-musl\"}}", "e".repeat(40), "f".repeat(64))}),
    );
    assert_eq!(pin["bundled"], false);
    assert_eq!(pin["pin"]["commit"], "e".repeat(40));
    let legacy = ok(
        c"cloud_move_legacy_update",
        json!({"exitCode": 0, "stdout": "started\n", "stderr": "", "commit": "c"}),
    );
    assert_eq!(legacy["lastLine"], "started");
    assert_eq!(legacy["answer"]["errorCode"], "machine_update_failed");
}

#[test]
fn a_move_says_its_step_and_how_long_it_has_run() {
    let copying = ok(
        c"cloud_move_progress",
        json!({"direction": "move", "stage": "copy", "name": "dev", "stageMs": 10_000,
               "copy": {"phase": "copy", "filesDone": 301, "filesTotal": 1_204}}),
    );
    assert_eq!(copying["text"], "3 of 5 · Copying the folder (1,204 files) · 10s");
    assert_eq!((copying["step"].clone(), copying["steps"].clone()), (json!(3), json!(5)));
    assert_eq!(copying["etaMs"], 43_000, "a measured copy still estimates what is left");
    assert_eq!(copying["nextMs"], 1_000, "the clock wakes at its next whole second");
    let stale = ok(
        c"cloud_move_progress",
        json!({"stage": "copy", "name": "dev", "stageMs": 120_000, "copyMs": 10_000,
               "copy": {"phase": "copy", "filesDone": 99, "filesTotal": 100}}),
    );
    assert_eq!(stale["text"], "3 of 5 · Copying the folder (100 files) · 2:00");
    assert_eq!(
        (stale["etaMs"].clone(), stale["nextMs"].clone()),
        (Value::Null, json!(1_000)),
        "past its estimate it has no estimate and keeps counting"
    );
    let back = ok(
        c"cloud_move_progress",
        json!({"direction": "bringBack", "stage": "machine", "machine": "paused", "name": "dev"}),
    );
    assert_eq!(back["text"], "1 of 4 · Resuming dev · 0s");
    let running = ok(
        c"cloud_move_progress",
        json!({"stage": "machine", "machine": "running", "name": "dev"}),
    );
    assert_eq!(running["text"], "2 of 5 · Connecting to dev · 0s");
    assert_eq!(running["nextMs"], 1_000);
    let checking = ok(c"cloud_move_progress", json!({"direction": "move", "stage": "folder"}));
    assert_eq!(checking["text"], "1 of 5 · Checking the folder · 0s");
    let (code, _) = call(c"cloud_move_progress", &json!({"stage": "teleport"}));
    assert_eq!(code, ERR_INVALID);
}

/// Move to… an SSH machine: one added in the sidebar (Add Machine) and one only acpmux knows
/// (`cmux setup machine`), each listed once with its label; a machine that is down takes no chat.
fn ssh_machines() -> Value {
    json!([
        {"id": "ssh-box", "title": "Box", "online": true, "names": ["box.example", "box"]},
        {"id": "peer:box", "title": "box", "online": true, "names": ["box"]},
        {"id": "peer:mini", "title": "mini", "online": true, "names": ["mini"]},
        {"id": "ssh-off", "title": "Off", "online": false, "names": ["off"]}
    ])
}

fn rows(body: &Value) -> Vec<(String, String, String, String)> {
    let text = |row: &Value, key: &str| row[key].as_str().unwrap_or_default().to_owned();
    body["targets"]
        .as_array()
        .unwrap()
        .iter()
        .map(|row| (text(row, "id"), text(row, "label"), text(row, "kind"), text(row, "action")))
        .collect()
}

fn row(id: &str, label: &str, kind: &str, action: &str) -> (String, String, String, String) {
    (id.into(), label.into(), kind.into(), action.into())
}

const SSH_MOVE: &str = "agent.moveToMachine";

#[test]
fn a_chat_here_lists_each_ssh_machine_once_with_its_label() {
    // Signed out of Cloud: the SSH machines still list, and no Cloud machine does.
    let body = ok(
        c"cloud_move_targets",
        json!({"offered": false, "started": true, "session": "chat-1", "ssh": ssh_machines()}),
    );
    assert_eq!(
        rows(&body),
        [row("ssh-box", "Box", "ssh", SSH_MOVE), row("peer:mini", "mini", "ssh", SSH_MOVE)]
    );
    // Signed in: the Cloud machines first, each with its own move.
    let body = ok(
        c"cloud_move_targets",
        json!({"offered": true, "started": true, "machines": [{"id": "vm", "title": "VM", "status": "running"}],
               "ssh": ssh_machines()}),
    );
    assert_eq!(
        rows(&body),
        [
            row("vm", "VM", "cloud", "cloudMove"),
            row("ssh-box", "Box", "ssh", SSH_MOVE),
            row("peer:mini", "mini", "ssh", SSH_MOVE)
        ]
    );
    // An unstarted chat moves nowhere.
    let body = ok(
        c"cloud_move_targets",
        json!({"offered": true, "started": false, "ssh": ssh_machines()}),
    );
    assert_eq!(rows(&body), []);
}

#[test]
fn a_chat_on_an_ssh_machine_offers_this_mac_and_the_other_machines() {
    // Its tab on that machine's own daemon.
    let body = ok(
        c"cloud_move_targets",
        json!({"started": true, "elsewhere": true, "onSsh": "ssh-box", "session": "chat-1", "ssh": ssh_machines()}),
    );
    assert_eq!(
        rows(&body),
        [row("local", "", "local", SSH_MOVE), row("peer:mini", "mini", "ssh", SSH_MOVE)]
    );
    // Its tab here, reaching the chat through this Mac's acpmux as `PEER/ID`.
    let body = ok(
        c"cloud_move_targets",
        json!({"started": true, "session": "box/chat-1", "ssh": ssh_machines()}),
    );
    assert_eq!(
        rows(&body),
        [row("local", "", "local", SSH_MOVE), row("peer:mini", "mini", "ssh", SSH_MOVE)]
    );
}

#[test]
fn a_cloud_chat_lists_no_ssh_machine() {
    let chat = json!({"offered": true, "started": true, "running": "vm", "elsewhere": true, "movedHere": true, "backHome": true,
                      "machines": [{"id": "vm", "title": "VM", "status": "running"}, {"id": "vm2", "title": "VM 2", "status": "running"}],
                      "ssh": ssh_machines()});
    assert_eq!(
        rows(&ok(c"cloud_move_targets", chat.clone())),
        [
            row("local", "", "local", "cloudBringBack"),
            row("vm2", "VM 2", "cloud", "cloudMoveToMachine")
        ]
    );
    // One no move from here put there has no folder to take yet.
    let mut unmoved = chat;
    unmoved["movedHere"] = json!(false);
    assert_eq!(rows(&ok(c"cloud_move_targets", unmoved)), []);
}

#[test]
fn a_move_to_an_ssh_machine_and_back_is_acpmuxs_session_move() {
    let peers = json!([{"name": "box", "url": "ssh://me@box.example"}, {"name": "mini", "url": "ssh://mini"}]);
    let call = |chat: Value, target: &str| {
        ok(c"cloud_move_ssh_move", json!({"chat": chat, "target": target, "peers": peers}))
    };
    // There: this Mac's chat to the machine's peer; the tab then names it `PEER/ID`.
    let there =
        call(json!({"started": true, "session": "chat-1", "ssh": ssh_machines()}), "ssh-box");
    assert_eq!(
        there["call"]["args"],
        json!(["--json", "session", "move", "chat-1", "--machine", "box"])
    );
    assert_eq!(there["call"]["moved"], "box/chat-1");
    // Back: from that peer to this Mac, by its id there.
    let back =
        call(json!({"started": true, "session": "box/chat-1", "ssh": ssh_machines()}), "local");
    assert_eq!(
        back["call"]["args"],
        json!(["--json", "session", "move", "chat-1", "--machine", "local", "--from", "box"])
    );
    assert_eq!(back["call"]["moved"], "chat-1");
    // A tab on the machine's own daemon: its peer is found by its ssh host.
    let peers_by_url = json!([{"name": "box-peer", "url": "ssh://me@box.example:22"}]);
    let back = ok(
        c"cloud_move_ssh_move",
        json!({"chat": {"started": true, "elsewhere": true, "onSsh": "ssh-box", "session": "chat-1",
                        "ssh": [{"id": "ssh-box", "title": "Box", "online": true, "names": ["box.example"]}]},
               "target": "local", "peers": peers_by_url}),
    );
    assert_eq!(
        back["call"]["args"],
        json!(["--json", "session", "move", "chat-1", "--machine", "local", "--from", "box-peer"])
    );
    // Machine to machine: from one peer to the other.
    let across =
        call(json!({"started": true, "session": "box/chat-1", "ssh": ssh_machines()}), "peer:mini");
    assert_eq!(
        across["call"]["args"],
        json!(["--json", "session", "move", "chat-1", "--machine", "mini", "--from", "box"])
    );
    assert_eq!(across["call"]["moved"], "mini/chat-1");
    // A target the list does not offer, or a machine acpmux does not know, runs nothing.
    let refused =
        call(json!({"started": true, "session": "chat-1", "ssh": ssh_machines()}), "ssh-off");
    assert_eq!(
        (refused["refusal"].as_str(), refused["call"].is_null()),
        (Some("not_offered"), true),
        "{refused}"
    );
    let unknown = ok(
        c"cloud_move_ssh_move",
        json!({"chat": {"started": true, "session": "chat-1", "ssh": ssh_machines()}, "target": "ssh-box", "peers": []}),
    );
    assert_eq!(unknown["refusal"], "unknown_peer");
}

#[test]
fn a_session_moves_answer_says_whether_it_moved() {
    let read = |stdout: &str, stderr: &str, status: i32| {
        ok(
            c"cloud_move_ssh_move_outcome",
            json!({"stdout": stdout, "stderr": stderr, "status": status}),
        )
    };
    // acpmux prints its `--json` answer pretty, over many lines (`cli/output.rs` `print_json`).
    let pretty = |answer: Value| serde_json::to_string_pretty(&answer).unwrap() + "\n";
    let moved = read(
        &pretty(
            json!({"moves": [{"sessionId": "chat-1", "moved": true, "error": null}], "failed": 0}),
        ),
        "",
        0,
    );
    assert_eq!(moved["moved"], true, "{moved}");
    let refused = read(
        &pretty(
            json!({"moves": [{"sessionId": "chat-1", "moved": false, "error": "its turn is running"}], "failed": 1}),
        ),
        "Error: 1 of 1 chats did not move",
        1,
    );
    assert_eq!(
        (refused["moved"].as_bool(), refused["error"].as_str()),
        (Some(false), Some("its turn is running"))
    );
    let failed = read("", "ssh: connect\nError: box is not a peer of this machine\n", 1);
    assert_eq!(failed["error"], "box is not a peer of this machine");
    // `--json`'s error envelope on stderr reads as its message.
    let envelope = read("", r#"{"error":{"code":"not_found","message":"no chat chat-1 here"}}"#, 1);
    assert_eq!(envelope["error"], "no chat chat-1 here");
    // Nothing said: the app words it.
    assert_eq!(read("", "", 1)["error"], "");
}

#[test]
fn an_ssh_machine_is_up_when_its_sidebar_link_or_its_peer_is() {
    let body = ok(
        c"cloud_move_targets",
        json!({"started": true, "ssh": [
            {"id": "ssh-box", "title": "Box", "online": false, "names": ["box"]},
            {"id": "peer:box", "title": "box", "online": true, "names": ["box"]}
        ]}),
    );
    assert_eq!(rows(&body), [row("ssh-box", "Box", "ssh", SSH_MOVE)]);
    // A Cloud chat whose machine is not listed yet gets no SSH rows from a peer route.
    let body = ok(
        c"cloud_move_targets",
        json!({"started": true, "elsewhere": true, "peer": "box", "session": "chat-1", "ssh": ssh_machines()}),
    );
    assert_eq!(rows(&body), []);
}

#[test]
fn auto_move_choices_and_confirmation_cross_the_ffi() {
    let call = ok(
        c"cloud_move_ssh_move",
        json!({
            "chat": {"started": true, "session": "chat-1"}, "target": "auto",
            "afterTurn": true, "carryChanges": true, "dryRun": true
        }),
    );
    assert_eq!(
        call["call"]["args"],
        json!([
            "--json",
            "session",
            "move",
            "chat-1",
            "--machine",
            "auto",
            "--after-turn",
            "--carry-changes",
            "--dry-run"
        ])
    );
    assert_eq!(call["call"]["destination"], "auto");
    assert_eq!(call["call"]["moved"], "");
    let read = |row: Value, status| {
        ok(
            c"cloud_move_ssh_move_outcome",
            json!({
                "stdout": json!({"moves": [row]}).to_string(), "status": status
            }),
        )
    };
    let confirm = read(
        json!({"moved": false, "error": "running", "errorCode": "running_turn",
        "preflight": {"running": true, "dirty": true}}),
        1,
    );
    assert_eq!(confirm["needsConfirmation"], true);
    assert_eq!(confirm["preflight"]["dirty"], true);
    let moved = read(json!({"moved": true, "host": "box", "targetSessionId": "new-chat"}), 0);
    assert_eq!(moved["moved"], true);
    assert_eq!(moved["host"], "box");
    assert_eq!(moved["targetSessionId"], "new-chat");
}

#[test]
fn a_session_moves_run_says_what_the_tab_opens() {
    let run = |row: Value, status: i32, moved: &str, destination: &str, dry_run: bool| {
        let stdout = serde_json::to_string_pretty(&json!({"moves": [row]})).unwrap();
        ok(
            c"cloud_move_ssh_move_run",
            json!({"stdout": stdout, "stderr": "", "status": status, "moved": moved,
                "destination": destination, "dryRun": dry_run}),
        )
    };
    let done = json!({"moved": true, "host": "mini", "targetSessionId": "new"});
    assert_eq!(
        run(done.clone(), 0, "", "auto", false),
        json!({"kind": "moved", "session": "mini/new"})
    );
    assert_eq!(run(done, 0, "chat-1", "local", false), json!({"kind": "moved", "session": "new"}));
    let asks = json!({"error": "uncommitted changes", "errorCode": "dirty_worktree",
        "preflight": {"running": false, "dirty": true}});
    assert_eq!(
        run(asks, 1, "box/chat-1", "box", false),
        json!({"kind": "needs_confirmation", "code": "dirty_worktree", "dirty": true})
    );
    assert_eq!(
        run(json!({"moved": false, "error": "nope"}), 1, "box/chat-1", "box", false),
        json!({"kind": "failed", "message": "nope"})
    );
}

#[test]
fn a_seed_pushs_landed_reaches_the_done_toast() {
    // The seed push's answer as the app reads it (`cloud_move_cli_read`), its `landed` handed
    // back with the app's done sentence: the toast's words in look C.
    let read = ok(
        c"cloud_move_cli_read",
        json!({"reading": "plain", "stdout": "{\"ok\":true,\"mode\":\"copy\",\"skipped_files\":[{\"path\":\".env\",\"kind\":\"secret\",\"why\":\"a secret\"}]}\n", "stderr": "", "status": 0}),
    );
    let landed = read["answer"]["landed"].clone();
    assert_eq!(landed["how"], "copied");
    let body = ok(
        c"cloud_move_landed_toast",
        json!({"moved": "This chat now runs on dev.", "landed": landed}),
    );
    assert_eq!(
        body["toast"]["message"],
        "Copied, not cloned. This chat now runs on dev. Left on this Mac: 1 secret."
    );
    assert!(body["toast"]["detail"].as_str().unwrap().ends_with("Secrets, kept on this Mac\n.env"));
    let clean = ok(
        c"cloud_move_landed_toast",
        json!({"moved": "This chat now runs on dev.", "landed": null}),
    );
    assert_eq!(clean["toast"], Value::Null, "a clean clone keeps its toast");
}

#[test]
fn a_machine_update_outcome_names_its_kind() {
    let body = ok(
        c"cloud_move_machine_update_outcome",
        json!({"answer": {"ok": true, "updated": true, "build": "f".repeat(40)}, "build": "0".repeat(40)}),
    );
    assert_eq!(body["outcome"]["kind"], "failed");
    assert_eq!(body["restarted"], true);
    let busy = ok(
        c"cloud_move_machine_update_outcome",
        json!({"timedOut": true, "build": "0".repeat(40)}),
    );
    assert_eq!(busy["outcome"], json!({"kind": "busy"}));
    let binary = ok(
        c"cloud_move_machine_update_outcome",
        json!({"answer": {"ok": false, "errorCode": "machine_update_unavailable"}, "build": "0".repeat(40)}),
    );
    assert_eq!(
        binary["outcome"],
        json!({"kind": "needsBinary", "target": "x86_64-unknown-linux-gnu"})
    );
    let judged = ok(
        c"cloud_move_machine_update_legacy_judged",
        json!({"ok": false, "errorCode": "machine_update_unsupported", "build": "c".repeat(40)}),
    );
    assert_eq!(judged["judged"], "c".repeat(40));
    let stop = ok(
        c"cloud_move_machine_update_stop",
        json!({"ok": false, "errorCode": "x", "error": "it broke"}),
    );
    assert_eq!(stop, json!({"stop": "failed", "detail": "it broke"}));
    assert_eq!(ok(c"cloud_move_machine_update_stop", json!({"ok": true})), json!({"stop": "none"}));
}

#[test]
fn a_legacy_run_steps_through_its_execs() {
    let pin = json!({"commit": "b".repeat(40), "sha256": "a".repeat(64)});
    let start = ok(
        c"cloud_move_legacy_run",
        json!({"plan": {"pin": pin, "script": "echo guest\n", "nonce": "0123456789abcdef"}}),
    );
    assert_eq!(start["step"], "exec");
    assert_eq!(start["timeoutMs"], 60_000);
    assert!(start["command"].as_str().unwrap().ends_with("echo started"));
    let wait = ok(
        c"cloud_move_legacy_run",
        json!({"state": start["state"], "ran": {"exitCode": 0, "stdout": "started\n", "stderr": ""}}),
    );
    assert_eq!(wait["step"], "exec");
    assert_eq!(wait["timeoutMs"], 290_000);
    let done = ok(
        c"cloud_move_legacy_run",
        json!({"state": wait["state"], "ran": {"exitCode": 0, "stdout": "OK upgraded\n", "stderr": ""}}),
    );
    assert_eq!(done["step"], "done");
    assert_eq!(done["answer"]["ok"], true);
    assert_eq!(done["answer"]["build"], "b".repeat(40));
    let (code, _) = call(c"cloud_move_legacy_run", &json!({}));
    assert_eq!(code, ERR_INVALID);

    let commands = ok(c"cloud_move_legacy_commands", json!({"pin": pin, "nonce": "n"}));
    assert_eq!(commands["unit"], "cmux-app-tui-update-n");
    assert_eq!(
        commands["url"],
        format!(
            "https://files.cmux.com/cmux-tui/{}/cmux-tui-x86_64-unknown-linux-musl",
            "b".repeat(40)
        )
    );
    assert!(commands["wait"].as_str().unwrap().contains("r=/var/lib/cmux-tui-upgrade/app-n"));
    assert!(commands["install"].as_str().unwrap().ends_with("--version\n"));
}

#[test]
fn a_transfer_layout_parses_or_is_null() {
    let tree = json!({"split": "down", "ratio": 2, "first": {"terminals": [1]}, "second": {"terminals": [0]}});
    let body = ok(c"cloud_move_transfer_layout", json!({"layout": tree, "terminals": 2}));
    assert_eq!(body["layout"]["kind"], "split");
    assert_eq!(body["layout"]["ratio"], 0.5);
    assert_eq!(body["layout"]["second"], json!({"kind": "pane", "terminals": [0]}));
    assert_eq!(
        ok(c"cloud_move_transfer_layout", json!({"layout": tree, "terminals": 3}))["layout"],
        json!(null)
    );
    assert_eq!(ok(c"cloud_move_transfer_layout", json!({}))["layout"], json!(null));
}

#[test]
fn classic_surfaces_become_items() {
    let body = ok(
        c"cloud_move_transfer_classic_items",
        json!({"workspace": "w", "fallbackCwd": "/w", "surfaces": [
            {"id": "a", "type": "terminal", "resume_binding": {"kind": "codex", "command": "codex resume x1"}},
            {"id": "b", "type": "browser"},
            {"id": "c", "type": "pty", "initial_command": "ssh -p 1 host"},
        ]}),
    );
    let items = body["items"].as_array().unwrap();
    assert_eq!(items.len(), 2);
    assert_eq!(items[0]["kind"], "agent");
    assert_eq!(items[0]["agentSessionID"], "x1");
    assert_eq!(items[0]["agentHarness"], "codex");
    assert_eq!(items[1]["sshTarget"], "host");
    assert_eq!(items[1]["cwd"], "/w");
    let (code, _) = call(c"cloud_move_transfer_classic_items", &json!({"surfaces": []}));
    assert_eq!(code, ERR_INVALID);
}

#[test]
fn a_peer_identity_and_chat_move_answer() {
    assert_eq!(
        ok(c"cloud_move_transfer_identity", json!({"answer": {"pid": 3}, "ownPid": 3}))["identity"],
        json!(null)
    );
    let peer =
        ok(c"cloud_move_transfer_identity", json!({"answer": {"version": "1"}, "ownPid": 3}));
    assert_eq!(
        peer["identity"],
        json!({"app": "cmux", "build": "1", "tag": null, "bundleIdentifier": null, "pid": 0})
    );
    let arguments =
        ok(c"cloud_move_transfer_chat", json!({"session": "s", "to": "/t", "interrupt": true}));
    assert_eq!(
        arguments["arguments"],
        json!(["--json", "transfer", "s", "--to", "/t", "--interrupt"])
    );
    let moved = ok(
        c"cloud_move_transfer_chat_result",
        json!({"session": "s", "status": 0, "stdout": "{\"sessionId\":\"n\"}"}),
    );
    assert_eq!(moved, json!({"session": "n"}));
    let failed = ok(
        c"cloud_move_transfer_chat_result",
        json!({"session": "s", "status": 1, "stderr": "{\"error\":{\"detail\":\"cwd_missing\",\"data\":{\"cwd\":\"/x\"}}}"}),
    );
    assert_eq!(failed, json!({"failure": {"kind": "folderMissing", "folder": "/x"}}));
    assert_eq!(
        ok(c"cloud_move_transfer_ssh_command", json!({"target": "h"}))["command"],
        "exec ssh -- 'h'"
    );
    assert_eq!(
        ok(c"cloud_move_transfer_missing_method", json!({"code": "unsupported"}))["missing"],
        true
    );
    assert_eq!(ok(c"cloud_move_transfer_missing_method", json!({"code": "x"}))["missing"], false);
}

#[test]
fn an_ask_card_answers_in_rust() {
    assert_eq!(
        ok(c"cloud_move_ask_open", json!({"scoped": true})),
        json!({"do": "show", "card": {"state": "ask", "text": "ask", "answers": ["move", "notNow", "always"]}})
    );
    assert_eq!(
        ok(c"cloud_move_ask_open", json!({"granted": true})),
        json!({"do": "start", "always": true})
    );
    assert_eq!(
        ok(c"cloud_move_ask_started", json!({"always": true})),
        json!({"state": "working", "text": "movingAlways", "answers": ["askFirst"]})
    );
    assert_eq!(ok(c"cloud_move_ask_ended", json!({"failed": false})), json!({"card": null}));
    assert_eq!(
        ok(c"cloud_move_ask_ended", json!({"failed": true, "retry": true}))["card"]["answers"],
        json!(["retry", "dismiss"])
    );
    assert_eq!(ok(c"cloud_move_ask_unfinished", json!({"show": true}))["text"], "unfinishedShow");
    assert_eq!(
        ok(
            c"cloud_move_ask_answer",
            json!({"answer": "always", "scoped": true, "sameScope": true})
        ),
        json!({"do": "start", "grant": true})
    );
    assert_eq!(
        ok(c"cloud_move_ask_answer", json!({"answer": "move", "scoped": true}))["card"]["text"],
        "noMove"
    );
    assert_eq!(
        ok(c"cloud_move_ask_answer", json!({"answer": "dismiss", "offered": true})),
        json!({"do": "close", "remember": true})
    );
    assert_eq!(
        ok(
            c"cloud_move_ask_own_target",
            json!({"kind": "tab", "id": "r", "tab": "t", "resource": "r"})
        ),
        json!({"own": true})
    );
    assert_eq!(call(c"cloud_move_ask_answer", &json!({"answer": "jump"})).0, ERR_INVALID);
}

#[test]
fn transfer_and_hand_off_rules_answer_in_rust() {
    assert_eq!(
        ok(c"cloud_move_transfer_hidden", json!({"host": "registry:m", "session": "s"})),
        json!({"hidden": false})
    );
    assert_eq!(
        ok(
            c"cloud_move_transfer_hidden",
            json!({"host": "registry:m", "session": "s", "moved": true})
        ),
        json!({"hidden": true})
    );
    assert_eq!(
        ok(c"cloud_move_transfer_folder", json!({"path": "~/x", "home": "/h"})),
        json!({"kind": "at", "path": "/h/x"})
    );
    assert_eq!(
        ok(c"cloud_move_transfer_folder", json!({"path": "x", "home": "/h"})),
        json!({"kind": "relative", "path": "x"})
    );
    assert_eq!(ok(c"cloud_move_transfer_folder", json!({"home": "/h"})), json!({"kind": "new"}));
    assert_eq!(
        ok(c"cloud_move_handoff_owns", json!({"recorded": "s", "asked": "s"})),
        json!({"owns": true})
    );
    assert_eq!(
        ok(
            c"cloud_move_handoff_refusal",
            json!({"cloudAllowed": true, "signedIn": false, "loadedCurrent": true, "code": "rate_limited"})
        ),
        json!({"refusal": "not_signed_in", "storeCode": "rate_limited"})
    );
    assert_eq!(call(c"cloud_move_transfer_folder", &json!({"path": "x"})).0, ERR_INVALID);
}

#[test]
fn the_bridging_steps_of_a_moved_chat_answer_over_the_channel() {
    let names = json!({"device": "Leo's MacBook Pro", "machine": "Cloud"});
    let before = ok(c"cloud_move_bridge", json!({"names": names}));
    assert_eq!(
        (before["phase"].as_str(), before["active"].as_bool()),
        (Some("unknown"), Some(false))
    );
    let line = json!({"chat": "c1", "unknown": [], "status": {
        "state": "syncing",
        "working_set": {"files": 12, "bytes": 1200, "held_files": 3, "held_bytes": 300},
        "full": {"files": 900, "bytes": 90000, "held_files": 30, "held_bytes": 3000, "paused": "away"},
    }});
    let waiting = ok(c"cloud_move_bridge", json!({"line": line.to_string(), "names": names}));
    assert_eq!(waiting["phase"], "waiting");
    assert_eq!(waiting["waitingFor"], "Leo's MacBook Pro");
    assert_eq!(
        (waiting["filesDone"].as_u64(), waiting["filesTotal"].as_u64()),
        (Some(3), Some(12))
    );
    assert_eq!(waiting["steps"][1]["step"], "workingSet");
    assert_eq!(waiting["steps"][1]["progress"], "waiting");
}

#[test]
fn a_promoted_folder_says_its_row_and_comes_back_beside_what_is_there() {
    let dir = std::env::temp_dir().join(format!("cmux-promote-ffi-{}", std::process::id()));
    let gone = dir.join("gone");
    let taken = dir.join("taken");
    std::fs::create_dir_all(&taken).unwrap();
    let candidate = ok(
        c"cloud_move_promote_row",
        json!({"local": gone, "record": true, "partialReason": "source_missing"}),
    );
    assert_eq!(candidate, json!({"state": "candidate"}));
    let promoted = ok(
        c"cloud_move_promote_row",
        json!({"local": gone, "record": true, "promoted": true, "missing": 4}),
    );
    assert_eq!(promoted, json!({"state": "promoted", "missing": 4}));
    let back =
        ok(c"cloud_move_promote_row", json!({"local": taken, "record": true, "promoted": true}));
    assert_eq!(back["state"], "promoted_source_back");
    assert_eq!(ok(c"cloud_move_promote_target", json!({"folder": gone}))["target"], json!(gone));
    assert_eq!(
        ok(c"cloud_move_promote_target", json!({"folder": taken}))["target"],
        json!(dir.join("taken (from Cloud)"))
    );
    assert_eq!(call(c"cloud_move_promote_row", &json!({})).0, ERR_INVALID);
    std::fs::remove_dir_all(&dir).unwrap();
}
