//! Crashes at each transaction boundary of the brain (README "State and
//! storage"): the process is aborted at an injected point (`OPTCHAT_FAULT`)
//! in a child, and a fresh brain on the same home must log every message
//! exactly once, lose none, and fold a turn's steps exactly once.

mod common;

use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};

use common::*;
use optchat_chief::state::{HostState, StateFile};
use optchat_host::FAULT_ENV;
use serde_json::{Value, json};

const CRASH_DIR: &str = "OPTCHAT_CRASH_DIR";

/// Runs test `name` as a child working under `dir`, aborted at `point`.
/// Returns whether it aborted and the home it used.
fn crash_child(name: &str, point: &str, dir: &Path) -> (bool, PathBuf) {
    let out = std::process::Command::new(std::env::current_exe().unwrap())
        .args(["--exact", name, "--nocapture", "--test-threads", "1"])
        .env(CRASH_DIR, dir)
        .env(FAULT_ENV, point)
        .output()
        .unwrap();
    let stderr = String::from_utf8_lossy(&out.stderr);
    let aborted = !out.status.success();
    assert!(
        !aborted || stderr.contains("fault injected"),
        "{point}: the child failed without the fault: {stderr}"
    );
    let home = std::fs::read_to_string(dir.join("home.txt")).unwrap();
    (aborted, PathBuf::from(home.trim()))
}

/// A crash-consistent copy of the child's home (the child is dead; the
/// database's -wal travels with it). Sockets are left behind.
fn copy_home(from: &Path, to: &Path) {
    for entry in std::fs::read_dir(from).unwrap() {
        let entry = entry.unwrap();
        let (src, dst) = (entry.path(), to.join(entry.file_name()));
        let kind = entry.file_type().unwrap();
        if kind.is_dir() {
            std::fs::create_dir_all(&dst).unwrap();
            copy_home(&src, &dst);
        } else if kind.is_file() {
            std::fs::copy(&src, &dst).unwrap();
        }
    }
}

/// The child's side: a brain in a fresh home under `CRASH_DIR`, its path
/// written down for the parent, then `work` until the fault aborts it.
fn child(script: Script, work: impl FnOnce(&mut Harness)) -> bool {
    let Some(dir) = std::env::var_os(CRASH_DIR).map(PathBuf::from) else {
        return false;
    };
    let home = tempfile::TempDir::new_in(&dir).unwrap();
    std::fs::write(dir.join("home.txt"), home.path().display().to_string()).unwrap();
    let owner = Arc::new(Mutex::new(Owner {
        summary: Some(summary()),
        ..Owner::default()
    }));
    let mut h = Harness::in_dir(home, script, owner);
    work(&mut h);
    // No fault fired: keep the home for the parent.
    std::mem::forget(h);
    true
}

/// The parent's side: a brain on a copy of the child's home, with the
/// conversation holding `messages`.
fn restart(home: &Path, script: Script, messages: &[&str]) -> Harness {
    let dir = tempfile::tempdir().unwrap();
    copy_home(home, dir.path());
    let owner = Arc::new(Mutex::new(Owner {
        summary: Some(summary()),
        messages: messages
            .iter()
            .enumerate()
            .map(|(k, t)| message(k as u64 + 1, "user_local", t))
            .collect(),
        ..Owner::default()
    }));
    Harness::in_dir(dir, script, owner)
}

fn count(log: &[(String, String)], kind: &str, text: &str) -> usize {
    log.iter().filter(|(k, t)| k == kind && t == text).count()
}

#[test]
fn message_crash_child() {
    child(default_script(), |h| {
        h.connect();
        h.say("user_local", "hello");
        h.settle();
    });
}

#[test]
fn a_crash_while_a_message_is_logged_logs_it_once_and_answers_it() {
    if std::env::var_os(CRASH_DIR).is_some() {
        return;
    }
    // (point, the message is in the log at the crash)
    let cases = [
        ("append:after-messages#1", false),
        ("append:before-commit#1", false),
        ("brain:after-turn-log", true),
        ("none", true),
    ];
    for (point, logged) in cases {
        let work = tempfile::tempdir().unwrap();
        let (aborted, home) = crash_child("message_crash_child", point, work.path());
        assert_eq!(aborted, point != "none", "{point}");
        let mut h = restart(&home, default_script(), &["hello"]);
        h.connect();
        h.settle();
        let log = h.log();
        assert_eq!(count(&log, "user", "hello"), 1, "{point}: {log:?}");
        let sends = h.owner.lock().unwrap().sends();
        match (point, logged) {
            // The message never reached the log: caught up and answered.
            (_, false) => {
                assert_eq!(sends.len(), 1, "{point}: {sends:?}");
                assert_eq!(sends[0].1, "answer 0", "{point}");
            }
            // Logged with its pending turn, the turn never ran: resumed
            // and answered once (E23).
            ("brain:after-turn-log", true) => {
                assert_eq!(sends.len(), 1, "{point}: {sends:?}");
                assert_eq!(sends[0].1, "answer 0", "{point}: {sends:?}");
            }
            // The turn finished before the restart: nothing to do again.
            _ => assert!(sends.is_empty(), "{point}: {sends:?}"),
        }
        // The read cursor moved past it in every case (and past the
        // Chief's own replies, which the owner numbers after it).
        assert!(h.brain.state().logged_seq >= 1, "{point}");
    }
}

/// The turn's events as acpmux records them.
fn turn_events() -> Vec<Value> {
    default_script()(0, &[])
}

#[test]
fn fold_crash_child() {
    child(default_script(), |h| {
        h.connect();
        h.say("user_local", "hello");
        h.settle();
    });
}

#[test]
fn open_reply_crash_child() {
    // Only the first page has arrived when the host dies.
    let first: Script = Box::new(|_, _| turn_events().into_iter().take(2).collect());
    child(first, |h| {
        h.connect();
        h.say("user_local", "hello");
        h.settle();
    });
}

#[test]
fn a_crash_on_a_page_boundary_preserves_the_uncommitted_reply_once() {
    if std::env::var_os(CRASH_DIR).is_some() {
        return;
    }
    let work = tempfile::tempdir().unwrap();
    let (aborted, home) = crash_child("open_reply_crash_child", "turn:after-fold", work.path());
    assert!(aborted);
    let mut h = restart(&home, default_script(), &["hello"]);
    // FakeAgents allocates by specs.len(). Reserve the pre-crash
    // session so a distinct resume turn cannot read its old history.
    {
        let mut old = h.agents.inner.lock().unwrap();
        old.specs.push(Default::default());
        old.session_status.insert("s1".into(), "idle".into());
    }
    let mut events = turn_events();
    events.insert(
        2,
        update(
            "agent_message_chunk",
            json!({"content":{"type":"text","text":" And continuing."}}),
        ),
    );
    h.agents.set_events("s1", events);
    h.connect();
    h.settle();
    let log = h.log();
    assert_eq!(h.agents.inner.lock().unwrap().prompt_sessions, ["s2"]);
    assert_eq!(log[1], ("talk".into(), "Checking. And continuing.".into()));
    assert_eq!(
        count(&log, "talk", "Checking. And continuing."),
        1,
        "{log:?}"
    );
    // Once more from the separate resume turn, never from replay.
    assert_eq!(count(&log, "talk", "Checking."), 1, "{log:?}");
    assert_eq!(count(&log, "echo", "a.txt"), 2);
    assert!(h.chat.state_prefix("fold-reply/").unwrap().is_empty());
}

fn repeated_exit() -> Vec<Value> {
    let exit = update(
        "tool_call_update",
        json!({
            "toolCallId":"job", "status":"completed", "rawOutput":{"exit_code":0},
            "_meta":{"terminal_output":{"terminal_id":"job","data":"signed receipt 832"}}
        }),
    );
    vec![
        json!({"dir":"mux","kind":"turn_started","msg":{}}),
        update(
            "tool_call",
            json!({"toolCallId":"job","title":"Bash","rawInput":{"command":"report"}}),
        ),
        exit.clone(),
        exit,
        json!({"dir":"mux","kind":"turn_end","msg":{}}),
    ]
}

#[test]
fn repeated_exit_crash_child() {
    child(
        Box::new(|_, _| repeated_exit().into_iter().take(3).collect()),
        |h| {
            h.connect();
            h.say("user_local", "hello");
            h.settle();
        },
    );
}

#[test]
fn a_crash_between_two_exit_pages_keeps_one_terminal_result() {
    if std::env::var_os(CRASH_DIR).is_some() {
        return;
    }
    let work = tempfile::tempdir().unwrap();
    let (aborted, home) = crash_child("repeated_exit_crash_child", "turn:after-fold", work.path());
    assert!(aborted);
    let mut h = restart(&home, default_script(), &["hello"]);
    {
        let mut old = h.agents.inner.lock().unwrap();
        old.specs.push(Default::default());
        old.session_status.insert("s1".into(), "idle".into());
    }
    h.agents.set_events("s1", repeated_exit());
    h.connect();
    h.settle();
    let log = h.log();
    assert_eq!(count(&log, "echo", "signed receipt 832"), 1, "{log:?}");
    assert!(h.chat.state_prefix("fold-terminal/").unwrap().is_empty());
    assert!(h.chat.state_prefix("fold-completed/").unwrap().is_empty());
}

#[test]
fn a_crash_while_a_turn_is_folded_logs_each_step_once() {
    if std::env::var_os(CRASH_DIR).is_some() {
        return;
    }
    // Appends: #1 logs "hello", #2 records the new session (before its
    // prompt starts), #3 folds its events; `turn:after-fold` is after #3,
    // before the brain saves the turn's position. (point, steps folded)
    for (point, folded) in [
        ("append:before-commit#2", false),
        ("append:before-commit#3", true),
        ("turn:after-fold", true),
    ] {
        let work = tempfile::tempdir().unwrap();
        let (aborted, home) = crash_child("fold_crash_child", point, work.path());
        assert!(aborted, "{point}");
        let mut h = restart(&home, default_script(), &["hello"]);
        // The stopped turn's session lives on in acpmux with its events.
        h.agents.set_events("s1", turn_events());
        h.connect();
        h.settle();
        let log = h.log();
        assert_eq!(count(&log, "user", "hello"), 1, "{point}: {log:?}");
        // A session that never got its prompt did nothing; one that did has
        // each step in the log exactly once. Then the cut turn resumes once
        // (E23) and its own turn logs the same script's steps once more.
        assert_eq!(
            count(
                &log,
                "user",
                "The server restarted, cutting the turn; nothing was lost: go on."
            ),
            1,
            "{point}: {log:?}"
        );
        for (kind, text) in [
            ("talk", "Checking."),
            ("tool", "Bash {\"command\":\"ls\"}"),
            ("echo", "a.txt"),
            ("talk", "answer 0"),
        ] {
            assert_eq!(
                count(&log, kind, text),
                usize::from(folded) + 1,
                "{point}: {kind} {text}: {log:?}"
            );
        }
    }
}

#[test]
fn an_old_host_json_moves_into_the_database_once() {
    let dir = tempfile::tempdir().unwrap();
    StateFile::new(&dir.path().join("host.json"))
        .save(&HostState {
            conversation: Some(CONV.into()),
            logged_seq: 7,
            ..Default::default()
        })
        .unwrap();
    let chat = open_chat(&dir.path().join("chat"));
    let file = StateFile::new(&dir.path().join("host.json")).attach(chat.clone());
    assert_eq!(file.load().logged_seq, 7);
    assert!(!dir.path().join("host.json").exists());
    assert!(dir.path().join("host.json.imported").exists());
    let rows = chat.state_prefix("host/").unwrap();
    assert!(
        rows.iter().any(|(k, v)| k == "host/logged_seq" && v == "7"),
        "{rows:?}"
    );
    // Saving writes only what changed.
    let mut state = file.load();
    state.logged_seq = 8;
    assert_eq!(
        file.writes(&state),
        vec![("host/logged_seq".to_owned(), Some("8".to_owned()))]
    );
    file.save(&state).unwrap();
    drop(file);
    // A stray host.json written later is not imported again.
    std::fs::write(
        dir.path().join("host.json"),
        json!({"logged_seq": 1}).to_string(),
    )
    .unwrap();
    let file = StateFile::new(&dir.path().join("host.json")).attach(chat.clone());
    assert_eq!(file.load().logged_seq, 8);
}

/// The pending turn, its items and the cursor live in the database: a host
/// stopped mid-turn (no crash, just gone) finds them all at the next start.
/// (The images lane's `Item.images` and `HostState.undescribed` ride the
/// same rows: `host/turn` and `host/undescribed`.)
#[test]
fn a_pending_turn_and_its_items_survive_a_restart_in_the_database() {
    let mut h = Harness::new(default_script());
    h.agents.hold(true);
    h.connect();
    h.say("user_local", "first");
    while h.agents.inner.lock().unwrap().prompts.is_empty() {
        h.poll_step();
    }
    // The turn is running: its pending record is in the database.
    let rows = h.chat.state_prefix("host/turn").unwrap();
    let turn: serde_json::Value = serde_json::from_str(&rows[0].1).unwrap();
    assert_eq!(turn["items"], json!([{"seq": 1, "child": null}]), "{turn}");
    assert!(turn["key"].as_str().unwrap().starts_with("turn:optchat:0:"));
    let Harness {
        dir,
        chat,
        owner,
        brain,
        ..
    } = h;
    drop(brain);
    chat.shutdown();
    drop(chat);
    let mut h = Harness::in_dir(dir, default_script(), owner);
    h.connect();
    h.settle();
    assert_eq!(count(&h.log(), "user", "first"), 1);
    assert!(h.brain.state().turn.is_none());
    let sends = h.owner.lock().unwrap().sends();
    // The cut turn is resumed and answers once (E23).
    assert_eq!(sends.len(), 1, "{sends:?}");
    assert!(!sends[0].1.starts_with("(interrupted"), "{sends:?}");
}

fn two_part_reply() -> Vec<Value> {
    ["ans", "wer"]
        .into_iter()
        .map(|s| {
            update(
                "agent_message_chunk",
                json!({"messageId":"same","content":{"type":"text","text":s}}),
            )
        })
        .collect()
}

#[test]
fn stale_reply_crash_child() {
    use optchat_chief::turn::{Orphan, adopt_orphan};
    child(default_script(), |h| {
        h.chat
            .put_state(&[
                ("fold-reply/old".into(), Some("0".into())),
                ("fold-draft/old".into(), Some("ans".into())),
            ])
            .unwrap();
        let orphan = Orphan {
            session: "old".into(),
            after: 1,
            owner_stopped: false,
        };
        h.agents.set_events("old", two_part_reply());
        h.agents.inner.lock().unwrap().conditional_busy = true;
        let _ = adopt_orphan(&*h.agents, &h.chat, &orphan, &|_| {});
    });
}

#[test]
fn a_crash_after_extending_a_draft_never_purges_its_newer_page_on_stop() {
    use optchat_chief::turn::{Orphan, adopt_orphan};
    if std::env::var_os(CRASH_DIR).is_some() {
        return;
    }
    let work = tempfile::tempdir().unwrap();
    let (aborted, home) = crash_child("stale_reply_crash_child", "orphan:after-fold", work.path());
    assert!(aborted);
    let h = restart(&home, default_script(), &[]);
    let orphan = Orphan {
        session: "old".into(),
        after: 1,
        owner_stopped: true,
    };
    h.agents.set_events("old", two_part_reply());
    h.agents.inner.lock().unwrap().events_error = Some("missing first read".into());
    assert!(adopt_orphan(&*h.agents, &h.chat, &orphan, &|_| {}).is_err());
    assert_eq!(h.agents.inner.lock().unwrap().cancels, ["old"]);
    assert!(h.agents.inner.lock().unwrap().ended.is_empty());
    h.agents.inner.lock().unwrap().events_error = None;
    adopt_orphan(&*h.agents, &h.chat, &orphan, &|_| {}).unwrap();
    assert_eq!(h.log(), [("talk".into(), "answer".into())]);
    assert_eq!(h.agents.inner.lock().unwrap().ended, ["old"]);
}

fn pi_receipts() -> Vec<Value> {
    let note = |text: &str| {
        update(
            "agent_message_chunk",
            json!({"content":{"type":"text","text":text}}),
        )
    };
    vec![
        json!({"dir":"mux","kind":"turn_started","msg":{}}),
        update(
            "tool_call",
            json!({"toolCallId":"x","title":"Bash","status":"in_progress","rawInput":{"command":"publish-ticket"}}),
        ),
        update(
            "tool_call_update",
            json!({"toolCallId":"x","status":"completed","rawOutput":{"exit_code":0}}),
        ),
        note("Retrying (attempt 1/3, waiting 2s)..."),
        note("Retry finished, resuming."),
        json!({"dir":"mux","kind":"turn_end","msg":{"stopReason":"end_turn"}}),
    ]
}

fn crash_in_pi(first: usize) {
    let Some(dir) = std::env::var_os(CRASH_DIR).map(PathBuf::from) else {
        return;
    };
    let home = tempfile::TempDir::new_in(&dir).unwrap();
    let resume = dir.join("resuming");
    let resuming = resume.exists();
    if resuming {
        copy_home(
            Path::new(std::fs::read_to_string(resume).unwrap().trim()),
            home.path(),
        );
    }
    std::fs::write(dir.join("home.txt"), home.path().display().to_string()).unwrap();
    let mut owner = Owner {
        summary: Some(summary()),
        ..Default::default()
    };
    if resuming {
        owner.messages.push(message(1, "user_local", "hello"));
    }
    let owner = Arc::new(Mutex::new(owner));
    let mut cfg = settings(home.path());
    cfg.harness = "personal-pi".into();
    cfg.effort = None;
    cfg.families
        .insert("personal-pi".into(), optchat_chief::acpmux::Family::Other);
    cfg.other_preset = Some("optchat-chief-other-1a2b3c4d".into());
    let mut h = Harness::configured(
        home,
        Box::new(move |_, _| pi_receipts().into_iter().take(first).collect()),
        owner,
        cfg,
        Arc::new(|_| {}),
    );
    let mut profiles = catalog();
    profiles["harnesses"]["personal-pi"] = json!({"kind":"acp","argv":["pi-acp"],"family":"pi"});
    h.agents.inner.lock().unwrap().catalog = Some(profiles);
    if resuming {
        let mut old = h.agents.inner.lock().unwrap();
        old.specs.push(Default::default());
        old.session_status.insert("s1".into(), "idle".into());
        drop(old);
        h.agents
            .set_events("s1", pi_receipts().into_iter().take(3).collect());
    }
    h.connect();
    if dir.join("scheduled-test").exists() {
        let call = optchat_chief::tools::Call::parse(
            "automation",
            &json!({"action":"add","name":"Report","prompt":"Status","cron":"0 9 * * *"}),
        )
        .unwrap();
        let optchat_chief::tools::Call::Automation(add) = call else {
            panic!()
        };
        let (reply, answer) = std::sync::mpsc::channel();
        h.brain
            .step(optchat_chief::brain::Input::Automation { call: add, reply });
        answer.recv().unwrap().unwrap();
        let at = h.brain.automations()[0].next_ms.unwrap();
        h.brain.fire_automations_at(at);
    } else if !resuming {
        h.say("user_local", "hello");
    }
    h.settle();
}

#[test]
fn pi_terminal_crash_child() {
    crash_in_pi(6);
}
#[test]
fn pi_prior_page_crash_child() {
    crash_in_pi(3);
}

#[test]
fn a_pi_terminal_failure_after_a_tool_is_not_a_resume_after_restart() {
    for child in ["pi_terminal_crash_child", "pi_prior_page_crash_child"] {
        let work = tempfile::tempdir().unwrap();
        let (aborted, home) = crash_child(child, "turn:after-fold", work.path());
        assert!(aborted);
        let mut h = restart(&home, default_script(), &["hello"]);
        {
            let mut old = h.agents.inner.lock().unwrap();
            old.specs.push(Default::default());
            old.session_status.insert("s1".into(), "idle".into());
        }
        assert!(
            h.chat.state("fold-pi/s1").unwrap().is_some(),
            "test must span a real Pi profile"
        );
        h.agents.set_events("s1", pi_receipts());
        h.connect();
        h.settle();
        let posts = h.owner.lock().unwrap().sends();
        assert!(
            h.agents.inner.lock().unwrap().prompt_sessions.is_empty(),
            "{child}: sent another prompt after tool execution: {posts:?}"
        );
        assert_eq!(posts.len(), 1, "{child}: {posts:?}");
        assert!(posts[0].1.contains("no answer"), "{posts:?}");
        assert!(h.brain.awaiting_replies().is_empty());
        assert!(h.brain.state().resumes.is_empty());
        assert!(h.chat.state_prefix("fold-pi").unwrap().is_empty());
    }
}

#[test]
fn banner_crash_child() {
    child(
        Box::new(|_, _| {
            vec![
                json!({"dir":"mux","kind":"background_turn","msg":{"state":"started","id":"boot"}}),
            ]
        }),
        |h| {
            h.connect();
            h.say("user_local", "hello");
            h.settle();
        },
    );
}

#[test]
fn a_live_startup_bracket_is_not_foreground_talk_after_crash() {
    let work = tempfile::tempdir().unwrap();
    let (aborted, home) = crash_child("banner_crash_child", "turn:after-fold", work.path());
    assert!(aborted);
    let mut h = restart(&home, default_script(), &["hello"]);
    {
        let mut old = h.agents.inner.lock().unwrap();
        old.specs.push(Default::default());
        old.session_status.insert("s1".into(), "idle".into());
    }
    let mut events = vec![
        json!({"dir":"mux","kind":"background_turn","msg":{"state":"started","id":"boot"}}),
        update(
            "agent_message_chunk",
            json!({"content":{"type":"text","text":"Startup banner"}}),
        ),
        json!({"dir":"mux","kind":"background_turn","msg":{"state":"ended","id":"boot","reason":"prompt"}}),
    ];
    events.extend(turn_events());
    h.agents.set_events("s1", events);
    h.connect();
    h.settle();
    assert!(!h.log().iter().any(|(_, t)| t.contains("Startup banner")));
    assert!(
        !h.owner
            .lock()
            .unwrap()
            .sends()
            .iter()
            .any(|(_, t)| t.contains("Startup banner"))
    );
}

fn report_after_move(events: &mut Vec<Value>) {
    events.extend([
        json!({"dir":"mux","kind":"process_update","msg":{"process":{"origin":"user_backgrounded","toolCallId":"x","id":"s1/x","state":"running"}}}),
        update("tool_call_update",json!({"toolCallId":"x","status":"completed"})),
        update("agent_message_chunk", json!({"content":{"type":"text","text":"Foreground response"}})),
        json!({"dir":"mux","kind":"turn_end","msg":{"stopReason":"end_turn"}}),
        json!({"dir":"mux","kind":"background_turn","msg":{"state":"started","id":"b1","trigger":"task_notification"}}),
        update("agent_message_chunk",json!({"content":{"type":"text","text":"First report"}})),
        json!({"dir":"mux","kind":"background_turn","msg":{"state":"ended","id":"b1","reason":"result"}}),
        json!({"dir":"mux","kind":"background_turn","msg":{"state":"started","id":"b2","trigger":"task_notification"}}),
        update("agent_message_chunk",json!({"content":{"type":"text","text":"Adapter notice"},"_meta":{"piAcp":{"notify":{"level":"info"}}}})),
        update("agent_message_chunk",json!({"content":{"type":"text","text":"Second report"}})),
        json!({"dir":"mux","kind":"background_turn","msg":{"state":"ended","id":"b2","reason":"result"}})
    ]);
}

#[test]
fn a_live_startup_bracket_can_precede_genuine_reports_after_crash() {
    for pi in [false, true] {
        let work = tempfile::tempdir().unwrap();
        let (aborted, home) = crash_child(
            if pi {
                "pi_prior_page_crash_child"
            } else {
                "banner_crash_child"
            },
            "turn:after-fold",
            work.path(),
        );
        assert!(aborted);
        let mut h = restart(&home, default_script(), &["hello"]);
        {
            let mut old = h.agents.inner.lock().unwrap();
            old.specs.push(Default::default());
            old.session_status.insert("s1".into(), "idle".into());
            old.conditional_busy = true;
        }
        let mut events = if pi {
            pi_receipts().into_iter().take(3).collect()
        } else {
            vec![
                json!({"dir":"mux","kind":"background_turn","msg":{"state":"started","id":"boot"}}),
                update(
                    "agent_message_chunk",
                    json!({"content":{"type":"text","text":"Startup banner"}}),
                ),
                json!({"dir":"mux","kind":"background_turn","msg":{"state":"ended","id":"boot","reason":"prompt"}}),
                json!({"dir":"mux","kind":"turn_started","msg":{}}),
                update(
                    "tool_call",
                    json!({"toolCallId":"x","title":"Bash","status":"in_progress"}),
                ),
            ]
        };
        report_after_move(&mut events);
        h.agents.set_events("s1", events);
        h.connect();
        h.settle();
        let limit = std::time::Instant::now() + std::time::Duration::from_secs(6);
        while !h.brain.state().outbox.is_empty() {
            let at = h.brain.next_timer().expect("another pending reply");
            assert!(at <= limit);
            std::thread::sleep(at.saturating_duration_since(std::time::Instant::now()));
            h.brain.on_timer();
        }
        let posts = h.owner.lock().unwrap().sends();
        for expected in ["First report", "Second report"] {
            assert_eq!(
                posts.iter().filter(|(_, t)| t.contains(expected)).count(),
                1,
                "Pi {pi}: {posts:?}"
            );
        }
        assert!(
            !posts.iter().any(|(_, t)| t.contains("Startup banner")),
            "Pi {pi}: {posts:?}"
        );
        assert_eq!(
            posts.iter().any(|(_, t)| t.contains("Adapter notice")),
            !pi,
            "Pi {pi}: {posts:?}"
        );
    }
}

#[test]
fn a_pi_terminal_failure_on_the_resume_must_not_submit_a_third_prompt() {
    let work = tempfile::tempdir().unwrap();
    let (aborted, home) = crash_child("pi_prior_page_crash_child", "turn:after-fold", work.path());
    assert!(aborted);
    std::fs::write(work.path().join("resuming"), home.display().to_string()).unwrap();
    let (aborted, resumed) = crash_child("pi_terminal_crash_child", "turn:after-fold", work.path());
    assert!(aborted);
    let mut h = restart(&resumed, default_script(), &["hello"]);
    {
        let mut old = h.agents.inner.lock().unwrap();
        old.specs.extend([Default::default(), Default::default()]);
        old.session_status.insert("s2".into(), "idle".into());
    }
    assert!(h.chat.state("fold-pi/s2").unwrap().is_some());
    h.agents.set_events("s2", pi_receipts());
    h.connect();
    h.settle();
    let posts = h.owner.lock().unwrap().sends();
    assert!(
        h.agents.inner.lock().unwrap().prompt_sessions.is_empty(),
        "resubmitted after second handoff: {posts:?}"
    );
    assert_eq!(posts.len(), 1);
    assert!(posts[0].1.contains("no answer"), "{posts:?}");
    assert!(h.brain.awaiting_replies().is_empty());
    assert!(h.brain.state().resumes.is_empty());
}

#[test]
fn a_pi_retry_progress_page_cannot_seal_an_answer_while_the_agent_is_busy() {
    let work = tempfile::tempdir().unwrap();
    let (aborted, home) = crash_child("pi_prior_page_crash_child", "turn:after-fold", work.path());
    assert!(aborted);
    let mut h = restart(&home, default_script(), &["hello"]);
    {
        let mut old = h.agents.inner.lock().unwrap();
        old.specs.push(Default::default());
        old.session_status.insert("s1".into(), "idle".into());
        old.conditional_busy = true;
    }
    let mut events = pi_receipts();
    let end = events.pop().unwrap();
    h.agents.set_events("s1", events);
    h.connect();
    let posts = h.owner.lock().unwrap().sends();
    assert!(posts.is_empty(), "premature Pi result: {posts:?}");
    assert!(!h.brain.awaiting_replies().is_empty());
    assert!(h.chat.state("fold-pi-failure/s1").unwrap().is_none());
    h.agents.append_events(
        "s1",
        vec![
            update(
                "agent_message_chunk",
                json!({"content":{"type":"text","text":"Succeeded on retry."}}),
            ),
            end,
        ],
    );
    h.agents.inner.lock().unwrap().conditional_busy = false;
    h.brain.step(optchat_chief::brain::Input::from(
        optchat_chief::acpmux::AgentEvent::Down,
    ));
    h.connect();
    h.settle();
    let posts = h.owner.lock().unwrap().sends();
    assert!(
        h.agents.inner.lock().unwrap().prompt_sessions.is_empty(),
        "reissued a published ticket: {posts:?}"
    );
    assert_eq!(posts.len(), 1);
    assert_eq!(posts[0].1, "Succeeded on retry.");
    assert!(
        !posts.iter().any(|(_, s)| s.contains("no answer")),
        "{posts:?}"
    );
    assert!(
        h.log()
            .iter()
            .any(|(_, s)| s.contains("Succeeded on retry."))
    );
}

#[test]
fn a_pi_terminal_failure_refused_by_the_owner_is_retried_without_a_new_turn() {
    let work = tempfile::tempdir().unwrap();
    let (aborted, home) = crash_child("pi_terminal_crash_child", "turn:after-fold", work.path());
    assert!(aborted);
    let mut h = restart(&home, default_script(), &["hello"]);
    {
        let mut old = h.agents.inner.lock().unwrap();
        old.specs.push(Default::default());
        old.session_status.insert("s1".into(), "idle".into());
    }
    h.agents.set_events("s1", pi_receipts());
    h.owner
        .lock()
        .unwrap()
        .rejects
        .push_back(Some("agent_budget".into()));
    h.connect();
    h.settle();
    h.brain.fire_reply_checks_at(u64::MAX / 2);
    h.settle();
    // sends includes refused attempts. The fake owner's messages are
    // the authoritative transcript after the rejection.
    let owner = h.owner.lock().unwrap();
    let attempts = owner.sends();
    assert!(
        h.agents.inner.lock().unwrap().prompt_sessions.is_empty(),
        "{attempts:?}"
    );
    assert_eq!(owner.messages.len(), 2, "{attempts:?}");
    assert_eq!(attempts.len(), 2, "{attempts:?}");
    assert_eq!(owner.messages.last().unwrap().client_msg_id, attempts[1].0);
    assert!(attempts[1].1.contains("no answer"), "{attempts:?}");
    drop(owner);
    assert!(h.brain.awaiting_replies().is_empty());
}

#[test]
fn a_second_handoff_preserves_stop_and_continue_without_a_watchdog_prompt() {
    let work = tempfile::tempdir().unwrap();
    let (aborted, home) = crash_child("pi_prior_page_crash_child", "turn:after-fold", work.path());
    assert!(aborted);
    std::fs::write(work.path().join("resuming"), home.display().to_string()).unwrap();
    let (aborted, resumed) =
        crash_child("pi_prior_page_crash_child", "turn:after-fold", work.path());
    assert!(aborted);
    let mut h = restart(&resumed, default_script(), &["hello"]);
    {
        let mut old = h.agents.inner.lock().unwrap();
        old.specs.extend([Default::default(), Default::default()]);
        old.session_status.insert("s2".into(), "running".into());
    }
    h.agents
        .set_events("s2", pi_receipts().into_iter().take(3).collect());
    h.connect();
    assert_eq!(h.brain.awaiting_replies().len(), 1);
    let (reply, answer) = std::sync::mpsc::channel();
    h.brain.step(optchat_chief::brain::Input::Stop { reply });
    assert_eq!(answer.try_recv().unwrap()["stopped"], true);
    h.brain.fire_reply_checks_at(u64::MAX / 2);
    assert!(h.brain.awaiting_replies().is_empty());
    let saved = &h.brain.state().stopped_reply.as_ref().unwrap().messages;
    assert_eq!(saved.len(), 1);
    assert_eq!(saved[0].id, "msg_1");
    assert!(h.brain.state().resumes.is_empty());
    let agents = h.agents.inner.lock().unwrap();
    assert!(agents.prompt_sessions.is_empty());
    assert_eq!(agents.cancels, ["s2"]);
}

fn pi_failure_handoff(error: bool, rejects: usize) -> Harness {
    let work = tempfile::tempdir().unwrap();
    let (aborted, home) = crash_child("pi_prior_page_crash_child", "turn:after-fold", work.path());
    assert!(aborted);
    let mut h = restart(&home, default_script(), &["hello"]);
    {
        let mut old = h.agents.inner.lock().unwrap();
        old.specs.push(Default::default());
        old.session_status.insert("s1".into(), "idle".into());
    }
    let mut events = pi_receipts();
    if error {
        events.pop();
        events.push(json!({"dir":"mux","kind":"turn_error","msg":{"error":"quota exhausted, reset in 10 minutes"}}));
    }
    h.agents.set_events("s1", events);
    h.owner.lock().unwrap().refused_keys = Some(Default::default());
    for _ in 0..rejects {
        h.owner
            .lock()
            .unwrap()
            .rejects
            .push_back(Some("agent_budget".into()));
    }
    h.connect();
    h.settle();
    h
}

#[test]
fn a_pi_terminal_failure_preserves_the_provider_diagnostic() {
    let h = pi_failure_handoff(true, 0);
    let posts = h.owner.lock().unwrap().sends();
    assert_eq!(posts.len(), 1);
    assert!(
        posts[0].1.contains("quota exhausted, reset in 10 minutes"),
        "{posts:?}"
    );
    assert!(h.agents.inner.lock().unwrap().prompt_sessions.is_empty());
}

#[test]
fn a_pi_terminal_failure_survives_another_refusal_and_an_unrelated_reply() {
    for rejections in [1, 2] {
        let mut h = pi_failure_handoff(false, rejections);
        if rejections == 2 {
            h.brain.fire_reply_checks_at(u64::MAX / 3);
            h.settle();
        }
        assert_eq!(h.owner.lock().unwrap().messages.len(), 1);
        h.say("user_local", "A new unrelated question.");
        h.settle();
        assert_eq!(
            h.brain.awaiting_replies().len(),
            1,
            "lost earlier notice after {rejections} refusals"
        );
        h.brain.fire_reply_checks_at(u64::MAX / 2);
        h.settle_posts();
        assert_eq!(h.agents.inner.lock().unwrap().prompt_sessions.len(), 1);
        let owner = h.owner.lock().unwrap();
        let attempts = owner.sends();
        // Two owner requests, one answer to the new question and
        // one accepted failure notice for the interrupted request.
        assert_eq!(owner.messages.len(), 4, "{attempts:?}");
        assert_eq!(
            owner
                .messages
                .iter()
                .filter(|m| m.client_msg_id
                    == if rejections == 1 {
                        "delivery-pi-result-s1"
                    } else {
                        "delivery-1-pi-result-s1"
                    })
                .count(),
            1
        );
        assert_eq!(
            attempts
                .iter()
                .filter(|(_, t)| t.contains("no answer"))
                .count(),
            rejections + 1
        );
        assert!(h.brain.awaiting_replies().is_empty());
    }
}

#[test]
fn a_refused_group_uses_one_identical_retry_with_staggered_deadlines() {
    use cmux_conversation::Op;
    use optchat_chief::state::Awaiting;
    let dir = tempfile::tempdir().unwrap();
    let owner = Arc::new(Mutex::new(Owner {
        summary: Some(summary()),
        messages: vec![
            message(1, "user_local", "watchdog"),
            message(2, "user_local", "steer"),
        ],
        ..Default::default()
    }));
    let item = |seq, tries, due| Awaiting {
        id: format!("msg_{seq}"),
        seq,
        since_ms: 1,
        tries,
        due_ms: Some(due),
        final_notice: Some("the turn stopped".into()),
        notice_key: Some("held-pair".into()),
        ..Default::default()
    };
    StateFile::new(&dir.path().join("host.json"))
        .save(&HostState {
            conversation: Some(CONV.into()),
            logged_seq: 2,
            awaiting: vec![item(1, 1, 30000), item(2, 0, 5000)],
            ..Default::default()
        })
        .unwrap();
    let mut h = Harness::in_dir(dir, default_script(), owner);
    h.connect();
    h.settle();
    h.brain.fire_reply_checks_at(5000);
    h.settle_posts();
    assert!(
        h.brain.awaiting_replies().is_empty(),
        "{:?}",
        h.brain.awaiting_replies()
    );
    h.brain.fire_reply_checks_at(30000);
    h.settle_posts();
    let records = h.owner.lock().unwrap();
    let ops = records
        .ops
        .iter()
        .filter(|(key, _)| key == "delivery-held-pair")
        .collect::<Vec<_>>();
    assert_eq!(ops.len(), 1);
    let Op::MessageSend {
        client_msg_id,
        answers,
        reply_to,
        ..
    } = &ops[0].1
    else {
        panic!("expected a send")
    };
    assert_eq!(client_msg_id, &ops[0].0);
    assert_eq!(answers, &["msg_1", "msg_2"]);
    assert_eq!(reply_to.as_ref().unwrap().message_id, "msg_1");
    assert!(h.agents.inner.lock().unwrap().prompt_sessions.is_empty());
}

#[test]
fn a_scheduled_pi_answer_recovered_after_a_handoff_is_delivered_once() {
    let h = scheduled_pi_handoff("scheduled result");
    let posts = h.owner.lock().unwrap().sends();
    assert_eq!(posts.len(), 1, "{posts:?}");
    assert_eq!(posts[0].1, "scheduled result");
}

#[test]
fn a_scheduled_pi_silent_end_after_a_tool_has_no_new_prompt_or_post() {
    let h = scheduled_pi_handoff("NO_REPLY");
    assert!(h.owner.lock().unwrap().sends().is_empty());
}

fn scheduled_pi_handoff(text: &str) -> Harness {
    let work = tempfile::tempdir().unwrap();
    std::fs::write(work.path().join("scheduled-test"), "").unwrap();
    let (aborted, home) = crash_child("pi_prior_page_crash_child", "turn:after-fold", work.path());
    assert!(aborted);
    let mut h = restart(&home, default_script(), &[]);
    {
        let mut old = h.agents.inner.lock().unwrap();
        old.specs.push(Default::default());
        old.session_status.insert("s1".into(), "idle".into());
    }
    let mut events = pi_receipts();
    events.insert(
        events.len() - 1,
        update(
            "agent_message_chunk",
            json!({"content":{"type":"text","text":text}}),
        ),
    );
    h.agents.set_events("s1", events);
    h.connect();
    h.settle_posts();
    assert!(h.agents.inner.lock().unwrap().prompt_sessions.is_empty());
    assert!(h.brain.state().resumes.is_empty());
    h
}

#[test]
fn a_recovered_pi_post_leaves_the_working_child_pending() {
    use optchat_chief::state::{SpawnRecord, SubRecord, SubStatus};
    let work = tempfile::tempdir().unwrap();
    let (aborted, home) = crash_child("pi_prior_page_crash_child", "turn:after-fold", work.path());
    assert!(aborted);
    {
        let file = StateFile::new(&home.join("host.json")).attach(open_chat(&home.join("chat")));
        let mut state = file.load();
        state.spawns.insert(
            "task".into(),
            SpawnRecord {
                answers: vec!["msg_1".into()],
                subs: vec![SubRecord {
                    id: "a1".into(),
                    session_id: Some("s2".into()),
                    status: SubStatus::Running,
                    ..SubRecord::default()
                }],
                ..SpawnRecord::default()
            },
        );
        file.save(&state).unwrap();
    }
    let mut h = restart(&home, default_script(), &["hello"]);
    {
        let mut old = h.agents.inner.lock().unwrap();
        old.specs.push(Default::default());
        old.session_status.insert("s1".into(), "idle".into());
        old.specs.push(Default::default());
        old.session_status.insert("s2".into(), "running".into());
    }
    h.agents.set_events("s1", pi_receipts());
    let running = serde_json::from_value(
        json!({"sessionId":"s2","name":"a1","harness":"fake","cwd":"/tmp","status":"running"}),
    )
    .unwrap();
    h.connect_with(vec![running]);
    h.settle_posts();
    let owner = h.owner.lock().unwrap();
    let (answers, pending) = owner
        .ops
        .iter()
        .find_map(|(_, op)| match op {
            cmux_conversation::Op::MessageSend {
                answers,
                answers_pending,
                ..
            } if answers.iter().any(|a| a == "msg_1") => Some((answers, answers_pending)),
            _ => None,
        })
        .expect("posted the terminal diagnostic");
    assert_eq!(answers, &["msg_1"]);
    assert_eq!(pending, &["msg_1"]);
    assert_eq!(h.brain.state().open_answers, ["msg_1"]);
}

fn pi_final_child_result(text: &str) {
    pi_final_child_delivery(text, false, false, false);
}

fn pi_final_child_delivery(text: &str, progress: bool, reject: bool, untold: bool) {
    use cmux_conversation::{Op, Part, WorkStatus};
    use optchat_chief::state::{SpawnRecord, SubRecord, SubStatus};
    let work = tempfile::tempdir().unwrap();
    let (aborted, home) = crash_child("pi_prior_page_crash_child", "turn:after-fold", work.path());
    assert!(aborted);
    {
        let file = StateFile::new(&home.join("host.json")).attach(open_chat(&home.join("chat")));
        let mut state = file.load();
        assert_eq!(state.turn.as_ref().unwrap().answers, ["msg_1"]);
        state.awaiting.clear();
        state.open_answers = vec!["msg_1".into()];
        state.spawns.insert(
            "task".into(),
            SpawnRecord {
                answers: vec!["msg_1".into()],
                subs: vec![SubRecord {
                    id: "a1".into(),
                    status: SubStatus::Reported,
                    ..Default::default()
                }],
                ..Default::default()
            },
        );
        if progress {
            let progress_key = if text == "NO_REPLY" {
                "pi-result-older"
            } else {
                "turn:optchat:progress"
            };
            state.awaiting.push(optchat_chief::state::Awaiting {
                id: "msg_1".into(),
                seq: 1,
                final_notice: Some("Getting started".into()),
                notice_key: Some(progress_key.into()),
                ..Default::default()
            });
            let entry:optchat_chief::state::OutboxEntry=serde_json::from_value(json!({
                "conversation":state.conversation.clone().unwrap(),
                "idempotency_key":progress_key,
                "op":{"kind":"message.send","client_msg_id":progress_key,"parts":[{"type":"text","text":"Getting started"}],
                    "answers":["msg_1"],"answers_pending":["msg_1"]},
                "attempted":true,"rate_retried":true,"rate_attempts":1,
                "not_before":std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_millis() as u64 + 300
            })).unwrap();
            state.outbox.push(entry);
        }
        if untold {
            state.untold.push(optchat_chief::state::Untold {
                id: "a1".into(),
                ..Default::default()
            });
        }
        file.save(&state).unwrap();
    }
    let mut h = restart(&home, default_script(), &["hello"]);
    {
        let mut old = h.agents.inner.lock().unwrap();
        old.specs.push(Default::default());
        old.session_status.insert("s1".into(), "idle".into());
    }
    let mut events = pi_receipts();
    events.insert(
        events.len() - 1,
        update(
            "agent_message_chunk",
            json!({"content":{"type":"text","text":text}}),
        ),
    );
    h.agents.set_events("s1", events);
    if reject {
        let mut owner = h.owner.lock().unwrap();
        if progress {
            owner.rejects.push_back(None);
        }
        owner.rejects.push_back(Some("agent_budget".into()));
    }
    h.connect();
    h.settle_posts();
    if reject {
        h.brain.fire_reply_checks_at(u64::MAX / 2);
        h.settle_posts();
    }
    let owner = h.owner.lock().unwrap();
    let posts: Vec<_> = owner
        .ops
        .iter()
        .filter(|(key, _)| owner.messages.iter().any(|m| m.client_msg_id == *key))
        .filter_map(|(_, op)| match op {
            Op::MessageSend {
                answers,
                answers_pending,
                parts,
                reply_to,
                ..
            } if answers.iter().any(|a| a == "msg_1") && answers_pending.is_empty() => {
                assert!(reply_to.is_none());
                Some(parts)
            }
            _ => None,
        })
        .collect();
    assert_eq!(posts.len(), 1, "{posts:?}");
    if text == "NO_REPLY" {
        assert!(matches!(
            posts[0].as_slice(),
            [Part::Work {
                status: WorkStatus::Done,
                ..
            }]
        ));
    } else {
        assert!(matches!(posts[0].as_slice(),[Part::Text{text:t,..}] if t==text));
    }
    assert!(h.agents.inner.lock().unwrap().prompt_sessions.is_empty());
    assert!(h.brain.state().open_answers.is_empty());
    assert!(h.brain.awaiting_replies().is_empty());
    assert!(h.brain.state().untold.is_empty());
    assert!(h.brain.state().resumes.is_empty());
}
#[test]
fn a_final_pi_child_report_can_close_an_answer_silently() {
    pi_final_child_result("NO_REPLY");
}
#[test]
fn a_final_pi_child_report_can_close_an_answer_with_text() {
    pi_final_child_result("Completed task");
}

#[test]
fn a_queued_progress_report_cannot_suppress_a_final_pi_child_result() {
    for text in ["Completed task", "NO_REPLY"] {
        pi_final_child_delivery(text, true, false, false);
    }
}
#[test]
fn a_refused_final_pi_child_result_stays_a_delivery_not_a_new_execution() {
    for text in ["Completed task", "NO_REPLY"] {
        pi_final_child_delivery(text, false, true, false);
    }
}
#[test]
fn a_recovered_pi_child_result_marks_the_named_child_told() {
    pi_final_child_delivery("a1 finished", false, false, true);
}
#[test]
fn a_progress_report_then_a_refused_final_pi_result_retries_only_the_delivery() {
    for text in ["a1 finished", "NO_REPLY"] {
        pi_final_child_delivery(text, true, true, text != "NO_REPLY");
    }
}

#[test]
fn an_ordinary_pi_answer_after_a_tool_is_delivered_on_restart_without_rerunning_it() {
    let work = tempfile::tempdir().unwrap();
    let (aborted, home) = crash_child("pi_prior_page_crash_child", "turn:after-fold", work.path());
    assert!(aborted);
    let mut h = restart(&home, default_script(), &["hello"]);
    {
        let mut old = h.agents.inner.lock().unwrap();
        old.specs.push(Default::default());
        old.session_status.insert("s1".into(), "idle".into());
    }
    let mut events = pi_receipts();
    events.splice(
        3..5,
        [update(
            "agent_message_chunk",
            json!({"content":{"type":"text","text":"Published ticket 216"}}),
        )],
    );
    h.agents.set_events("s1", events);
    h.connect();
    h.settle_posts();
    let owner = h.owner.lock().unwrap();
    assert!(
        h.agents.inner.lock().unwrap().prompt_sessions.is_empty(),
        "{:?}",
        owner.sends()
    );
    assert_eq!(owner.messages.len(), 2);
    assert_eq!(
        owner
            .sends()
            .iter()
            .filter(|(_, text)| text == "Published ticket 216")
            .count(),
        1
    );
    assert!(h.brain.state().resumes.is_empty());
    assert!(h.brain.awaiting_replies().is_empty());
}

#[test]
fn pi_start_page_crash_child() {
    crash_in_pi(1);
}

#[test]
fn a_pi_progress_line_before_a_tool_cannot_become_its_answer_or_replay_the_tool() {
    let h = pi_tool_recovery(false);
    let owner = h.owner.lock().unwrap();
    let sends = owner.sends();
    assert_eq!(sends.len(), 1, "{sends:?}");
    assert!(
        sends[0].1.contains("Check any work already done"),
        "{sends:?}"
    );
    assert!(!sends[0].1.contains("Checking now."));
}

#[test]
fn a_pi_tool_on_a_previous_page_cannot_be_replayed_after_an_empty_clean_end() {
    let work = tempfile::tempdir().unwrap();
    let (aborted, home) = crash_child("pi_prior_page_crash_child", "turn:after-fold", work.path());
    assert!(aborted);
    let mut h = restart(&home, default_script(), &["hello"]);
    {
        let mut old = h.agents.inner.lock().unwrap();
        old.specs.push(Default::default());
        old.session_status.insert("s1".into(), "idle".into());
    }
    let mut events = pi_receipts();
    events.drain(3..5);
    h.agents.set_events("s1", events);
    h.connect();
    h.settle_posts();
    assert!(h.agents.inner.lock().unwrap().prompt_sessions.is_empty());
    let sends = h.owner.lock().unwrap().sends();
    assert_eq!(sends.len(), 1, "{sends:?}");
    assert!(
        sends[0].1.contains("Check any work already done"),
        "{sends:?}"
    );
    assert!(h.brain.state().resumes.is_empty());
}

#[test]
fn a_pi_answer_after_a_sent_progress_report_reaches_the_person_once() {
    let h = pi_tool_recovery(true);
    let owner = h.owner.lock().unwrap();
    let sends = owner.sends();
    assert_eq!(sends.len(), 1, "{sends:?}");
    assert_eq!(sends[0].1, "Published ticket 216");
}

fn pi_tool_recovery(sent: bool) -> Harness {
    let work = tempfile::tempdir().unwrap();
    let (aborted, home) = crash_child("pi_start_page_crash_child", "turn:after-fold", work.path());
    assert!(aborted);
    if sent {
        // A separate send during the turn has settled the watchdog.
        let file = StateFile::new(&home.join("host.json")).attach(open_chat(&home.join("chat")));
        let mut state = file.load();
        assert_eq!(state.turn.as_ref().unwrap().answers, ["msg_1"]);
        state.awaiting.clear();
        assert!(state.open_answers.is_empty());
        file.save(&state).unwrap();
    }
    let mut h = restart(&home, default_script(), &["hello"]);
    {
        let mut old = h.agents.inner.lock().unwrap();
        old.specs.push(Default::default());
        old.session_status.insert("s1".into(), "idle".into());
    }
    let mut events = pi_receipts();
    let talk = |text: &str| {
        update(
            "agent_message_chunk",
            json!({"content":{"type":"text","text":text}}),
        )
    };
    events.drain(3..5);
    events.insert(1, talk("Checking now."));
    if sent {
        events.insert(4, talk("Published ticket 216"));
    }
    h.agents.set_events("s1", events);
    h.connect();
    h.settle_posts();
    assert!(h.agents.inner.lock().unwrap().prompt_sessions.is_empty());
    assert!(h.brain.state().resumes.is_empty());
    assert!(h.brain.awaiting_replies().is_empty());
    h
}
