// cmux#74746: the menu bar listed Computer Use sessions whose agent, chat or terminal was gone
// ("cmux DEV 74258-new-tab-jumps-to-end", "Google Chrome" with nothing running), and Show
// Window answered that cmux could not find the terminal. These pin that a session whose owner
// is gone is never listed and is ended on its worker once.

use std::collections::{HashMap, HashSet};

use serde_json::{Value, json};

use super::*;

const NOW: i64 = 10_000_000_000;

struct Known {
    dead: HashSet<u32>,
    chats: HashMap<String, ChatPhase>,
}

impl Owners for Known {
    fn pid_alive(&self, pid: u32) -> bool {
        !self.dead.contains(&pid)
    }
    fn chat(&self, session: &str) -> Option<ChatPhase> {
        self.chats.get(session).copied()
    }
}

fn known(dead: &[u32], chats: &[(&str, ChatPhase)]) -> Known {
    Known {
        dead: dead.iter().copied().collect(),
        chats: chats.iter().map(|(s, p)| ((*s).to_owned(), *p)).collect(),
    }
}

fn row(session: &str, last_action_ms: i64) -> Value {
    json!({"session": session, "label": "Claude Code", "last_action_ms": last_action_ms,
        "app": {"id": "com.google.Chrome", "name": "Google Chrome"}})
}

fn sessions(rows: &Value) -> Vec<&str> {
    rows.as_array().unwrap().iter().filter_map(|r| r["session"].as_str()).collect()
}

#[test]
fn a_terminal_agent_whose_process_exited_is_ended() {
    let owners = known(&[4242], &[]);
    assert_eq!(verdict("terminal:T1:4242", NOW, NOW, &owners), Verdict::End);
    assert_eq!(verdict("terminal:T1:4243", NOW, NOW, &owners), Verdict::Keep);
    // A key with no pid has no process to check: it goes only when it goes quiet.
    assert_eq!(verdict("terminal:T1:", NOW, NOW, &owners), Verdict::Keep);
    assert_eq!(verdict("terminal::4242", NOW, NOW, &owners), Verdict::Keep);
}

#[test]
fn a_closed_chat_is_ended_and_a_finished_turn_is_idled_after_its_grace() {
    let owners = known(
        &[],
        &[
            ("closed", ChatPhase::Closed),
            ("idle", ChatPhase::Idle),
            ("running", ChatPhase::Running),
        ],
    );
    assert_eq!(verdict("closed", NOW, NOW, &owners), Verdict::End);
    // Its turn ended a moment ago: the turn end's own idle usually ends it first.
    assert_eq!(verdict("idle", NOW - 1_000, NOW, &owners), Verdict::Keep);
    assert_eq!(verdict("idle", NOW - IDLE_GRACE_MS, NOW, &owners), Verdict::Idle);
    // A running turn's session that thinks a while stays listed.
    assert_eq!(verdict("running", NOW - IDLE_GRACE_MS * 3, NOW, &owners), Verdict::Keep);
    // A chat the daemon does not know (no acpmux watch yet, another machine's) keeps its row.
    assert_eq!(verdict("unknown-chat", NOW - IDLE_GRACE_MS * 3, NOW, &owners), Verdict::Keep);
}

#[test]
fn any_session_quiet_past_the_forget_window_is_not_listed() {
    let owners = known(&[], &[("running", ChatPhase::Running)]);
    for key in ["running", "unknown-chat", "terminal:T1:1", "cli", "cli:script", "remote:m:k"] {
        assert_eq!(verdict(key, NOW - FORGET_AFTER_MS + 1, NOW, &owners), Verdict::Keep, "{key}");
        assert_eq!(verdict(key, NOW - FORGET_AFTER_MS, NOW, &owners), Verdict::Hide, "{key}");
    }
}

#[test]
fn detached_sessions_have_no_owner_to_check() {
    // A chat registry entry that happens to share the key changes nothing for them.
    let owners = known(&[], &[("cli", ChatPhase::Closed), ("remote:m:k", ChatPhase::Closed)]);
    for key in ["cli", "cli:script", "remote:m:k", "unbound-0190"] {
        assert_eq!(verdict(key, NOW, NOW, &owners), Verdict::Keep, "{key}");
    }
}

#[test]
fn rows_a_host_reports_at_launch_with_their_owners_gone_are_never_listed_and_ended_once() {
    let mut state = ReaperState::default();
    state.note_chat("chat-closed", ChatPhase::Closed);
    state.note_chat("chat-live", ChatPhase::Running);
    // The agent of T1 runs; T2's exited.
    let alive = |pid: u32| pid == 4242;
    let rows = json!([
        row("terminal:T1:4242", NOW),
        row("terminal:T2:999", NOW),
        row("chat-closed", NOW),
        row("chat-live", NOW),
        row("old", NOW - FORGET_AFTER_MS),
    ]);
    let pass = state.pass(Source::Remote, Some(rows), NOW, true, &alive);
    assert_eq!(sessions(pass.show.as_ref().unwrap()), vec!["terminal:T1:4242", "chat-live"]);
    let mut told = pass.tell.clone();
    told.sort_by(|a, b| a.0.cmp(&b.0));
    assert_eq!(
        told,
        vec![
            ("chat-closed".to_owned(), Verdict::End),
            ("terminal:T2:999".to_owned(), Verdict::End)
        ]
    );
    // The sweep finds the same: nothing new to send, nobody told twice.
    let again = state.pass(Source::Remote, None, NOW + 30_000, false, &alive);
    assert_eq!(again, Pass::default());
}

#[test]
fn an_owner_that_dies_with_nothing_else_changing_goes_on_the_sweep() {
    let mut state = ReaperState::default();
    let rows = json!([row("terminal:T1:4242", NOW)]);
    let first = state.pass(Source::Own, Some(rows), NOW, true, &|_| true);
    assert_eq!(sessions(first.show.as_ref().unwrap()), vec!["terminal:T1:4242"]);
    assert!(state.any_reported());
    // The agent's process exits; the worker sends nothing.
    let sweep = state.pass(Source::Own, None, NOW + 30_000, false, &|_| false);
    assert_eq!(sweep.show, Some(json!([])));
    assert_eq!(sweep.tell, vec![("terminal:T1:4242".to_owned(), Verdict::End)]);
    // Its worker ended it: the row goes from the report, and the sweep stops.
    let ended = state.pass(Source::Own, Some(json!([])), NOW + 31_000, true, &|_| false);
    assert_eq!(ended.show, Some(json!([])));
    assert!(ended.tell.is_empty());
    assert!(!state.any_reported());
}

#[test]
fn a_chat_that_runs_again_is_listed_again_and_told_again_after_its_next_turn() {
    let mut state = ReaperState::default();
    let alive = |_: u32| true;
    state.note_chat("c", ChatPhase::Idle);
    let quiet = json!([row("c", NOW - IDLE_GRACE_MS)]);
    let pass = state.pass(Source::Own, Some(quiet), NOW, true, &alive);
    assert_eq!(pass.show, Some(json!([])));
    assert_eq!(pass.tell, vec![("c".to_owned(), Verdict::Idle)]);
    // Its next turn acts.
    state.note_chat("c", ChatPhase::Running);
    let acting =
        state.pass(Source::Own, Some(json!([row("c", NOW + 1_000)])), NOW + 1_000, true, &alive);
    assert_eq!(sessions(acting.show.as_ref().unwrap()), vec!["c"]);
    assert!(acting.tell.is_empty());
    // That turn ends and its row lingers: idled again.
    state.note_chat("c", ChatPhase::Idle);
    let later = NOW + 1_000 + IDLE_GRACE_MS;
    let pass = state.pass(Source::Own, None, later, false, &alive);
    assert_eq!(pass.show, Some(json!([])));
    assert_eq!(pass.tell, vec![("c".to_owned(), Verdict::Idle)]);
}

#[test]
fn a_closed_chat_stays_closed_until_it_runs_again() {
    let mut state = ReaperState::default();
    state.note_chat("c", ChatPhase::Closed);
    // The close's own list change reads "not running" after it.
    state.note_chat("c", ChatPhase::Idle);
    let alive = |_: u32| true;
    let pass = state.pass(Source::Remote, Some(json!([row("c", NOW)])), NOW, true, &alive);
    assert_eq!(pass.tell, vec![("c".to_owned(), Verdict::End)]);
    state.note_chat("c", ChatPhase::Running);
    let pass = state.pass(Source::Remote, Some(json!([row("c", NOW)])), NOW, true, &alive);
    assert_eq!(sessions(pass.show.as_ref().unwrap()), vec!["c"]);
}

#[test]
fn each_source_keeps_its_own_rows() {
    let mut state = ReaperState::default();
    let alive = |_: u32| true;
    state.pass(Source::Own, Some(json!([row("a", NOW)])), NOW, true, &alive);
    let remote = state.pass(Source::Remote, Some(json!([row("b", NOW)])), NOW, true, &alive);
    assert_eq!(sessions(remote.show.as_ref().unwrap()), vec!["b"]);
    let own = state.pass(Source::Own, None, NOW, true, &alive);
    assert_eq!(sessions(own.show.as_ref().unwrap()), vec!["a"]);
}

#[cfg(unix)]
#[test]
fn pid_alive_tells_a_running_process_from_an_exited_one() {
    assert!(pid_alive(std::process::id()));
    let mut child = std::process::Command::new("/usr/bin/true").spawn().expect("spawn true");
    let pid = child.id();
    child.wait().expect("wait true");
    // Reaped: the pid names no process (reuse within the test is vanishingly unlikely).
    assert!(!pid_alive(pid));
}

#[cfg(unix)]
#[test]
fn the_app_hears_only_live_sessions_and_the_status_lists_only_them() {
    let mux = Mux::new_for_test("cu-reaper-relay", crate::SurfaceOptions::default());
    mux.note_computer_use_chat("chat-closed", ChatPhase::Closed);
    let events = mux.subscribe();
    let mine = std::process::id();
    let mut exited = std::process::Command::new("/usr/bin/true").spawn().expect("spawn true");
    let gone = exited.id();
    exited.wait().expect("wait true");
    let now = now_ms();
    let rows = json!([
        row(&format!("terminal:T1:{mine}"), now),
        row(&format!("terminal:T2:{gone}"), now),
        row("chat-closed", now),
    ]);
    mux.relay_computer_use_activity(Source::Remote, json!({"sessions": rows.clone()}));
    let sent: Vec<Value> = events
        .try_iter()
        .filter_map(|event| match event {
            crate::MuxEvent::ComputerUseActivity(payload) => Some((*payload).clone()),
            _ => None,
        })
        .collect();
    assert_eq!(sent.len(), 1, "{sent:?}");
    assert_eq!(sent[0]["event"], "computer-use-activity");
    let mine_key = format!("terminal:T1:{mine}");
    assert_eq!(sessions(&sent[0]["sessions"]), vec![mine_key.as_str()]);
    // `remote-host-status` (the app's read at connect) lists the same.
    assert_eq!(sessions(&mux.listed_computer_use(&rows)), vec![mine_key.as_str()]);
}
