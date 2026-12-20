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
fn a_refused_owner_correction_returns_after_the_older_relay() {
    replacement(false)
}

#[test]
fn a_withdrawn_owner_correction_returns_after_the_older_relay() {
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
    assert!(
        t.find("FIRST-116").unwrap() < t.find("SECOND-116").unwrap(),
        "{t}"
    );
    assert_eq!(
        h.brain.state().turn.as_ref().unwrap().answers.last(),
        Some(&owner.id)
    );
    h.settle_posts();
    let inner = h.agents.inner.lock().unwrap();
    assert_eq!(inner.specs.last().unwrap().policy, "ask");
    assert_eq!(inner.steers.len(), 1);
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
