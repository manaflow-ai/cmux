//! A reply the Chief threads under a subagent's report line (`[a1] ...`) goes
//! into the thread of the person's message that started a1, not into an
//! error: a report is a memory line, not a conversation message. Lawrence's
//! Chief, Oct 20-26: 28 send/reply/react calls named a report line and failed
//! with "line N is not a message in the conversation", and 14 were not
//! retried at once.

use crate::common;

use std::sync::Arc;
use std::time::{Duration, Instant};

use cmux_conversation::{Op, Part, PartRef};
use common::*;
use optchat_chief::acpmux::AgentEvent;
use optchat_chief::brain::Input;
use optchat_chief::subagents::{Spawner, SubagentSettings};
use optchat_chief::tools::{Orchestrator, SendCall};
use serde_json::Value;

const REPORT: &str = "Landed the sidebar fix.";

/// A subagent's turn ends with `REPORT`; the Chief's first turn never ends by
/// itself (it is held until the test releases it), the later ones answer.
fn script() -> Script {
    let default = default_script();
    Box::new(move |turn, blocks: &[Value]| {
        let text = serde_json::to_string(blocks).unwrap_or_default();
        if text.contains("REPORT-TASK") {
            return vec![
                serde_json::json!({"dir": "mux", "kind": "turn_started", "msg": {}}),
                update(
                    "agent_message_chunk",
                    serde_json::json!({"content": {"type": "text", "text": REPORT}}),
                ),
                serde_json::json!({"dir": "mux", "kind": "turn_end", "msg": {}}),
            ];
        }
        default(turn, blocks)
    })
}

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

fn run<T: Send + 'static>(h: &mut Harness, f: impl FnOnce() -> T + Send + 'static) -> T {
    let worker = std::thread::spawn(f);
    while !worker.is_finished() {
        if let Ok(input) = h.rx.recv_timeout(Duration::from_millis(10)) {
            h.brain.step(input);
        }
    }
    worker.join().unwrap()
}

/// (parts, reply_to, thread_root) of every `message.send` the owner took.
fn sends(h: &Harness) -> Vec<(Vec<Part>, Option<PartRef>, Option<String>)> {
    h.owner
        .lock()
        .unwrap()
        .ops
        .iter()
        .filter_map(|(_, op)| match op {
            Op::MessageSend {
                parts,
                reply_to,
                thread_root,
                ..
            } => Some((parts.clone(), reply_to.clone(), thread_root.clone())),
            _ => None,
        })
        .collect()
}

fn has_text(parts: &[Part], needle: &str) -> bool {
    parts
        .iter()
        .any(|p| matches!(p, Part::Text { text, .. } if text.contains(needle)))
}

fn sub_session(h: &Harness) -> Option<String> {
    let inner = h.agents.inner.lock().unwrap();
    let k = inner
        .specs
        .iter()
        .position(|s| s.tags.contains_key("optchat.subagent"))?;
    let session = format!("s{}", k + 1);
    inner.prompt_sessions.contains(&session).then_some(session)
}

fn idle(session: &str) -> cmux_chief::acp::SessionSummary {
    serde_json::from_value(serde_json::json!({
        "sessionId": session, "name": "a1", "status": "idle", "harness": "claude",
    }))
    .unwrap()
}

/// The person asks (msg_1); the turn that answers it spawns a1; a1 reports.
/// The memory line of a1's report.
fn report_line(h: &mut Harness) -> u64 {
    h.agents.hold(true);
    h.connect();
    h.say("user_local", "fix the sidebar flicker");
    while h.agents.inner.lock().unwrap().prompts.is_empty() {
        h.poll_step();
    }
    let sp = spawner(h);
    run(h, move || {
        sp.spawn(vec!["REPORT-TASK fix the flicker".into()], None)
    })
    .expect("the spawn answers");
    h.agents.hold(false);
    h.agents.release();
    let deadline = Instant::now() + Duration::from_secs(20);
    let mut idle_sent = false;
    loop {
        // A memory line's id is its place in the log.
        if let Some(id) = h.log().iter().position(|(_, t)| t.starts_with("[a1] ")) {
            return id as u64;
        }
        assert!(Instant::now() < deadline, "no report: {:?}", h.log());
        if let Ok(input) = h.rx.recv_timeout(Duration::from_millis(20)) {
            h.brain.step(input);
            continue;
        }
        if idle_sent {
            continue;
        }
        if let Some(session) = sub_session(h) {
            idle_sent = true;
            h.brain
                .step(Input::from(AgentEvent::SessionChanged(idle(&session))));
        }
    }
}

fn wait_send(h: &mut Harness, needle: &str) -> (Vec<Part>, Option<PartRef>, Option<String>) {
    let deadline = Instant::now() + Duration::from_secs(10);
    loop {
        if let Some(s) = sends(h).into_iter().find(|(p, _, _)| has_text(p, needle)) {
            return s;
        }
        assert!(
            Instant::now() < deadline,
            "no send with {needle:?}: {:?}",
            sends(h)
        );
        if let Ok(input) = h.rx.recv_timeout(Duration::from_millis(20)) {
            h.brain.step(input);
        }
        // The agent gap holds a send right after the turn's own reply behind
        // the outbox timer; fire it as the host's run loop does.
        if h.brain.next_timer().is_some_and(|at| at <= Instant::now()) {
            h.brain.on_timer();
        }
    }
}

#[test]
fn a_send_to_a_report_line_goes_into_the_thread_of_the_message_that_started_it() {
    let mut h = Harness::new(script());
    let line = report_line(&mut h);
    let sp = spawner(&h);
    let call = SendCall {
        text: Some("a1 landed the sidebar fix.".into()),
        attachments: Vec::new(),
        reply_to: Some(line),
        long: false,
        delay_seconds: None,
    };
    let answer = run(&mut h, move || sp.send(call)).expect("a send to a report line is no error");
    // Taken: posted now, or queued behind an upload or the gap.
    assert!(
        answer.starts_with("outcome: done") || answer.starts_with("outcome: queued"),
        "{answer}"
    );
    let (_, reply_to, root) = wait_send(&mut h, "a1 landed the sidebar fix.");
    assert_eq!(reply_to.map(|r| r.message_id), Some("msg_1".to_owned()));
    assert_eq!(root.as_deref(), Some("msg_1"));
}

#[test]
fn a_reply_to_a_report_line_goes_into_the_thread_of_the_message_that_started_it() {
    let mut h = Harness::new(script());
    let line = report_line(&mut h);
    let sp = spawner(&h);
    let answer = run(&mut h, move || sp.reply(line, "a1 is done."))
        .expect("a reply to a report line is no error");
    assert!(answer.starts_with("outcome: done"), "{answer}");
    let (_, reply_to, root) = wait_send(&mut h, "a1 is done.");
    assert_eq!(reply_to.map(|r| r.message_id), Some("msg_1".to_owned()));
    assert_eq!(root.as_deref(), Some("msg_1"));
}

#[test]
fn a_send_to_a_line_with_no_message_behind_it_goes_to_the_top_level() {
    let mut h = Harness::new(default_script());
    h.connect();
    h.say("user_local", "hello");
    h.settle_posts();
    // A note: no person message and no subagent behind it.
    let line = h
        .chat
        .append(optchat_core::Kind::Note, "a note the Chief wrote")
        .unwrap();
    let sp = spawner(&h);
    let call = SendCall {
        text: Some("Top level instead.".into()),
        attachments: Vec::new(),
        reply_to: Some(line),
        long: false,
        delay_seconds: None,
    };
    let answer = run(&mut h, move || sp.send(call)).expect("a send is no error");
    assert!(answer.contains("top level"), "{answer}");
    let (_, reply_to, root) = wait_send(&mut h, "Top level instead.");
    assert_eq!(reply_to, None);
    assert_eq!(root, None);
}

#[test]
fn a_restarted_chief_can_address_the_first_of_513_saved_reports() {
    busy_report(false);
}

#[test]
fn a_refused_correction_keeps_the_first_of_513_inherited_reports() {
    busy_report(true);
}

fn busy_report(correct: bool) {
    use optchat_chief::state::{
        HostState, SpawnRecord, StateFile, SubRecord, SubStatus, UnreadResult,
    };
    let dir = tempfile::tempdir().unwrap();
    let mut state = HostState {
        conversation: Some(CONV.into()),
        logged_seq: 1,
        ..Default::default()
    };
    for group in 0..22 {
        let mut sub = SubRecord {
            id: format!("a{}", group + 1),
            status: SubStatus::Reported,
            ..Default::default()
        };
        for receipt in 0..24 {
            let n = group * 24 + receipt;
            if n > 512 {
                break;
            }
            sub.previous_results.insert(
                receipt,
                UnreadResult {
                    text: format!("Report {n} complete."),
                    answers: vec!["msg_1".into()],
                    conversation: Some(CONV.into()),
                    requires_approval: false,
                },
            );
        }
        state.spawns.insert(
            format!("batch-{group:03}"),
            SpawnRecord {
                subs: vec![sub],
                conversation: Some(CONV.into()),
                ..Default::default()
            },
        );
    }
    StateFile::new(&dir.path().join("host.json"))
        .save(&state)
        .unwrap();
    let owner = Arc::new(std::sync::Mutex::new(Owner {
        summary: Some(summary()),
        messages: vec![message(1, "user_local", "Check progress.")],
        ..Default::default()
    }));
    let default = default_script();
    let script: Script = Box::new(move |turn, blocks| {
        if correct && turn == 0 {
            // Await the refused steer. A pre-recorded turn_end makes
            // the first turn look complete before the cancel happens.
            return vec![serde_json::json!({"dir":"mux","kind":"turn_started","msg":{}})];
        }
        default(turn, blocks)
    });
    let mut config = settings(dir.path());
    config.harness = "codex-acp".into();
    config.families.insert(
        config.harness.clone(),
        optchat_chief::acpmux::Family::from_name("codex"),
    );
    config.codex_preset = Some("optchat-chief-codex-1a2b3c4d".into());
    let mut h = Harness::configured(dir, script, owner, config, Arc::new(|_: &str| {}));
    {
        let mut agent = h.agents.inner.lock().unwrap();
        agent.system_prompts = true;
        agent.catalog = Some(
            serde_json::json!({"defaultHarness":"codex-acp","harnesses":{"codex-acp":{"kind":"acp","family":"codex","argv":["/usr/bin/codex-acp"]}}}),
        );
    }
    h.agents.hold(true);
    h.connect();
    h.step_to_prompts(1);
    let lines = h.log();
    let reports: Vec<_> = lines
        .iter()
        .enumerate()
        .filter(|(_, (_, t))| t.contains("] Report "))
        .collect();
    assert_eq!(reports.len(), 513);
    let line = reports[0].0 as u64;
    if correct {
        let deadline = Instant::now() + Duration::from_secs(12);
        let tick = |h: &mut Harness| {
            assert!(Instant::now() < deadline, "no replacement turn");
            if let Ok(input) = h.rx.recv_timeout(Duration::from_millis(20)) {
                h.brain.step(input);
            }
            if h.brain.next_timer().is_some_and(|t| t <= Instant::now()) {
                h.brain.on_timer();
            }
        };
        while h
            .brain
            .state()
            .turn
            .as_ref()
            .and_then(|t| t.session_id.as_ref())
            .is_none()
        {
            tick(&mut h);
        }
        {
            let mut agent = h.agents.inner.lock().unwrap();
            agent.steering = true;
            agent.steer_refused = true;
        }
        h.say(
            "user_local",
            "Give me the first result in its original thread.",
        );
        while h.agents.inner.lock().unwrap().prompts.len() < 2 {
            tick(&mut h);
        }
        assert_eq!(h.agents.inner.lock().unwrap().cancels.len(), 1);
        let replacement = h.brain.state().turn.as_ref().unwrap();
        assert!(replacement.answers.iter().any(|id| id == "msg_1"));
    }
    let sp = spawner(&h);
    let result = run(&mut h, move || {
        sp.reply(line, "The earliest task finished.")
    });
    h.agents.hold(false);
    h.agents.release();
    result.expect("the oldest live report still has a route");
    let (_, parent, root) = wait_send(&mut h, "The earliest task finished.");
    assert_eq!(parent.map(|p| p.message_id).as_deref(), Some("msg_1"));
    assert_eq!(root.as_deref(), Some("msg_1"));
}
