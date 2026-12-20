//! A wake can straddle two reads or arrive while the child does unrelated work.
use super::*;
use serde_json::Value;

fn start(id: &str, trigger: &str, call: &str) -> Value {
    json!({"dir":"mux","kind":"background_turn","msg":{"id":id,"trigger":trigger,"state":"started","cause":{"kind":"shell","origin":call,"status":"completed"}}})
}
fn end(id: &str) -> Value {
    json!({"dir":"mux","kind":"background_turn","msg":{"id":id,"state":"ended","reason":"result"}})
}
fn other(state: &str) -> Value {
    json!({"dir":"mux","kind":"process_update","msg":{"process":{"id":"child/other","taskId":"other","toolCallId":"callB","state":state}}})
}
fn notify(task: &str, call: &str) -> Value {
    json!({"dir":"in","kind":"claude.system.task_notification","msg":{"task_id":task,"status":"completed","tool_use_id":call}})
}
fn answer(text: &str) -> Value {
    update(
        "agent_message_chunk",
        json!({"content":{"type":"text","text":text}}),
    )
}
fn verify_private(mut h: Harness) {
    h = reload_after_wake(h);
    release(&mut h);
    let text = serde_json::to_string(&h.owner.lock().unwrap().run_steps).unwrap();
    assert!(!text.contains("private report B"), "{text}");
}

#[test]
fn repeated_running_rows_are_not_launches_during_an_owned_wake() {
    for repeated in [
        json!({"preview":{"port":8888}}),
        json!({"outputFile":"/tmp/example"}),
        json!({"command":"late metadata"}),
    ] {
        for split in [false, true] {
            let mut h = started_waiting(false);
            h.agents.append_events(
                "child",
                vec![
                    start("loop", "scheduled", ""),
                    other("running"),
                    end("loop"),
                ],
            );
            if split {
                h = reload_after_wake(h);
            }
            let mut again = other("running");
            again["msg"]["process"]
                .as_object_mut()
                .unwrap()
                .extend(repeated.as_object().unwrap().clone());
            h.agents.append_events("child",vec![
                process("exited"),
                start("a","task_notification","callA"),again,
                json!({"dir":"mux","kind":"process_update","msg":{"process":{"id":"child/next","taskId":"next","toolCallId":"callC","state":"running"}}}),
                answer("Red and green are still running on the fleet; I report when they end."),end("a"),
            ]);
            h = reload_after_wake(h);
            let sub = h.brain.state().sub("a1").unwrap().1;
            assert!(sub.waiting(), "{sub:?}");
            assert_eq!(
                sub.background,
                ["child/next"],
                "{repeated:?}, split {split}"
            );
            h.agents.append_events(
                "child",
                vec![
                    notify("other", "callB"),
                    other("exited"),
                    start("b", "task_notification", "callB"),
                    answer("private report B"),
                    end("b"),
                ],
            );
            verify_private(h);
        }
    }
}

#[test]
fn a_mixed_completion_group_cannot_split_at_a_private_background_end() {
    for split in [false, true] {
        let mut h = started_waiting(false);
        h.agents.append_events(
            "child",
            vec![
                start("loop", "scheduled", ""),
                notify("other", "callB"),
                end("loop"),
            ],
        );
        if split {
            h = reload_after_wake(h);
        }
        h.agents.append_events(
            "child",
            vec![
                notify("bwait1", "callA"),
                process("exited"),
                start("a", "task_notification", "callA"),
                answer("private report B and shared result A"),
                end("a"),
            ],
        );
        verify_private(h);
    }
}

#[test]
fn a_previous_assignments_server_cannot_report_to_the_next_waiting_chat() {
    let script: Script = Box::new(|turn, blocks| {
        let text = serde_json::to_string(blocks).unwrap();
        if turn == 2 && text.contains("ALDER") {
            return vec![
                json!({"dir":"mux","kind":"turn_started","msg":{"promptId":"optchat-tell:a1:1"}}),
                other("running"),
                answer("Home server is ready."),
                json!({"dir":"mux","kind":"turn_end","msg":{"stopReason":"end_turn"}}),
            ];
        }
        if text.contains("BASALT") {
            let mut work = process("running");
            work["msg"]["process"]["toolCallId"] = json!("callA");
            return vec![
                json!({"dir":"mux","kind":"turn_started","msg":{"promptId":"optchat-tell:a1:2"}}),
                work,
                answer("Red and green are still running on the fleet; I report when they end."),
                json!({"dir":"mux","kind":"turn_end","msg":{"stopReason":"end_turn"}}),
            ];
        }
        no_reply()(turn, blocks)
    });
    let (mut h, _, second) = queued_pair(script);
    resume(&mut h);
    h.brain
        .step(Input::from(AgentEvent::SessionChanged(session("idle"))));
    assert_eq!(
        h.brain.state().sub("a1").unwrap().1.answers,
        vec![second.clone()]
    );
    h.brain
        .step(Input::from(AgentEvent::SessionChanged(session("idle"))));
    let sub = h.brain.state().sub("a1").unwrap().1;
    assert!(sub.waiting(), "{sub:?}");
    let mut preview = other("running");
    preview["msg"]["process"]["preview"] = json!({"port":8888});
    h.agents.append_events(
        "child",
        vec![
            preview,
            notify("other", "callB"),
            other("exited"),
            start("b", "task_notification", "callB"),
            answer("private report B"),
            end("b"),
        ],
    );
    h = reload_after_wake(h);
    release(&mut h);
    let text = serde_json::to_string(&h.owner.lock().unwrap().run_steps).unwrap();
    assert!(!text.contains("private report B"), "{text}");
    let sub = h.brain.state().sub("a1").unwrap().1;
    assert!(sub.waiting(), "{sub:?}");
    assert_eq!(sub.background, ["child/bwait1"]);
    assert_eq!(sub.answers, vec![second]);
    h.agents.append_events(
        "child",
        vec![
            process("exited"),
            start("a", "task_notification", "callA"),
            answer("owned result A"),
            end("a"),
        ],
    );
    h = reload_after_wake(h);
    release(&mut h);
    let owner = h.owner.lock().unwrap();
    assert!(
        owner.run_steps.iter().any(|(chat, _, step)| chat == SIDE
            && serde_json::to_string(step)
                .unwrap()
                .contains("owned result A")),
        "{:?}",
        owner.run_steps
    );
}

#[test]
fn empty_child_completion_closes_its_only_pending_relay() {
    let (mut h, side, answers) = assignment(true, false);
    h.brain
        .step(Input::from(AgentEvent::Up(vec![session("running")])));
    h.connect_home();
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
    check_silent_close(&h, side, &answers);
}

fn check_silent_close(h: &Harness, chat: &str, answers: &[String]) {
    let owner = h.owner.lock().unwrap();
    let ops = if chat == CONV {
        &owner.ops
    } else {
        &owner.stores[chat].ops
    };
    for (_, op) in ops {
        if let Op::MessageSend { parts, .. } = op {
            cmux_conversation::validate_parts(parts)
                .expect("the conversation owner must accept this payload");
        }
    }
    let count=ops.iter().filter(|(_,op)|matches!(op,Op::MessageSend{parts,answers:a,answers_pending,..}
        if a==answers && answers_pending.is_empty() && matches!(parts.as_slice(),[Part::Work{status:WorkStatus::Done,..}]))).count();
    assert_eq!(count, 1, "{ops:?}");
    assert!(!h.brain.state().relay_waiters.contains_key(&answers[0]));
    assert!(!h.brain.state().open_answers.contains(&answers[0]));
}

#[test]
fn a_same_chat_tell_never_strands_a_displaced_silent_relay() {
    let (mut h, _, answers) = assignment_in(true, false, CONV, tempfile::tempdir().unwrap());
    h.brain
        .step(Input::from(AgentEvent::Up(vec![session("running")])));
    h.connect_home();
    h.agents.hold(true);
    let second = h.say("user_local", "Do a new task for Home");
    h.step_to_prompts(1);
    let (reply, rx) = channel();
    h.brain.step(Input::Tell {
        id: "a1".into(),
        message: "new Home assignment".into(),
        key: None,
        queue: true,
        reply,
    });
    let outcome = rx.try_recv().unwrap().unwrap();
    assert!(outcome.starts_with("outcome: done"), "{outcome}");
    release(&mut h);
    let sub = h.brain.state().sub("a1").unwrap().1;
    assert_eq!(sub.answers, [second.id]);
    check_silent_close(&h, CONV, &answers);
}

#[test]
fn answering_an_older_home_report_cannot_dismiss_a_newer_owner_watchdog() {
    let (mut h, _, _) = assignment_in(false, false, CONV, tempfile::tempdir().unwrap());
    h.brain
        .step(Input::from(AgentEvent::Up(vec![session("idle")])));
    h.connect_home();
    h.settle_posts();
    let line = h
        .log()
        .iter()
        .position(|(_, t)| t.starts_with("[a1] "))
        .expect("first report") as u64;
    check_owner_still_owed(h, line, true);
}

#[test]
fn answering_a_parentless_line_cannot_dismiss_a_newer_owner_watchdog() {
    let mut h = Harness::new(no_reply());
    h.connect();
    let line = h
        .chat
        .append(optchat_core::Kind::Note, "Background notification")
        .unwrap();
    check_owner_still_owed(h, line, false);
}

fn check_owner_still_owed(mut h: Harness, line: u64, has_parent: bool) {
    let n = prompts(&h).len();
    h.agents.hold(true);
    let id = h.say("user_local", "Please answer this new question.").id;
    h.step_to_prompts(n + 1);
    wait_for_registration(&mut h);
    assert!(h.brain.awaiting_replies().iter().any(|r| r.id == id));
    let (reply, rx) = channel();
    h.brain.step(Input::Send {
        call: optchat_chief::tools::SendCall {
            text: Some("Earlier result only".into()),
            reply_to: Some(line),
            attachments: vec![],
            long: false,
            delay_seconds: None,
        },
        reply,
    });
    let result = rx.try_recv().unwrap();
    if has_parent {
        result.expect("the older report still has its original recipient");
    } else {
        let error = result.unwrap_err();
        assert!(error.contains("Nothing was sent"), "{error}");
        assert!(
            !h.owner
                .lock()
                .unwrap()
                .sends()
                .iter()
                .any(|(_, text)| text == "Earlier result only")
        );
    }
    while let Some(at) = h.brain.next_timer() {
        std::thread::sleep(at.saturating_duration_since(std::time::Instant::now()));
        h.brain.on_timer();
    }
    let owed = h.brain.awaiting_replies();
    release(&mut h);
    assert!(
        owed.iter().any(|r| r.id == id),
        "new question lost: {owed:?}"
    );
}

#[test]
fn a_side_assignment_remembers_its_original_root_after_reply_and_restart() {
    let mut h = Harness::new(no_reply());
    h.connect();
    let side = "conv_side";
    h.add_side(side, "user_local");
    let root = h.post_side(side, "user_local", "Root");
    let parent = h.post_side(side, "user_local", "Nested request");
    {
        let mut owner = h.owner.lock().unwrap();
        let store = owner.stores.get_mut(side).unwrap();
        store.messages[1].thread_root = Some(root.id.clone());
    }
    h.wake(&[(side, parent.seq)]);
    h.settle_posts();
    assert!(
        h.log()
            .iter()
            .any(|(_, line)| line.contains("Nested request")),
        "{:?}",
        h.log()
    );
    let h = restart_child_harness(h);
    assert_eq!(
        h.brain.state().side_root(side, &parent.id),
        Some(root.id.as_str())
    );
}
