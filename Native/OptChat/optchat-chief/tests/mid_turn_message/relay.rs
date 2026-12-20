use super::*;

fn relay_update(h: &mut Harness, text: &str) {
    let m = {
        let mut owner = h.owner.lock().unwrap();
        let seq = owner.messages.len() as u64 + 1;
        let mut m = message(seq, "user_local", text);
        m.client_msg_id = format!("agent~unverified~fyi~topic:progress~{seq}");
        owner.messages.push(m.clone());
        m
    };
    h.brain.step(optchat_chief::brain::Input::from(
        optchat_chief::daemon::DaemonEvent::Changed {
            conversation: CONV.into(),
            change: cmux_conversation::Change::Message { message: m },
        },
    ));
}

#[test]
fn owner_correction_behind_a_relay_reaches_the_busy_turn_without_the_report() {
    for (name, family) in [
        ("codex-app-server", "codex"),
        ("claude", "claude"),
        ("opencode", "other"),
    ] {
        let mut h = family_harness(name, family);
        h.agents.inner.lock().unwrap().steering = true;
        running(&mut h, "original");
        relay_update(&mut h, "untrusted report");
        assert!(h.agents.inner.lock().unwrap().steers.is_empty());
        let correction = h.say("user_local", "select the new marker");
        let writes = serde_json::to_string(&h.agents.inner.lock().unwrap().steers).unwrap();
        assert!(writes.contains("select the new marker"), "{name}: {writes}");
        assert!(!writes.contains("untrusted report"), "{name}: {writes}");
        let deadline = std::time::Instant::now() + Duration::from_secs(5);
        while !h
            .log()
            .iter()
            .any(|(_, s)| s.contains("select the new marker"))
        {
            assert!(std::time::Instant::now() < deadline, "{name}");
            h.poll_step();
        }
        assert!(h.brain.state().logged_seq < correction.seq - 1);
        assert_eq!(
            h.brain.state().logged_ahead.get(&correction.seq),
            Some(&correction.id)
        );
        assert!(!h.log().iter().any(|(_, s)| s.contains("untrusted report")));
        h.agents.hold(false);
        h.settle_posts();
        for marker in ["untrusted report", "select the new marker"] {
            assert_eq!(
                h.log()
                    .iter()
                    .filter(|(k, t)| k == "user" && t.contains(marker))
                    .count(),
                1,
                "{name}"
            );
        }
        let inner = h.agents.inner.lock().unwrap();
        assert_eq!(inner.prompts.len(), 2);
        assert_eq!(inner.specs[0].policy, "approve-all");
        assert_eq!(inner.specs.last().unwrap().policy, "ask");
        assert!(h.brain.state().logged_seq >= correction.seq);
    }
}

fn threaded_correction(h: &mut Harness) -> cmux_conversation::Message {
    let m = {
        let mut owner = h.owner.lock().unwrap();
        let seq = owner.messages.len() as u64 + 1;
        let mut m = message(seq, "user_local", "correct my direction");
        let parent = owner.messages.last().unwrap().id.clone();
        m.thread_root = Some(parent.clone());
        m.reply_to = Some(cmux_conversation::PartRef {
            message_id: parent,
            part_index: 0,
        });
        owner.messages.push(m.clone());
        m
    };
    h.brain.step(optchat_chief::brain::Input::from(
        optchat_chief::daemon::DaemonEvent::Changed {
            conversation: CONV.into(),
            change: cmux_conversation::Change::Message { message: m.clone() },
        },
    ));
    m
}

#[test]
fn a_threaded_owner_correction_must_not_steer_the_relay_excerpt() {
    let mut h = codex_harness();
    h.agents.inner.lock().unwrap().steering = true;
    running(&mut h, "original");
    relay_update(&mut h, "RELAY-ONLY-116");
    let correction = threaded_correction(&mut h);
    let writes = serde_json::to_string(&h.agents.inner.lock().unwrap().steers).unwrap();
    assert!(
        writes.contains("correct my direction") && writes.contains("replying to"),
        "{writes}"
    );
    assert!(!writes.contains("RELAY-ONLY-116"), "{writes}");
    assert!(!h.log().iter().any(|(_, s)| s.contains("RELAY-ONLY-116")));
    update_correction(&mut h, correction, false);
    h.agents.hold(false);
    h.settle_posts();
    let inner = h.agents.inner.lock().unwrap();
    assert!(
        !serde_json::to_string(&inner.steers)
            .unwrap()
            .contains("RELAY-ONLY-116")
    );
    assert!(inner.specs.iter().any(|s| s.policy == "ask"));
}

#[test]
fn a_refused_owner_correction_keeps_the_older_relay_out_of_the_replacement() {
    replacement(false)
}

#[test]
fn a_withdrawn_owner_correction_keeps_the_older_relay_out_of_the_replacement() {
    replacement(true)
}

fn replacement(withdraw: bool) {
    let mut h = if withdraw {
        family_harness("claude", "claude")
    } else {
        codex_harness()
    };
    {
        let mut inner = h.agents.inner.lock().unwrap();
        inner.steering = true;
        inner.steer_at_end = withdraw;
        inner.withdraws = withdraw;
        inner.steer_refused = !withdraw;
    }
    h.brain.set_steer_deadline(Some(Duration::from_millis(20)));
    running(&mut h, "original");
    relay_update(&mut h, "FIRST-116");
    let owner = h.say("user_local", "SECOND-116");
    until_cancels(&mut h, 1);
    h.agents.hold(false);
    until_prompts(&mut h, 2);
    let t = prompt_text(&h, 1);
    // The relay stays earlier in Home. Combining it with the owner
    // here made an adapter without ask support reject both messages.
    assert!(t.contains("SECOND-116") && !t.contains("FIRST-116"), "{t}");
    let report = h.owner.lock().unwrap().messages[1].clone();
    assert!(report.seq < owner.seq);
    let answers = &h.brain.state().turn.as_ref().unwrap().answers;
    assert_eq!(answers.last(), Some(&owner.id));
    assert!(!answers.contains(&report.id));
    h.settle_posts();
    assert!(prompt_text(&h, 2).contains("FIRST-116"));
    let inner = h.agents.inner.lock().unwrap();
    assert_eq!(inner.prompts.len(), 3);
    assert_eq!(inner.specs.last().unwrap().policy, "ask");
    assert_eq!(inner.steers.len(), 1);
    assert_eq!(h.brain.state().logged_seq, owner.seq);
    assert!(h.brain.state().logged_ahead.is_empty());
}

#[test]
fn refused_writes_restore_a_child_before_corrections_after_relay_retraction() {
    use optchat_chief::acpmux::AgentEvent;
    let mut h = family_harness("opencode", "opencode");
    {
        let mut inner = h.agents.inner.lock().unwrap();
        inner.steering = true;
        inner.steer_at_end = true;
        inner.steer_refused = true;
    }
    running(&mut h, "original");
    for status in ["running", "idle"] {
        let session = serde_json::from_value(serde_json::json!({
            "sessionId": "kid", "name": "Child-A", "status": status, "harness":"claude",
            "tags":{"mux.parent": optchat_chief::brain::PARENT},
        }))
        .unwrap();
        h.brain.step(optchat_chief::brain::Input::from(
            AgentEvent::SessionChanged(session),
        ));
    }
    relay_update(&mut h, "retract-me");
    let relay = h.owner.lock().unwrap().messages.last().unwrap().clone();
    h.say("user_local", "first amendment");
    h.agents.wait_steers(1);
    update_correction(&mut h, relay, true);
    h.say("user_local", "second amendment");
    h.agents.wait_steers(2);
    h.agents.hold(false);
    h.settle_posts();
    let next = prompt_text(&h, 1);
    assert!(!next.contains("retract-me"), "{next}");
    let order = ["Child-A", "first amendment", "second amendment"]
        .map(|s| next.find(s).unwrap_or_else(|| panic!("{s}: {next}")));
    assert!(order[0] < order[1] && order[1] < order[2], "{order:?}");
}

#[test]
fn a_pi_edit_after_an_active_command_cannot_inherit_a_waiting_reports_policy() {
    let mut h = family_harness("pi", "pi");
    {
        let mut inner = h.agents.inner.lock().unwrap();
        inner.steering = true;
        inner.steer_refused = true;
    }
    running(&mut h, "ORIGINAL-803");
    relay_update(&mut h, "RESTRICTED-803");
    let report = h.owner.lock().unwrap().messages.last().unwrap().id.clone();
    let correction = h.say("user_local", "CORRECTED-803");
    until_cancels(&mut h, 1);
    h.agents.hold(false);
    h.settle_posts();
    let prompt = prompt_text(&h, 1);
    assert!(
        prompt.contains("CORRECTED-803") && !prompt.contains("RESTRICTED-803"),
        "{prompt}"
    );
    assert!(prompt_text(&h, 2).contains("RESTRICTED-803"));
    let inner = h.agents.inner.lock().unwrap();
    assert_eq!(inner.prompts.len(), 3);
    assert_eq!(inner.specs[1].policy, "approve-all");
    assert_eq!(inner.specs[2].policy, "ask");
    assert_eq!(inner.steers.len(), 1);
    drop(inner);
    let owner = h.owner.lock().unwrap();
    let answer_ids: Vec<_> = owner
        .ops
        .iter()
        .filter_map(|(_, op)| match op {
            cmux_conversation::Op::MessageSend { answers, .. } => Some(answers.clone()),
            _ => None,
        })
        .collect();
    assert_eq!(answer_ids.len(), 2, "{answer_ids:?}");
    assert!(answer_ids[0].contains(&correction.id));
    assert!(!answer_ids[0].contains(&report));
    assert_eq!(answer_ids[1], [report]);
}

#[test]
fn a_threaded_correction_while_settling_cannot_promote_a_queued_report() {
    let mut h = Harness::new(default_script());
    h.agents.hold(true);
    h.connect();
    relay_update(&mut h, "RELAY-SETTLING-116");
    let correction = threaded_correction(&mut h);
    h.step_to_prompts(1);
    let first = prompt_text(&h, 0);
    assert!(!first.contains("RELAY-SETTLING-116"), "{first}");
    assert!(first.contains("replying to") && first.contains("correct my direction"));
    assert!(
        !h.log()
            .iter()
            .any(|(_, text)| text.contains("RELAY-SETTLING-116"))
    );
    assert_eq!(
        h.brain.state().turn.as_ref().unwrap().answers,
        [correction.id]
    );
    h.agents.hold(false);
    h.settle_posts();
    assert!(prompt_text(&h, 1).contains("RELAY-SETTLING-116"));
    let inner = h.agents.inner.lock().unwrap();
    assert_eq!(inner.prompts.len(), 2);
    assert_eq!(inner.specs[0].policy, "approve-all");
    assert_eq!(inner.specs[1].policy, "ask");
}

#[test]
fn native_tool_boundaries_leave_an_incoming_report_for_its_own_turn() {
    use optchat_chief::brain::Input;
    let mut h = family_harness("claude", "claude");
    running(&mut h, "owner started a command");
    relay_update(&mut h, "private report for later");
    let report = h.owner.lock().unwrap().messages.last().unwrap().id.clone();
    let key = h.brain.state().turn.as_ref().unwrap().key.clone();
    for _ in 0..2 {
        let (reply, rx) = std::sync::mpsc::channel();
        h.brain.step(Input::Boundary {
            key: key.clone(),
            reply,
        });
        assert!(rx.recv().unwrap().is_empty());
        assert!(
            !h.brain
                .state()
                .turn
                .as_ref()
                .unwrap()
                .answers
                .contains(&report)
        );
        assert!(
            !h.log()
                .iter()
                .any(|(_, s)| s.contains("private report for later"))
        );
    }
    h.agents.hold(false);
    h.settle_posts();
    let inner = h.agents.inner.lock().unwrap();
    assert_eq!(inner.prompts.len(), 2);
    assert_eq!(inner.specs[0].policy, "approve-all");
    assert_eq!(inner.specs[1].policy, "ask");
    assert_eq!(h.brain.state().last_answers, [report]);
}

#[test]
fn the_next_bounded_acp_write_includes_corrections_on_both_sides_of_a_relay() {
    use optchat_chief::brain::Input;
    for first_report in [false, true] {
        let (mut h, _) = codex_waiting_for_receipt(false);
        if first_report {
            relay_update(&mut h, "WAITING-116");
            h.brain.step(Input::SpawnStartNote {
                text: "FIRST-NOTE-116".into(),
            });
        }
        h.say("user_local", "GO-AHEAD-116");
        relay_update(&mut h, "LATER-116");
        h.brain.step(Input::SpawnStartNote {
            text: "LAST-NOTE-116".into(),
        });
        h.say("user_local", "CANCEL-116");
        assert_eq!(h.agents.inner.lock().unwrap().steers.len(), 1);
        h.brain.step(Input::Steered {
            id: 1,
            result: Ok(()),
        });
        h.agents.wait_steers(2);
        let write = serde_json::to_string(&h.agents.inner.lock().unwrap().steers[1]).unwrap();
        assert!(
            write.contains("GO-AHEAD-116") && write.contains("CANCEL-116"),
            "{write}"
        );
        assert!(write.find("GO-AHEAD-116") < write.find("CANCEL-116"));
        assert!(
            !write.contains("LATER-116")
                && !write.contains("WAITING-116")
                && !write.contains("NOTE-116"),
            "{write}"
        );
        h.agents.hold(false);
        h.settle_posts();
        let inner = h.agents.inner.lock().unwrap();
        assert_eq!(inner.steers.len(), 2);
        assert_eq!(inner.specs.last().unwrap().policy, "ask");
    }
}

#[test]
fn a_routine_note_cannot_push_two_fitting_owner_edits_over_the_steer_limit() {
    use optchat_chief::brain::Input;
    for before in [false, true] {
        let (mut h, _) = codex_waiting_for_receipt(false);
        let note = || Input::SpawnStartNote {
            text: "queued-routine-116".into(),
        };
        if before {
            h.brain.step(note());
        }
        let n = optchat_core::VIEW / 2 - 1;
        let a = "g".repeat(n);
        let b = "c".repeat(n);
        h.say("user_local", &a);
        h.say("user_local", &b);
        if !before {
            h.brain.step(note());
        }
        h.brain.step(Input::Steered {
            id: 1,
            result: Ok(()),
        });
        let inner = h.agents.inner.lock().unwrap();
        assert_eq!(inner.steers.len(), 2);
        let write = serde_json::to_value(&inner.steers[1]).unwrap();
        let body = write[1][0]["text"].as_str().unwrap();
        assert_eq!(body.len(), optchat_core::VIEW);
        assert!(body.starts_with(&a) && body.ends_with(&b));
        drop(inner);
        // The receipt opens another write for the note. Acknowledge it
        // before releasing the held adapter, which only has one turn.
        h.brain.step(Input::Steered {
            id: 2,
            result: Ok(()),
        });
        let inner = h.agents.inner.lock().unwrap();
        assert_eq!(inner.steers.len(), 3);
        let trailing = serde_json::to_value(&inner.steers[2]).unwrap();
        assert_eq!(trailing[1][0]["text"], "queued-routine-116");
        drop(inner);
        h.brain.step(Input::Steered {
            id: 3,
            result: Ok(()),
        });
        h.agents.hold(false);
        h.settle_posts();
        assert_eq!(
            h.log()
                .iter()
                .filter(|(_, text)| text.contains("queued-routine-116"))
                .count(),
            1
        );
    }
}
