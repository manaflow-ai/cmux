//! A turn that says nothing but closes open work posts a done marker
//! (brain/turns.rs). The marker is no reply in a thread: the daemon counts
//! every message of a thread as a reply, so a threaded marker gave the
//! person's message a reply that opened to nothing (cmux#23810).

mod common;

use cmux_conversation::{Op, Part, PartRef, WorkStatus};
use common::*;
use optchat_chief::state::{HostState, StateFile};
use serde_json::json;

/// A turn that ends without a word.
fn silent() -> Script {
    Box::new(|_, _| {
        vec![
            json!({"dir": "mux", "kind": "turn_started", "msg": {}}),
            json!({"dir": "mux", "kind": "turn_end", "msg": {}}),
        ]
    })
}

/// The done markers the owner took: (answers, thread_root, reply_to).
fn markers(h: &Harness) -> Vec<(Vec<String>, Option<String>, Option<PartRef>)> {
    h.owner
        .lock()
        .unwrap()
        .ops
        .iter()
        .filter_map(|(_, op)| match op {
            Op::MessageSend {
                parts,
                answers,
                thread_root,
                reply_to,
                ..
            } if matches!(
                parts.as_slice(),
                [Part::Work {
                    status: WorkStatus::Done,
                    preview: None,
                    ..
                }]
            ) =>
            {
                Some((answers.clone(), thread_root.clone(), reply_to.clone()))
            }
            _ => None,
        })
        .collect()
}

#[test]
fn a_done_marker_closes_its_message_outside_that_messages_thread() {
    // The work the turn answers is open (a subagent was at work for it).
    let dir = tempfile::tempdir().unwrap();
    StateFile::new(&dir.path().join("host.json"))
        .save(&HostState {
            open_answers: vec!["msg_1".into()],
            ..Default::default()
        })
        .unwrap();
    let owner = std::sync::Arc::new(std::sync::Mutex::new(Owner {
        summary: Some(summary()),
        ..Owner::default()
    }));
    let mut h = Harness::in_dir(dir, silent(), owner);
    // A reply would go into msg_1's thread.
    h.brain
        .set_setting("replies.thread", "always")
        .expect("replies.thread is a setting");
    h.connect();
    h.say("user_local", "how did it go?");
    h.settle_posts();
    let markers = markers(&h);
    assert_eq!(markers.len(), 1, "one done marker: {markers:?}");
    let (answers, thread_root, reply_to) = &markers[0];
    assert_eq!(answers, &vec!["msg_1".to_owned()], "it closes msg_1");
    assert_eq!(thread_root, &None, "no reply in msg_1's thread");
    assert_eq!(reply_to, &None, "it quotes nothing");
}

fn no_reply() -> Script {
    Box::new(|_, _| {
        vec![
            json!({"dir": "mux", "kind": "turn_started", "msg": {}}),
            update(
                "agent_message_chunk",
                json!({"content": {"type": "text", "text": "NO_REPLY"}}),
            ),
            json!({"dir": "mux", "kind": "turn_end", "msg": {}}),
        ]
    })
}

fn report(h: &mut Harness, key: &str) -> String {
    let mut owner = h.owner.lock().unwrap();
    let seq = owner.messages.len() as u64 + 1;
    let mut m = message(
        seq,
        "user_local",
        "[inbox] New messages from other agents in 1 thread.\n- 1 new in Build from Basil: finished (thread topic:Build)",
    );
    m.client_msg_id = key.into();
    owner.messages.push(m.clone());
    drop(owner);
    let id = m.id.clone();
    h.brain.step(optchat_chief::brain::Input::from(
        optchat_chief::daemon::DaemonEvent::Changed {
            conversation: CONV.into(),
            change: cmux_conversation::Change::Message { message: m },
        },
    ));
    id
}

#[test]
fn each_silent_relay_finishes_its_own_waiter_without_speaking_for_the_owner() {
    for script in [no_reply(), silent()] {
        let mut h = Harness::new(script);
        h.connect();
        let mut expected = vec![];
        for key in ["agent~Basil~fyi~~x", "cli-1234567890abcdef1234567890abcdef"] {
            let id = report(&mut h, key);
            h.settle_posts();
            expected.push((vec![id], None, None));
            assert_eq!(markers(&h), expected);
            assert!(h.owner.lock().unwrap().sends().is_empty());
            assert!(h.brain.state().relay_waiters.is_empty());
            assert!(h.brain.state().open_answers.is_empty());
            assert!(h.brain.state().awaiting.is_empty());
        }
        assert_eq!(h.agents.inner.lock().unwrap().prompts.len(), 2);
    }
}

#[test]
fn visible_reply_to_a_relay_needs_no_second_completion() {
    let mut h = Harness::new(default_script());
    h.connect();
    let id = report(&mut h, "agent~Basil~question~~y");
    h.settle_posts();
    assert!(markers(&h).is_empty());
    assert!(h.brain.state().relay_waiters.is_empty());
    assert!(h.brain.state().open_answers.is_empty());
    assert!(h.owner.lock().unwrap().ops.iter().any(|(_, op)|
        matches!(op, Op::MessageSend { answers, .. } if answers == std::slice::from_ref(&id))));
}

#[test]
fn a_silent_side_relay_closes_only_the_matching_conversation() {
    let mut h = Harness::new(no_reply());
    h.connect();
    let side = "conv_side";
    h.add_side(side, "user_local");
    let m = h.post_side(side, "user_local", "Fyi, the build finished");
    h.owner
        .lock()
        .unwrap()
        .stores
        .get_mut(side)
        .unwrap()
        .messages[0]
        .client_msg_id = "agent~Basil~result~~y".into();
    h.wake(&[(side, m.seq)]);
    h.settle_posts();
    assert!(markers(&h).is_empty());
    let owner = h.owner.lock().unwrap();
    assert!(owner.stores[side].ops.iter().any(|(_, op)|
        matches!(op, Op::MessageSend { answers, parts, .. } if answers == std::slice::from_ref(&m.id)
        && matches!(parts.as_slice(), [Part::Work { status: WorkStatus::Done, preview: None, .. }]))));
}

fn hold_report(h: &mut Harness) -> String {
    h.agents.inner.lock().unwrap().steering = true;
    h.agents.hold(true);
    h.connect();
    let id = report(h, "agent~Basil~fyi~~held");
    h.step_to_prompts(1);
    while h
        .brain
        .state()
        .turn
        .as_ref()
        .and_then(|t| t.session_id.as_ref())
        .is_none()
    {
        h.poll_step();
    }
    assert_eq!(
        h.brain.state().relay_waiters,
        [(id.clone(), CONV.to_owned())].into()
    );
    id
}

#[test]
fn mixed_silence_acknowledges_only_the_relay_and_keeps_the_owner_watchdog() {
    let mut h = Harness::new(no_reply());
    let id = hold_report(&mut h);
    let person = h.say("user_local", "Tell me why the build failed");
    h.agents.wait_steers(1);
    while !h
        .brain
        .state()
        .turn
        .as_ref()
        .unwrap()
        .answers
        .contains(&person.id)
    {
        h.poll_step();
    }
    h.agents.hold(false);
    h.settle();
    assert_eq!(markers(&h), vec![(vec![id], None, None)]);
    assert!(h.brain.state().relay_waiters.is_empty());
    let owed = h.brain.awaiting_replies();
    assert!(owed.iter().any(|a| a.id == person.id && a.due_ms.is_some()));
}

#[test]
fn stopping_a_relay_never_creates_a_later_synthetic_owner_reply() {
    let mut h = Harness::new(no_reply());
    hold_report(&mut h);
    let (reply, answer) = std::sync::mpsc::channel();
    h.brain.step(optchat_chief::brain::Input::Stop { reply });
    assert_eq!(answer.try_recv().unwrap()["stopped"], true);
    h.agents.hold(false);
    h.settle_posts();
    assert!(h.brain.state().relay_waiters.is_empty());
    assert!(h.brain.awaiting_replies().is_empty());
    assert!(h.owner.lock().unwrap().sends().is_empty());
}

#[test]
fn a_reaction_to_one_report_does_not_strand_its_transport_waiter() {
    use optchat_chief::brain::Input;
    let mut h = Harness::new(no_reply());
    let a = hold_report(&mut h);
    let b = report(&mut h, "agent~Fern~fyi~~another");
    h.agents.wait_steers(1);
    while !h.brain.state().relay_waiters.contains_key(&b) {
        h.poll_step();
    }
    let line = h.chat.logged_id(&format!("{CONV}#1")).unwrap();
    let (tx, rx) = std::sync::mpsc::channel();
    h.brain.step(Input::React {
        id: line,
        reaction: "ack".into(),
        reply: tx,
    });
    rx.try_recv()
        .unwrap()
        .expect("acknowledges the first message");
    h.agents.hold(false);
    h.settle_posts();
    assert_eq!(markers(&h), vec![(vec![a, b], None, None)]);
    assert!(h.brain.state().relay_waiters.is_empty());
}

#[test]
fn an_upstream_retry_then_silence_closes_the_original_relay() {
    use std::time::{Duration, Instant};
    let quiet = no_reply();
    let mut h = Harness::new(Box::new(move |n, blocks| {
        if n == 0 {
            vec![
                json!({"dir":"mux","kind":"turn_started","msg":{}}),
                update(
                    "agent_message_chunk",
                    json!({"content":{"type":"text","text":"Checking."}}),
                ),
            ]
        } else {
            quiet(n, blocks)
        }
    }));
    h.brain
        .set_upstream_resume_backoff(vec![Duration::from_millis(10)]);
    h.agents.inner.lock().unwrap().answer_error =
        Some("API Error: 502 upstream request failed. This is a server-side issue".into());
    h.connect();
    let id = report(&mut h, "agent~Basil~fyi~~retry");
    let deadline = Instant::now() + Duration::from_secs(10);
    loop {
        assert!(Instant::now() < deadline);
        if let Ok(input) = h.rx.recv_timeout(Duration::from_millis(20)) {
            h.brain.step(input);
        } else if let Some(at) = h.brain.next_timer() {
            if at <= Instant::now() {
                h.brain.on_timer();
            }
        } else if h.brain.is_idle() {
            break;
        }
    }
    assert_eq!(h.agents.inner.lock().unwrap().prompts.len(), 2);
    assert_eq!(markers(&h), vec![(vec![id], None, None)]);
    assert!(h.brain.state().relay_waiters.is_empty());
}

#[test]
fn restart_between_two_receipts_completes_only_the_confirmed_reports() {
    use optchat_chief::{
        acpmux::Family,
        brain::{Brain, Input},
    };
    let dir = tempfile::tempdir().unwrap();
    let mut config = settings(dir.path());
    config.harness = "opencode".into();
    config.families.insert("opencode".into(), Family::Other);
    config.other_preset = Some("optchat-chief-other-1a2b3c4d".into());
    let owner = std::sync::Arc::new(std::sync::Mutex::new(Owner {
        summary: Some(summary()),
        ..Default::default()
    }));
    let mut h = Harness::configured(dir, no_reply(), owner, config, std::sync::Arc::new(|_| {}));
    {
        let mut inner = h.agents.inner.lock().unwrap();
        inner.steer_at_end = true;
        inner.system_prompts = true;
        inner.catalog = Some(json!({"defaultHarness":"opencode","harnesses":{
            "opencode":{"kind":"acp","family":"other","argv":["/usr/bin/opencode"]}
        }}));
    }
    let initial = hold_report(&mut h);
    let missing = report(&mut h, "agent~Ash~fyi~~missing");
    let later = report(&mut h, "agent~Elm~fyi~~confirmed");
    h.agents.wait_steers(2);
    h.brain.step(Input::Steered {
        id: 2,
        result: Ok(()),
    });
    let (tx, rx) = std::sync::mpsc::channel();
    let peer = FakeAgents::new(no_reply());
    let restored = Brain::new(
        h.chat.clone(),
        peer.clone(),
        settings(h.dir.path()),
        StateFile::new(&h.dir.path().join("host.json")),
        tx.clone(),
        std::sync::Arc::new(|_| {}),
    );
    h.agents.hold(false);
    h.agents = peer;
    h.brain = restored;
    h.tx = tx;
    h.rx = rx;
    let state = h.brain.state();
    assert_eq!(
        state.relay_waiters,
        [
            (initial.clone(), CONV.to_owned()),
            (later.clone(), CONV.to_owned())
        ]
        .into()
    );
    assert_eq!(state.resumes[0].answers, [initial.clone(), later.clone()]);
    assert!(state.outbox.iter().any(|entry|matches!(&entry.op, Op::MessageSend{answers,..} if answers==std::slice::from_ref(&missing))));
    h.connect();
    h.settle_posts();
    assert!(h.brain.state().relay_waiters.is_empty());
    let done = markers(&h);
    assert_eq!(done.len(), 1);
    assert_eq!(done[0].0.len(), 2);
    assert!(done[0].0.contains(&initial) && done[0].0.contains(&later));
}

#[test]
fn restart_keeps_a_finished_assignment_and_silent_relay_in_the_originating_chat() {
    side_restart(RestartCase::PendingResume);
}

#[test]
fn restart_sends_the_last_pending_child_completion_back_to_the_side_chat() {
    side_restart(RestartCase::AlreadyAnnounced);
}

#[test]
fn a_logged_wait_update_cannot_change_the_final_childs_conversation() {
    side_restart(RestartCase::WaitLogged);
}

#[test]
fn a_saved_side_report_cannot_consume_home_corrections_owed_after_restart() {
    side_restart(RestartCase::HomeRelayOwed);
}

#[test]
fn a_saved_side_report_cannot_close_an_unrelated_legacy_home_answer() {
    side_restart(RestartCase::HomeOwnerOwed);
}

#[test]
fn replaying_a_saved_wait_cannot_consume_a_later_done_report() {
    side_restart(RestartCase::StaleWait);
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum RestartCase {
    PendingResume,
    AlreadyAnnounced,
    WaitLogged,
    HomeRelayOwed,
    HomeOwnerOwed,
    StaleWait,
}

fn side_restart(case: RestartCase) {
    use self::RestartCase::*;
    use optchat_chief::state::{Resume, SpawnRecord, SubRecord, SubStatus};
    let dir = tempfile::tempdir().unwrap();
    let side = "conv_side";
    let id = "side_msg_one";
    let answers = vec![id.to_owned()];
    let run = "turn:optchat:assignment";
    let mut saved = HostState {
        conversation: Some(CONV.to_owned()),
        relay_waiters: [(id.to_owned(), side.to_owned())].into(),
        resumes: vec![Resume {
            conversation: Some(side.to_owned()),
            answers: answers.clone(),
            requires_approval: true,
            messages: vec!["completion owed".into()],
            ..Default::default()
        }],
        ..Default::default()
    };
    if case != PendingResume {
        // The previous answer already announced this child as pending.
        // Also cover upgrades that only have an assignment route.
        saved.resumes.clear();
        saved.relay_waiters.clear();
        saved.open_answers.clone_from(&answers);
    }
    saved.spawns.insert(
        "batch".into(),
        SpawnRecord {
            conversation: Some(side.into()),
            answers: answers.clone(),
            turn: Some(run.into()),
            subs: vec![SubRecord {
                id: "a1".into(),
                status: SubStatus::Done,
                answers: answers.clone(),
                report: Some("side-only result".into()),
                report_run: Some((side.into(), run.into())),
                ..Default::default()
            }],
            ..Default::default()
        },
    );
    if matches!(case, WaitLogged | StaleWait) {
        let sub = saved.sub_mut("a1").unwrap();
        sub.waiting_ms = 20;
        sub.floor = 42;
        sub.stopped = true;
        sub.report = Some("still waiting".into());
        // A side-chat turn logs the quiet report while work continues.
        saved.spawn_logged(&optchat_chief::state::SpawnRef {
            spawn: "batch".into(),
            subs: vec![("a1".into(), 42)],
            requires_approval: true,
            quiet: true,
        });
        let sub = saved.sub_mut("a1").unwrap();
        assert!(
            sub.waiting() && sub.stopped,
            "keep the missing-wake check armed"
        );
        // Its existing assignment resumes on a notice. The host exits
        // after persisting the final result, before it can deliver.
        sub.status = SubStatus::Done;
        sub.waiting_ms = 0;
        sub.stopped = false;
        sub.report = Some("completed side assignment".into());
        sub.floor = 48;
        if case == StaleWait {
            saved.turn = Some(optchat_chief::state::PendingTurn {
                key: "turn:optchat:wait".into(),
                conversation: Some(side.to_owned()),
                items: vec![optchat_chief::state::Item {
                    spawn: Some(optchat_chief::state::SpawnRef {
                        spawn: "batch".into(),
                        subs: vec![("a1".into(), 42)],
                        requires_approval: true,
                        quiet: true,
                    }),
                    ..Default::default()
                }],
                answers: answers.clone(),
                ..Default::default()
            });
        }
    }
    if matches!(case, HomeRelayOwed | HomeOwnerOwed) {
        saved.carry_answers.push("home_owed".into());
        if case == HomeOwnerOwed {
            saved.open_answers.push("home_owed".into());
        } else {
            saved.relay_waiters.insert("home_owed".into(), CONV.into());
        }
    }
    StateFile::new(&dir.path().join("host.json"))
        .save(&saved)
        .unwrap();
    let owner = std::sync::Arc::new(std::sync::Mutex::new(Owner {
        summary: Some(summary()),
        ..Default::default()
    }));
    let mut h = Harness::in_dir(dir, no_reply(), owner);
    h.add_side(side, "user_local");
    h.connect();
    h.settle_posts();
    assert!(
        markers(&h).is_empty(),
        "a side report cannot acknowledge Home"
    );
    if case == StaleWait {
        let prompts = serde_json::to_string(&h.agents.inner.lock().unwrap().prompts).unwrap();
        assert!(
            prompts.contains("completed side assignment"),
            "the actual final report must reach the model"
        );
    }
    if matches!(case, HomeRelayOwed | HomeOwnerOwed) {
        assert_eq!(h.brain.state().carry_answers, ["home_owed"]);
        let second = report(&mut h, "agent~Basil~result~~more");
        h.settle_posts();
        assert_eq!(
            markers(&h),
            [(vec!["home_owed".to_owned(), second], None, None)]
        );
        assert!(h.brain.state().carry_answers.is_empty());
    }
    let owner = h.owner.lock().unwrap();
    let count = owner.stores[side]
        .ops
        .iter()
        .filter(|(_, op)| {
            matches!(op, Op::MessageSend { answers:ids, parts, .. } if ids==&answers
          && matches!(parts.as_slice(), [Part::Work {status:WorkStatus::Done,preview:None,..}]))
        })
        .count();
    assert_eq!(count, 1);
    assert!(h.brain.state().open_answers.is_empty());
    assert!(h.brain.state().relay_waiters.is_empty());
}

#[test]
fn empty_child_turn_preserves_the_queued_report_receipt() {
    use optchat_chief::acpmux::AgentEvent;
    use optchat_chief::brain::Input;
    use optchat_chief::state::{SpawnRecord, SpawnRef, SubRecord, SubStatus};
    let dir = tempfile::tempdir().unwrap();
    let mut saved = HostState::default();
    let route = Some(("conv_side".to_owned(), "run".to_owned()));
    saved.spawns.insert(
        "batch".into(),
        SpawnRecord {
            subs: vec![SubRecord {
                id: "a1".into(),
                status: SubStatus::Done,
                session_id: Some("child".into()),
                report: Some("waiting to be heard".into()),
                report_run: route.clone(),
                ..Default::default()
            }],
            ..Default::default()
        },
    );
    let file = StateFile::new(&dir.path().join("host.json"));
    file.save(&saved).unwrap();
    let receipt = SpawnRef {
        spawn: "batch".into(),
        subs: vec![("a1".into(), 0)],
        requires_approval: true,
        quiet: false,
    };
    let mut h = Harness::in_dir(dir, no_reply(), Default::default());
    // The result is in-flight. Before the read receipt, a later empty
    // child turn advances the journal and the host writes its state.
    h.agents.append_events(
        "child",
        vec![
            json!({"dir":"mux","kind":"turn_started","msg":{}}),
            json!({"dir":"mux","kind":"turn_end","msg":{"stopReason":"end_turn"}}),
        ],
    );
    for status in ["running", "idle"] {
        let session = serde_json::from_value(
            json!({"sessionId":"child","harness":"claude","status":status,"name":"a1"}),
        )
        .unwrap();
        h.brain
            .step(Input::from(AgentEvent::SessionChanged(session)));
        if status == "running" {
            // In the opposite order the receipt must consume just the
            // pending words without ending the child's new run.
            let mut early = h.brain.state().clone();
            early.spawn_logged(&receipt);
            let sub = early.sub("a1").unwrap().1;
            assert_eq!(sub.status, SubStatus::Running);
            assert!(
                sub.report_run.is_none(),
                "new standalone run inherited a route"
            );
            assert!(sub.report.is_none(), "still queued after being logged");
            assert!(sub.previous_results.is_empty());
        }
    }
    let mut recovered = file.attach(h.chat.clone()).load();
    let before = recovered.sub("a1").unwrap().1;
    // The empty follow-up retired its own run. Its earlier result is
    // still attached to the exact original receipt, never the new cursor.
    assert_eq!(before.status, SubStatus::Reported);
    assert!(before.report.is_none() && before.report_run.is_none());
    assert_eq!(before.previous_results.len(), 1);
    let saved = &before.previous_results[&0];
    assert_eq!(saved.text, "waiting to be heard");
    assert_eq!(saved.conversation, route.map(|(chat, _)| chat));
    let cursor = before.floor;
    assert!(cursor > 0);
    recovered.spawn_logged(&receipt);
    let after = recovered.sub("a1").unwrap().1;
    assert_eq!(after.status, SubStatus::Reported);
    assert!(after.report.is_none() && after.report_run.is_none());
    assert_eq!(after.floor, cursor);
    assert!(after.previous_results.is_empty());
}

#[test]
fn standalone_child_activity_cannot_keep_a_consumed_side_assignment_open() {
    use optchat_chief::acpmux::AgentEvent;
    use optchat_chief::brain::Input;
    use optchat_chief::state::SubStatus;
    let (mut h, side, answers) = pending_assignment();
    let session = |status: &str| {
        serde_json::from_value(
            json!({"sessionId":"child","status":status,"name":"a1","harness":"claude"}),
        )
        .unwrap()
    };
    // A new standalone run starts between queuing and logging the saved
    // final result. It has no new assignment from Chief.
    h.brain
        .step(Input::from(AgentEvent::SessionChanged(session("running"))));
    h.brain
        .step(Input::from(AgentEvent::Up(vec![session("running")])));
    h.connect_home();
    h.settle_posts();
    let sub = h.brain.state().sub("a1").unwrap().1;
    assert_eq!(sub.status, SubStatus::Running);
    assert!(sub.report.is_none());
    h.agents.append_events(
        "child",
        vec![
            json!({"dir":"mux","kind":"turn_started","msg":{}}),
            json!({"dir":"mux","kind":"turn_end","msg":{"stopReason":"end_turn"}}),
        ],
    );
    h.brain
        .step(Input::from(AgentEvent::SessionChanged(session("idle"))));
    h.settle_posts();
    let file = StateFile::new(&h.dir.path().join("host.json")).attach(h.chat.clone());
    let state = file.load();
    let sub = state.sub("a1").unwrap().1;
    assert_eq!(sub.status, SubStatus::Reported);
    assert!(
        sub.report_run.is_none(),
        "a later standalone result could leak to the old channel"
    );
    assert!(state.open_answers.is_empty() && state.relay_waiters.is_empty());
    let completions = |h: &Harness| {
        h.owner.lock().unwrap().stores[side]
            .ops
            .iter()
            .filter(|(_, op)| {
                matches!(op, Op::MessageSend { answers: ids, answers_pending, .. }
                if ids == &answers && answers_pending.is_empty())
            })
            .count()
    };
    assert_eq!(completions(&h), 1);
    assert!(markers(&h).is_empty());
    // After restart, a later run with no new assignment has no route
    // back to the previous channel.
    drop(file);
    let mut h = restart_child_harness(h);
    h.connect();
    let sent = h.owner.lock().unwrap().stores[side].ops.len();
    h.brain.step(Input::SubagentFailed {
        id: "a1".into(),
        error: "unrelated standalone".into(),
    });
    h.settle_posts();
    assert_eq!(h.owner.lock().unwrap().stores[side].ops.len(), sent);
    assert_eq!(completions(&h), 1);
}

fn pending_assignment() -> (Harness, &'static str, Vec<String>) {
    assignment(false, false)
}

fn assignment(running: bool, paused: bool) -> (Harness, &'static str, Vec<String>) {
    assignment_in(running, paused, "conv_side", tempfile::tempdir().unwrap())
}

fn assignment_in(
    running: bool,
    paused: bool,
    side: &'static str,
    dir: tempfile::TempDir,
) -> (Harness, &'static str, Vec<String>) {
    use optchat_chief::state::{SpawnRecord, SubRecord, SubStatus};
    let id = "side-assignment".to_owned();
    let answers = vec![id.clone()];
    let mut saved = HostState {
        conversation: Some(CONV.to_owned()),
        open_answers: answers.clone(),
        relay_waiters: [(id.clone(), side.to_owned())].into(),
        ..Default::default()
    };
    if side != CONV {
        saved.note_side_thread(side, &id, "side-original-root");
    }
    saved.spawns.insert(
        "batch".into(),
        SpawnRecord {
            conversation: Some(side.into()),
            turn: Some("side-run".to_owned()),
            answers: answers.clone(),
            subs: vec![SubRecord {
                id: "a1".into(),
                status: if running {
                    SubStatus::Running
                } else {
                    SubStatus::Done
                },
                paused,
                session_id: Some("child".into()),
                answers: answers.clone(),
                report: (!running).then(|| "result owed to side".into()),
                report_run: Some((side.into(), "side-run".into())),
                ..Default::default()
            }],
            ..Default::default()
        },
    );
    StateFile::new(&dir.path().join("host.json"))
        .save(&saved)
        .unwrap();
    let owner = std::sync::Arc::new(std::sync::Mutex::new(Owner {
        summary: Some(summary()),
        ..Default::default()
    }));
    let script: Script = if running {
        // A human request expects an actual reply. The relay on the
        // side is the only recipient eligible for a silent marker.
        Box::new(|turn, blocks| {
            let prompt = serde_json::to_string(blocks).unwrap();
            if prompt.contains("second answer only in Home") {
                vec![
                    json!({"dir":"mux","kind":"turn_started","msg":{}}),
                    update(
                        "agent_message_chunk",
                        json!({"content":{"type":"text","text":"Completed the Home followup."}}),
                    ),
                    json!({"dir":"mux","kind":"turn_end","msg":{}}),
                ]
            } else {
                no_reply()(turn, blocks)
            }
        })
    } else {
        no_reply()
    };
    let h = Harness::in_dir(dir, script, owner);
    if side != CONV {
        h.add_side(side, "user_local");
    }
    (h, side, answers)
}

fn restart_child_harness(h: Harness) -> Harness {
    restart_with(h, no_reply())
}

fn restart_with(mut h: Harness, script: Script) -> Harness {
    let owner = h.owner.clone();
    let dir = std::mem::replace(&mut h.dir, tempfile::tempdir().unwrap());
    let chat = h.chat.clone();
    drop(h);
    // Turn workers can briefly retain the chat after the post reached
    // the daemon. Wait for their handles before reopening its lock.
    let limit = std::time::Instant::now() + std::time::Duration::from_secs(5);
    while std::sync::Arc::strong_count(&chat) > 1 {
        assert!(
            std::time::Instant::now() < limit,
            "old turn still owns chat"
        );
        std::thread::yield_now();
    }
    drop(chat);
    Harness::in_dir(dir, script, owner)
}

#[test]
fn a_second_child_result_cannot_overwrite_the_first_before_it_is_logged() {
    overlapping_assignments(false, false);
}

#[test]
fn a_second_child_result_cannot_overwrite_the_first_across_a_restart() {
    overlapping_assignments(false, true);
}

#[test]
fn a_second_child_result_cannot_overwrite_the_first_when_restarted_while_running() {
    overlapping_assignments(true, false);
}

fn overlapping_assignments(restart_running: bool, restart: bool) {
    use optchat_chief::acpmux::AgentEvent;
    use optchat_chief::brain::Input;
    let (mut h, side, answers) = pending_assignment();
    let session = |status: &str| {
        serde_json::from_value(
            json!({"sessionId":"child","status":status,"name":"a1","harness":"claude"}),
        )
        .unwrap()
    };
    h.brain
        .step(Input::from(AgentEvent::SessionChanged(session("running"))));
    if restart_running {
        h = restart_child_harness(h);
    }
    h.agents.append_events(
        "child",
        vec![
            json!({"dir":"mux","kind":"turn_started","msg":{}}),
            update(
                "agent_message_chunk",
                json!({"content":{"type":"text","text":"unrelated standalone text"}}),
            ),
            json!({"dir":"mux","kind":"turn_end","msg":{"stopReason":"end_turn"}}),
        ],
    );
    h.brain
        .step(Input::from(AgentEvent::SessionChanged(session("idle"))));
    if restart {
        h = restart_child_harness(h);
    }
    h.brain
        .step(Input::from(AgentEvent::Up(vec![session("idle")])));
    h.connect_home();
    h.settle_posts();
    let log = h.log();
    for text in ["result owed to side", "unrelated standalone text"] {
        assert_eq!(
            log.iter()
                .filter(|(_, line)| line.starts_with("[a1] ") && line.contains(text))
                .count(),
            1,
            "{text}: {log:?}"
        );
    }
    let owner = h.owner.lock().unwrap();
    let target = &owner.stores[side];
    assert_eq!(target.ops.iter().filter(|(_,op)|{
        matches!(op,Op::MessageSend{answers:ids,answers_pending,..} if ids==&answers && answers_pending.is_empty())
    }).count(),1);
    let side_steps: Vec<_> = owner
        .run_steps
        .iter()
        .filter(|(chat, _, _)| chat == side)
        .collect();
    let log = serde_json::to_string(&side_steps).unwrap();
    assert!(!log.contains("unrelated standalone text"), "{log}");
    assert!(h.brain.state().open_answers.is_empty() && h.brain.state().relay_waiters.is_empty());
}

#[test]
fn a_tell_during_an_unread_side_result_binds_only_the_next_reply_to_home() {
    separate_tell(false);
}

#[test]
fn a_tell_during_a_pause_cannot_publish_a_result_before_the_assignment_begins() {
    separate_tell(true);
}

fn separate_tell(paused: bool) {
    tell_and_address(paused, None)
}
fn tell_and_address(paused: bool, explicit: Option<(bool, bool)>) {
    use optchat_chief::acpmux::AgentEvent;
    use optchat_chief::brain::Input;
    let (mut h, side, answers) = assignment(true, paused);
    let session = |status: &str| {
        serde_json::from_value(
            json!({"sessionId":"child","status":status,"name":"a1","harness":"claude"}),
        )
        .unwrap()
    };
    let complete = |h: &mut Harness, body: &str| {
        h.agents.append_events(
            "child",
            vec![
                json!({"dir":"mux","kind":"turn_started","msg":{}}),
                update(
                    "agent_message_chunk",
                    json!({"content":{"type":"text","text":body}}),
                ),
                json!({"dir":"mux","kind":"turn_end","msg":{"stopReason":"end_turn"}}),
            ],
        );
        h.brain
            .step(Input::from(AgentEvent::SessionChanged(session("idle"))));
    };
    h.brain
        .step(Input::from(AgentEvent::Up(vec![session("running")])));
    h.connect_home();
    h.agents.hold(true);
    let home = h.say("user_local", "Now do a separate Home followup");
    h.step_to_prompts(1);
    complete(&mut h, "first answer only in side");
    let sub = h.brain.state().sub("a1").unwrap().1;
    let report = sub.report.as_deref().unwrap();
    assert!(report.contains("first answer only in side"), "{report}");
    if !paused {
        h.brain
            .step(Input::from(AgentEvent::SessionChanged(session("running"))));
    }
    let (tx, rx) = std::sync::mpsc::channel();
    h.brain.step(Input::Tell {
        id: "a1".into(),
        message: "new Home assignment".into(),
        key: None,
        queue: true,
        reply: tx,
    });
    let reply = rx
        .recv_timeout(std::time::Duration::from_secs(2))
        .unwrap()
        .unwrap();
    if paused {
        assert!(reply.starts_with("outcome: queued"), "{reply}");
        h.brain
            .step(Input::from(AgentEvent::Up(vec![session("idle")])));
    } else {
        assert!(reply.starts_with("outcome: done"), "{reply}");
    }
    let check_route = |h: &Harness| {
        let sub = h.brain.state().sub("a1").unwrap().1;
        if paused {
            let queued = sub.inbox.first().unwrap().assignment.as_ref().unwrap();
            assert_eq!(queued.answers, vec![home.id.clone()]);
            assert_eq!(queued.run.0, CONV);
            assert!(!sub.answers.contains(&home.id));
        } else {
            assert_eq!(sub.answers, vec![home.id.clone()]);
            assert_eq!(sub.report_run.as_ref().unwrap().0, CONV);
        }
    };
    check_route(&h);
    h.agents.hold(false);
    h.agents.release();
    h.settle_posts();
    check_route(&h);
    let sub = h.brain.state().sub("a1").unwrap().1;
    assert!(sub.previous_results.is_empty());
    if let Some((send, restart)) = explicit {
        report_address(h, side, &answers[0], &home.id, send, restart);
        return;
    }
    if paused {
        assert!(sub.paused && !sub.inbox.is_empty());
        assert_eq!(
            h.log()
                .iter()
                .filter(|(_, line)| line.starts_with("[a1] "))
                .count(),
            1
        );
        let owner = h.owner.lock().unwrap();
        assert!(!owner.ops.iter().any(
            |(_, op)| matches!(op,Op::MessageSend{answers,answers_pending,..}
            if answers.contains(&home.id) && answers_pending.is_empty())
        ));
        let home_steps = owner.run_steps.iter().filter(|(chat, _, _)| chat == CONV);
        for (_, _, step) in home_steps {
            let text = serde_json::to_string(step).unwrap();
            assert!(!text.contains("a1"), "{text}");
        }
        return;
    }
    complete(&mut h, "second answer only in Home");
    h.settle_posts();
    for text in ["first answer only in side", "second answer only in Home"] {
        let log = h.log();
        assert_eq!(
            log.iter()
                .filter(|(_, line)| line.starts_with("[a1] ") && line.contains(text))
                .count(),
            1,
            "{log:?}"
        );
    }
    let owner = h.owner.lock().unwrap();
    let target = &owner.stores[side];
    assert_eq!(target.ops.iter().filter(|(_,op)|{
        matches!(op,Op::MessageSend{answers:ids,answers_pending,..} if ids==&answers && answers_pending.is_empty())
    }).count(),1,"side did not receive its own completion");
    assert!(
        owner.ops.iter().any(
            |(_, op)| matches!(op, Op::MessageSend{answers:ids,answers_pending,..}
        if ids==std::slice::from_ref(&home.id) && answers_pending.is_empty())
        ),
        "Home never received its own completion"
    );
    assert_eq!(
        owner
            .sends()
            .iter()
            .filter(|(_, text)| text == "Completed the Home followup.")
            .count(),
        1
    );
    for (chat, _, step) in &owner.run_steps {
        let body = serde_json::to_string(step).unwrap();
        if chat == side {
            assert!(!body.contains("second answer only in Home"));
        }
        if chat == CONV {
            assert!(!body.contains("first answer only in side"));
        }
    }
    assert!(h.brain.state().open_answers.is_empty() && h.brain.state().relay_waiters.is_empty());
}

#[test]
fn a_tell_without_a_new_answer_must_not_replay_a_logged_result() {
    tell_without_owner(true);
}

#[test]
fn a_tell_to_an_idle_child_must_not_replay_a_logged_result() {
    tell_without_owner(false);
}

fn tell_without_owner(running: bool) {
    use optchat_chief::{acpmux::AgentEvent, brain::Input};
    let (mut h, side, answers) = pending_assignment();
    let session = |status: &str| {
        serde_json::from_value(
            json!({"sessionId":"child","name":"a1","status":status,"harness":"claude"}),
        )
        .unwrap()
    };
    if running {
        h.brain
            .step(Input::from(AgentEvent::SessionChanged(session("running"))));
    }
    let (tx, rx) = std::sync::mpsc::channel();
    h.brain.step(Input::Tell {
        id: "a1".into(),
        message: "peer notice".into(),
        key: None,
        queue: true,
        reply: tx,
    });
    let outcome = rx
        .recv_timeout(std::time::Duration::from_secs(2))
        .unwrap()
        .unwrap();
    assert!(outcome.starts_with("outcome: done"), "{outcome}");
    h.brain
        .step(Input::from(AgentEvent::Up(vec![session("running")])));
    h.connect_home();
    h.settle_posts();
    let sub = h.brain.state().sub("a1").unwrap().1;
    assert!(
        sub.report.is_none() && sub.previous_results.is_empty(),
        "logged result retained: {sub:?}"
    );
    assert_eq!(h.owner.lock().unwrap().stores[side].ops.iter().filter(|(_,op)|{
        matches!(op,Op::MessageSend{answers:ids,answers_pending,..} if ids==&answers && answers_pending.is_empty())
    }).count(),1);
    h.agents.append_events(
        "child",
        vec![
            json!({"dir":"mux","kind":"turn_started","msg":{}}),
            update(
                "agent_message_chunk",
                json!({"content":{"type":"text","text":"standalone peer result"}}),
            ),
            json!({"dir":"mux","kind":"turn_end","msg":{"stopReason":"end_turn"}}),
        ],
    );
    h.brain
        .step(Input::from(AgentEvent::SessionChanged(session("idle"))));
    h.settle_posts();
    let mut h = restart_child_harness(h);
    h.brain
        .step(Input::from(AgentEvent::Up(vec![session("idle")])));
    h.connect_home();
    h.settle_posts();
    assert_eq!(
        h.log()
            .iter()
            .filter(|(_, line)| line.starts_with("[a1] ") && line.contains("result owed to side"))
            .count(),
        1
    );
    assert!(h.brain.state().relay_waiters.is_empty());
}

fn paused_assignment(stopped: bool) -> Harness {
    paused_with(stopped, no_reply())
}
fn paused_with(stopped: bool, script: Script) -> Harness {
    use optchat_chief::state::{SpawnRecord, SubRecord, SubStatus};
    let dir = tempfile::tempdir().unwrap();
    let mut saved = HostState {
        conversation: Some(CONV.to_owned()),
        ..Default::default()
    };
    saved.spawns.insert(
        "batch".into(),
        SpawnRecord {
            conversation: Some("conv_side".into()),
            turn: Some("prior".into()),
            delivered: true,
            answers: vec!["old-side".to_owned()],
            subs: vec![
                SubRecord {
                    id: "a1".into(),
                    session_id: Some("child".into()),
                    paused: true,
                    stopped,
                    status: if stopped {
                        SubStatus::Done
                    } else {
                        SubStatus::Reported
                    },
                    report: stopped.then(|| "stopped old work".into()),
                    report_run: stopped.then(|| ("conv_side".into(), "prior".into())),
                    answers: vec!["old-side".into()],
                    ..Default::default()
                },
                SubRecord {
                    id: "a2".into(),
                    session_id: Some("peer".into()),
                    status: SubStatus::Reported,
                    ..Default::default()
                },
            ],
            ..Default::default()
        },
    );
    StateFile::new(&dir.path().join("host.json"))
        .save(&saved)
        .unwrap();
    let owner = std::sync::Arc::new(std::sync::Mutex::new(Owner {
        summary: Some(summary()),
        ..Default::default()
    }));
    let h = Harness::in_dir(dir, script, owner);
    h.add_side("conv_side", "user_local");
    h
}

#[test]
fn a_paused_reported_child_keeps_the_queued_relay_assignment_pending() {
    paused_relay(false);
}

#[test]
fn a_paused_cancelled_child_keeps_the_queued_relay_assignment_pending() {
    paused_relay(true);
}

fn paused_relay(stopped: bool) {
    use optchat_chief::brain::Input;
    let mut h = paused_assignment(stopped);
    let id = hold_report(&mut h);
    let (tx, rx) = std::sync::mpsc::channel();
    h.brain.step(Input::Tell {
        id: "a1".into(),
        message: "check the new build".into(),
        key: None,
        queue: true,
        reply: tx,
    });
    let reply = rx.try_recv().unwrap().unwrap();
    assert!(reply.starts_with("outcome: queued"), "{reply}");
    h.agents.hold(false);
    h.agents.release();
    h.settle_posts();
    let current = h.brain.state();
    let sub = current.sub("a1").unwrap().1;
    assert!(sub.paused && !sub.inbox.is_empty());
    assert!(current.spawns["batch"].working_for(&id));
    assert_eq!(
        current.relay_waiters.get(&id).map(String::as_str),
        Some(CONV)
    );
    let queued = sub.inbox.first().unwrap().assignment.as_ref().unwrap();
    assert_eq!(queued.run.0, CONV);
    assert_eq!(queued.answers, vec![id.clone()]);
    let mut restored = current.clone();
    restored.spawn_logged(&optchat_chief::state::SpawnRef {
        spawn: "batch".into(),
        subs: vec![("a1".into(), 0)],
        quiet: true,
        requires_approval: true,
    });
    assert_eq!(restored.sub("a1").unwrap().1.inbox, sub.inbox);
    assert!(restored.spawns["batch"].working_for(&id));
    assert!(!h.owner.lock().unwrap().ops.iter().any(
        |(_, op)| matches!(op,Op::MessageSend{answers,answers_pending,..}
            if answers.contains(&id) && !answers_pending.contains(&id))
    ));
}

#[test]
fn a_peer_tell_does_not_take_an_unrelated_active_relay_route() {
    use optchat_chief::brain::Input;
    let mut h = paused_assignment(false);
    let id = hold_report(&mut h);
    let (tx, rx) = std::sync::mpsc::channel();
    h.brain.step(Input::PeerTell {
        from: "a2".into(),
        id: "a1".into(),
        message: "side work".into(),
        key: None,
        reply: tx,
    });
    let reply = rx.try_recv().unwrap().unwrap();
    assert!(reply.starts_with("outcome: queued"), "{reply}");
    h.agents.hold(false);
    h.agents.release();
    h.settle_posts();
    let sub = h.brain.state().sub("a1").unwrap().1;
    assert!(sub.paused && !sub.inbox.is_empty());
    assert!(!sub.answers.contains(&id));
    assert!(sub.report_run.is_none());
    assert_eq!(markers(&h), vec![(vec![id], None, None)]);
}

#[test]
fn an_uncertain_child_report_steer_keeps_the_originating_relay_informed() {
    use optchat_chief::{acpmux::AgentEvent, brain::Input};
    let (mut h, side, answers) = assignment(true, false);
    let session = |status: &str| {
        serde_json::from_value(
            json!({"sessionId":"child","name":"a1","status":status,"harness":"claude"}),
        )
        .unwrap()
    };
    {
        let mut agent = h.agents.inner.lock().unwrap();
        agent.steering = true;
        agent.steer_at_end = true;
    }
    h.agents.hold(true);
    h.brain
        .step(Input::from(AgentEvent::Up(vec![session("running")])));
    h.connect_home();
    let message = h.post_side(side, "user_local", "check unrelated status");
    h.wake(&[(side, message.seq)]);
    h.step_to_prompts(1);
    queued::wait_for_registration(&mut h);
    h.agents.append_events(
        "child",
        vec![
            json!({"dir":"mux","kind":"turn_started","msg":{}}),
            update(
                "agent_message_chunk",
                json!({"content":{"type":"text","text":"important result for side"}}),
            ),
            json!({"dir":"mux","kind":"turn_end","msg":{"stopReason":"end_turn"}}),
        ],
    );
    h.brain
        .step(Input::from(AgentEvent::SessionChanged(session("idle"))));
    h.agents.wait_steers(1);
    h.brain.step(Input::Steered {
        id: 1,
        result: Err("steer.receipt_unknown".into()),
    });
    h.agents.hold(false);
    h.agents.release();
    h.settle_posts();
    let state = h.brain.state();
    assert!(state.relay_waiters.is_empty(), "{:?}", state.relay_waiters);
    assert!(state.open_answers.is_empty());
    assert_eq!(
        h.log()
            .iter()
            .filter(
                |(_, text)| text.starts_with("[a1] ") && text.contains("important result for side")
            )
            .count(),
        1
    );
    let owner = h.owner.lock().unwrap();
    assert_eq!(owner.stores[side].ops.iter().filter(|(_,op)|matches!(op,
        Op::MessageSend{answers:ids,answers_pending,parts,..} if ids==&answers && answers_pending.is_empty() && matches!(&parts[..],[Part::Text{text,..}] if text.contains("confirm")))).count(),1);
    assert!(owner.sends().is_empty());
}

#[path = "done_marker/priority_recovery.rs"]
mod priority_recovery;
#[path = "done_marker/queued.rs"]
mod queued;

#[test]
fn a_tell_keeps_the_first_reports_address_for_explicit_reply() {
    tell_and_address(false, Some((false, false)));
}

#[test]
fn a_tell_keeps_the_first_reports_address_for_send_after_restart() {
    tell_and_address(false, Some((true, true)));
}

fn report_address(
    mut h: Harness,
    side: &str,
    first: &str,
    second: &str,
    send: bool,
    restart: bool,
) {
    use optchat_chief::brain::Input;
    let id = h
        .log()
        .iter()
        .position(|(_, line)| {
            line.starts_with("[a1] ") && line.contains("first answer only in side")
        })
        .unwrap() as u64;
    if restart {
        h = restart_child_harness(h);
        h.connect_home();
    }
    let text = "Extra answer to the earlier report";
    let (reply, rx) = std::sync::mpsc::channel();
    let input = if send {
        Input::Send {
            call: optchat_chief::tools::SendCall {
                text: Some(text.into()),
                attachments: vec![],
                reply_to: Some(id),
                long: false,
                delay_seconds: None,
            },
            reply,
        }
    } else {
        Input::Reply {
            id,
            text: text.into(),
            reply,
        }
    };
    h.brain.step(input);
    rx.try_recv().unwrap().unwrap();
    h.settle_posts();
    let owner = h.owner.lock().unwrap();
    let posts: Vec<_> = owner
        .stores
        .iter()
        .flat_map(|(chat, s)| {
            s.ops.iter().filter_map(move |(_, op)| match op {
                Op::MessageSend {
                    parts,
                    reply_to,
                    thread_root,
                    answers,
                    ..
                } if parts
                    .iter()
                    .any(|p| matches!(p,Part::Text{text:t,..} if t==text)) =>
                {
                    Some((
                        chat.as_str(),
                        reply_to.as_ref().map(|r| r.message_id.as_str()),
                        answers.clone(),
                        thread_root.clone(),
                    ))
                }
                _ => None,
            })
        })
        .collect();
    assert_eq!(posts.len(), 1, "{posts:?}");
    assert_eq!((posts[0].0, posts[0].1), (side, Some(first)));
    assert_eq!(posts[0].3.as_deref(), Some("side-original-root"));
    assert!(!posts[0].2.iter().any(|a| a == second));
}
