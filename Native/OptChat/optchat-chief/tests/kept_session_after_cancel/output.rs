use super::*;

#[test]
fn a_background_read_only_gets_its_own_completed_output_without_opening_paths() {
    let mut h = report_during_question();
    let file = "/tmp/qa/tasks/never-open-this.output";
    let seq = h.agents.inner.lock().unwrap().events["s2"]
        .last()
        .unwrap()
        .seq;
    h.agents
        .inner
        .lock()
        .unwrap()
        .finished_output
        .insert(("s2".into(), seq, file.into()), "BLUE-810".into());
    for (session, tool, path, expected) in [
        ("s1", "Read", file, false),
        ("s2", "Bash", file, false),
        ("s2", "Read", "/tmp/no", false),
        ("", "Read", file, false),
        ("s2", "Read", file, true),
    ] {
        let (reply, rx) = std::sync::mpsc::channel();
        let input = Input::RightsHook {
            phase: "pre".into(),
            payload: serde_json::json!({"tool_name":tool,"tool_input":{"file_path":path}}),
            reply,
        };
        h.brain.step(if session.is_empty() {
            input
        } else {
            Input::TurnTool {
                session: session.into(),
                call: Box::new(input),
            }
        });
        let answer = rx.recv_timeout(Duration::from_secs(3)).unwrap();
        let output = &answer["hookSpecificOutput"];
        assert_eq!(output["permissionDecision"], "deny");
        assert_eq!(
            serde_json::to_string(output).unwrap().contains("BLUE-810"),
            expected,
            "{session} {tool} {answer}"
        );
    }
    h.agents.hold(false);
    h.agents.release();
    h.settle_posts();
    assert_eq!(posted(&h, "BLUE-810"), 0);
}

fn line_of(h: &Harness, text: &str) -> u64 {
    h.log()
        .iter()
        .enumerate()
        .find(|(i, (_, t))| t.contains(text) && h.chat.logged_key(*i as u64).is_some())
        .unwrap()
        .0 as u64
}

#[test]
fn a_finished_report_can_send_one_plain_reply_only_to_its_own_message() {
    report_to_own_message(false);
}

#[test]
fn an_explicit_reply_to_the_original_message_works_after_leaving_the_foreground() {
    report_to_own_message(true);
}

fn report_to_own_message(explicit: bool) {
    let mut h = report_during_question();
    let target = line_of(&h, "send me the other report tomorrow");
    let later = line_of(&h, "Do not let the earlier report answer this");
    let sp = spawner(&h);
    let body = "The original build returned REDWOOD-880.";
    for (session, line, attachment, delay) in [
        ("old", target, false, None),
        ("s1", target, false, None),
        ("s2", later, false, None),
        ("s2", target, true, None),
        ("s2", target, false, Some(10)),
    ] {
        let caller = sp.for_turn_session(session).unwrap();
        let send = run(&mut h, move || {
            caller.send(SendCall {
                text: Some("Wrong destination.".into()),
                reply_to: Some(line),
                attachments: if attachment {
                    vec!["~/never-read-this".into()]
                } else {
                    Vec::new()
                },
                delay_seconds: delay,
                ..Default::default()
            })
        });
        assert!(send.is_err(), "{session} {line} {attachment} {delay:?}");
    }
    let caller = sp.for_turn_session("s2").unwrap();
    assert!(run(&mut h, move || caller.reply(later, "Wrong destination.")).is_err());
    let (tool, args) = if explicit {
        (
            "mcp__optchat__reply",
            serde_json::json!({"id":target,"text":body}),
        )
    } else {
        (
            "mcp__optchat__send",
            serde_json::json!({"reply_to":target,"text":body}),
        )
    };
    let (reply, answer) = std::sync::mpsc::channel();
    h.brain.step(Input::TurnTool {
        session: "s2".into(),
        call: Box::new(Input::RightsHook {
            phase: "pre".into(),
            payload: serde_json::json!({"tool_name":tool,"tool_input":args}),
            reply,
        }),
    });
    let decision = answer.try_recv().unwrap();
    assert_ne!(
        decision["hookSpecificOutput"]["permissionDecision"], "deny",
        "{decision}"
    );
    let caller = sp.for_turn_session("s2").unwrap();
    run(&mut h, move || caller.turn_gate(tool, &args)).unwrap();
    for turn in 0..2 {
        let caller = sp.for_turn_session("s2").unwrap();
        run(&mut h, move || {
            if explicit && turn == 0 {
                return caller.reply(target, body);
            }
            caller.send(SendCall {
                text: Some(body.into()),
                reply_to: Some(target),
                ..Default::default()
            })
        })
        .unwrap();
    }
    let awaiting_report = h
        .brain
        .awaiting_replies()
        .iter()
        .any(|a| a.preview.contains("earlier report"));
    assert!(awaiting_report);
    observed_bracket(&mut h, "s2", "ended", body);
    h.agents.hold(false);
    h.agents.release();
    h.settle_posts();
    assert_eq!(posted(&h, body), 1);
    assert_eq!(posted(&h, "Wrong destination."), 0);
    let owner = h.owner.lock().unwrap();
    let original = owner
        .messages
        .iter()
        .find(|m| h.chat.logged_key(target).unwrap() == format!("{}#{}", m.conversation, m.seq))
        .unwrap();
    let ids: Vec<_> = owner
        .ops
        .iter()
        .filter_map(|(_, op)| match op {
            Op::MessageSend {
                parts, reply_to, ..
            } if parts
                .iter()
                .any(|p| matches!(p,Part::Text{text,..} if text.contains(body))) =>
            {
                reply_to.as_ref().map(|p| p.message_id.clone())
            }
            _ => None,
        })
        .collect();
    assert_eq!(ids, std::slice::from_ref(&original.id));
}

#[test]
fn a_stopped_report_cannot_send_during_cancel() {
    let mut h = two_open_reports();
    let target = line_of(&h, "send me the other report tomorrow");
    let sp = spawner(&h);
    let outcome = run(&mut h, move || sp.stop_session("s2")).unwrap();
    assert!(outcome.starts_with("outcome: done"), "{outcome}");
    let caller = spawner(&h).for_turn_session("s2").unwrap();
    let args = serde_json::json!({"reply_to":target,"text":"already stopped"});
    let gate = run(&mut h, move || {
        caller.turn_gate("mcp__optchat__send", &args)
    });
    let caller = spawner(&h).for_turn_session("s2").unwrap();
    let send = run(&mut h, move || {
        caller.send(SendCall {
            text: Some("already stopped".into()),
            reply_to: Some(target),
            ..Default::default()
        })
    });
    let caller = spawner(&h).for_turn_session("s2").unwrap();
    assert!(run(&mut h, move || caller.reply(target, "already stopped")).is_err());
    observed_bracket(&mut h, "s2", "ended", "NO_REPLY");
    assert!(gate.is_err() && send.is_err(), "{gate:?} {send:?}");
    assert_eq!(posted(&h, "already stopped"), 0);
}
