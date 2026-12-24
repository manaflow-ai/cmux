//! A subagent's first prompt (its view and task, "the brief") counts as given only once its
//! session shows it. Seen live on 2026-12-13: two subagents were spawned on a busy machine; their
//! session/prompt never reached acpmux (no `user_message` in either session's events), the
//! host's acpmux link closed minutes later, and the prompt's lost answer was dropped. The brain
//! had already marked the brief sent when the request left (`SubagentPrompted`), so the idle
//! check later settled both as done with "(idle: its session went idle with no new reply since
//! its last report)": two empty chats, no work, no error.

use crate::common;

use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use common::*;
use optchat_chief::acpmux::AgentEvent;
use optchat_chief::brain::Input;
use optchat_chief::state::SubStatus;
use optchat_chief::subagents::{Spawner, SubagentSettings};
use optchat_chief::tools::Orchestrator;
use serde_json::{Value, json};

const TASK: &str = "Fix the slash branch bug in repo_edit and report the PR.";
const MIN: u64 = 60 * 1000;

fn spawner(h: &Harness) -> Arc<Spawner> {
    Arc::new(Spawner::new(
        h.chat.clone(),
        h.agents.clone(),
        SubagentSettings {
            harness: "claude".into(),
            policy: "approve-all".into(),
            model: None,
            effort: None,
            preset: Some("optchat-sub-h0me".into()),
            cwd: h.dir.path().join("subagent"),
            prefix: "optchat-sub-h0me".into(),
            parent: optchat_chief::brain::PARENT.into(),
            claude_md: None,
        },
        h.tx.clone(),
        Arc::new(|_: &str| {}),
    ))
}

fn drain(h: &mut Harness) {
    while let Ok(input) = h.rx.recv_timeout(Duration::from_millis(150)) {
        h.brain.step(input);
    }
}

fn spawn(h: &mut Harness) -> String {
    let sp = spawner(h);
    let worker = std::thread::spawn(move || sp.spawn(vec![TASK.to_owned()], None));
    while !worker.is_finished() {
        if let Ok(input) = h.rx.recv_timeout(Duration::from_millis(10)) {
            h.brain.step(input);
        }
    }
    drain(h);
    worker.join().unwrap().unwrap();
    let inner = h.agents.inner.lock().unwrap();
    let k = inner
        .specs
        .iter()
        .position(|s| s.tags.contains_key("optchat.subagent"))
        .expect("a subagent session");
    format!("s{}", k + 1)
}

fn session(id: &str, status: &str) -> cmux_chief::acp::SessionSummary {
    serde_json::from_value(json!({
        "sessionId": id, "name": "a1", "status": status, "harness": "claude",
    }))
    .unwrap()
}

fn changed(h: &mut Harness, id: &str, status: &str) {
    h.brain
        .step(Input::from(AgentEvent::SessionChanged(session(id, status))));
    drain(h);
}

/// The first prompt with the task leaves no trace in the session (acpmux never took it); every
/// later one runs: the task turn says it is on it and ends.
fn first_brief_lost() -> Script {
    let lost = Arc::new(AtomicBool::new(false));
    Box::new(move |turn, blocks: &[Value]| {
        let text: String = blocks.iter().filter_map(|b| b["text"].as_str()).collect();
        if text.contains(TASK) && !text.contains("[a1]") {
            if !lost.swap(true, Ordering::SeqCst) {
                return vec![];
            }
            return vec![
                json!({"dir": "mux", "kind": "turn_started", "msg": {}}),
                // A done report with its range and proof: a bare "Fixed it" gets the host's
                // proof follow-up (`sub_watch::unproven`), whose next
                // turn replaces this report, and both tests here failed on the base.
                update(
                    "agent_message_chunk",
                    json!({"content": {"type": "text", "text": "Fixed it: the PR is up, a1b2c3d..e4f5a6b, cargo test passed."}}),
                ),
                json!({"dir": "mux", "kind": "turn_end", "msg": {"stopReason": "end_turn"}}),
            ];
        }
        default_script()(turn, blocks)
    })
}

/// The prompts the subagent's session got that carry its task.
fn briefs(h: &Harness, sid: &str) -> usize {
    let inner = h.agents.inner.lock().unwrap();
    inner
        .prompts
        .iter()
        .zip(&inner.prompt_sessions)
        .filter(|(blocks, s)| {
            s.as_str() == sid
                && blocks
                    .iter()
                    .any(|b| b["text"].as_str().is_some_and(|t| t.contains(TASK)))
        })
        .count()
}

fn idle_settled(h: &Harness) -> bool {
    let state = h.brain.state();
    state.sub("a1").is_some_and(|(_, s)| {
        s.report
            .as_deref()
            .is_some_and(|r| r.contains("went idle with no new reply"))
    })
}

fn clock(h: &mut Harness) -> Arc<Mutex<u64>> {
    let now = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap()
        .as_millis() as u64;
    let clock = Arc::new(Mutex::new(now));
    let c = clock.clone();
    h.brain.set_clock(Arc::new(move || *c.lock().unwrap()));
    clock
}

/// a101's path: the prompt's acpmux link drops before the session ever shows the brief. The
/// lost answer is read: the session has no sign of it, so the brief goes again, and the subagent
/// does its task instead of settling idle.
#[test]
fn a_brief_whose_link_dropped_before_it_landed_is_sent_again() {
    let mut h = Harness::new(first_brief_lost());
    h.connect();
    let clock = clock(&mut h);
    h.agents.inner.lock().unwrap().lose = true;
    let sid = spawn(&mut h);
    drain(&mut h);
    changed(&mut h, &sid, "idle");
    for _ in 0..3 {
        *clock.lock().unwrap() += 11 * MIN;
        h.brain.step(Input::SubTick);
        drain(&mut h);
    }
    assert!(!idle_settled(&h), "settled with no brief: {:?}", h.log());
    assert_eq!(
        briefs(&h, &sid),
        2,
        "the brief went again, once: {:?}",
        h.log()
    );
    changed(&mut h, &sid, "idle");
    let state = h.brain.state();
    let (_, sub) = state.sub("a1").unwrap();
    assert!(
        sub.report
            .as_deref()
            .unwrap_or(&sub.last_report)
            .contains("the PR is up"),
        "its report is its task's: {sub:?}"
    );
}

/// The restart path: the host that sent the brief is gone, so no answer (lost or not) comes for
/// it. The watch finds the session idle; with no sign the brief landed it sends it again rather
/// than settle a subagent that never had its task.
#[test]
fn a_brief_that_never_landed_is_not_settled_idle() {
    let mut h = Harness::new(first_brief_lost());
    h.connect();
    let clock = clock(&mut h);
    h.agents.inner.lock().unwrap().answer_never = true;
    let sid = spawn(&mut h);
    h.agents
        .inner
        .lock()
        .unwrap()
        .session_status
        .insert(sid.clone(), "idle".into());
    changed(&mut h, &sid, "idle");
    *clock.lock().unwrap() += 11 * MIN;
    h.brain.step(Input::SubTick);
    drain(&mut h);
    assert!(!idle_settled(&h), "settled with no brief: {:?}", h.log());
    assert_eq!(briefs(&h, &sid), 2, "the brief went again: {:?}", h.log());
    changed(&mut h, &sid, "idle");
    let state = h.brain.state();
    let (_, sub) = state.sub("a1").unwrap();
    assert_ne!(sub.status, SubStatus::Running, "it reported: {sub:?}");
    assert!(
        sub.report
            .as_deref()
            .unwrap_or(&sub.last_report)
            .contains("the PR is up"),
        "its report is its task's: {sub:?}"
    );
}

/// A brief that never lands after every resend is not called idle: the Chief hears it never
/// started, so it can spawn again instead of reading a report of nothing. That report is final:
/// auto-resume would only send a bare "continue" to a session that never had its task.
#[test]
fn a_brief_that_never_lands_ends_as_not_started() {
    let mut h = Harness::new(Box::new(|turn, blocks: &[Value]| {
        let text: String = blocks.iter().filter_map(|b| b["text"].as_str()).collect();
        if text.contains(TASK) && !text.contains("[a1]") {
            return vec![];
        }
        default_script()(turn, blocks)
    }));
    h.connect();
    let clock = clock(&mut h);
    h.agents.inner.lock().unwrap().lose_always = true;
    let sid = spawn(&mut h);
    changed(&mut h, &sid, "idle");
    for _ in 0..12 {
        *clock.lock().unwrap() += 11 * MIN;
        h.brain.step(Input::SubTick);
        drain(&mut h);
    }
    h.agents.inner.lock().unwrap().lose_always = false;
    assert!(!idle_settled(&h), "settled with no brief: {:?}", h.log());
    let state = h.brain.state();
    let (_, sub) = state.sub("a1").unwrap();
    assert!(
        sub.report
            .as_deref()
            .unwrap_or(&sub.last_report)
            .starts_with("(not started: its task never reached its session"),
        "{sub:?}"
    );
}
