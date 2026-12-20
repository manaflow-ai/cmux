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
