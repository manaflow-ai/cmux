//! Exercise the conversation owner's real operation validator. The fake
//! records sent operations and by itself accepts malformed deliveries.
use super::*;

fn accepted(chat: &str, pair: &(String, Op), history: &[cmux_conversation::Message]) {
    use cmux_conversation::{CreateRequest, OpRequest};
    let participants = summary().participants;
    let actor = participants[1].id.as_str();
    let now = "2026-12-18T12:00:01.000Z";
    let head = cmux_conversation::create(&CreateRequest {
        id: chat,
        actor,
        title: "Chief",
        participants: &participants,
        now,
    })
    .unwrap();
    let (key, op) = pair;
    let Op::MessageSend {
        reply_to,
        thread_root,
        ..
    } = op
    else {
        return;
    };
    let target = |id: &str| history.iter().find(|m| m.id == id);
    let request = OpRequest {
        actor,
        idempotency_key: key,
        op,
        now,
        new_message_id: "delivered",
        target: None,
        reply_target: reply_to
            .as_ref()
            .and_then(|parent| target(&parent.message_id)),
        thread_target: thread_root.as_deref().and_then(target),
        last_message: None,
    };
    if let Err(e) = cmux_conversation::apply(&head, &request) {
        panic!("Owner rejected {key}: {e:?}");
    }
}

#[test]
fn a_large_batch_of_silent_relays_each_gets_one_accepted_receipt() {
    large_batch(false);
}

#[test]
fn a_full_retry_followed_by_a_correction_gets_one_visible_answer() {
    large_batch(true);
}

fn large_batch(retry: bool) {
    use optchat_chief::state::{Awaiting, Resume};
    let dir = tempfile::tempdir().unwrap();
    let mut state = HostState {
        conversation: Some(CONV.to_owned()),
        ..Default::default()
    };
    let mut ids: Vec<_> = (1..=cmux_conversation::MAX_ANSWERS + usize::from(!retry))
        .map(|n| format!("waiting-{n:03}"))
        .collect();
    if retry {
        for (n, id) in ids.iter().enumerate() {
            state.awaiting.push(Awaiting {
                id: id.clone(),
                seq: n as u64 + 1,
                preview: "Check status".into(),
                sender_checked: true,
                retry_requires_approval: Some(false),
                due_ms: Some(1_900_000_000_000),
                ..Default::default()
            });
        }
    } else {
        state.relay_waiters = ids.iter().map(|id| (id.clone(), CONV.to_owned())).collect();
        state.open_answers = ids.clone();
        state.resumes.push(Resume {
            conversation: Some(CONV.to_owned()),
            answers: ids.clone(),
            messages: vec!["Pending relay acknowledgements".into()],
            ..Default::default()
        });
    }
    StateFile::new(&dir.path().join("host.json"))
        .save(&state)
        .unwrap();
    let owner = std::sync::Arc::new(std::sync::Mutex::new(Owner {
        summary: Some(summary()),
        ..Default::default()
    }));
    let script = if retry { default_script() } else { no_reply() };
    let mut h = Harness::in_dir(dir, script, owner);
    h.agents.inner.lock().unwrap().steering = true;
    h.agents.hold(retry);
    h.connect();
    if retry {
        h.brain.fire_reply_checks_at(u64::MAX / 2);
        h.step_to_prompts(1);
        wait_for_registration(&mut h);
        let correction = h.say("user_local", "And include Tuesday.");
        ids.push(correction.id);
        h.agents.wait_steers(1);
    }
    release(&mut h);
    let owner = h.owner.lock().unwrap();
    let mut seen = Vec::new();
    let mut visible = 0;
    for pair in &owner.ops {
        if let Op::MessageSend { answers, parts, .. } = &pair.1 {
            if answers.is_empty() {
                continue;
            }
            accepted(CONV, pair, &owner.messages);
            visible += usize::from(parts.iter().any(|p| matches!(p, Part::Text { .. })));
            seen.extend(answers.iter().cloned());
        }
    }
    assert_eq!(visible, usize::from(retry));
    ids.sort();
    seen.sort();
    assert_eq!(seen, ids);
    assert!(h.brain.state().relay_waiters.is_empty());
    assert!(h.brain.awaiting_replies().is_empty());
}

#[test]
fn a_delayed_nested_result_after_restart_keeps_both_kinds_of_reply_in_its_thread() {
    delayed_side(true, false, false);
}

#[test]
fn a_direct_message_report_does_not_send_its_update_to_home() {
    delayed_side(false, false, false);
}

#[test]
fn a_top_level_quote_does_not_inherit_the_quoted_messages_root() {
    delayed_side(false, true, false);
}

#[test]
fn a_group_report_keeps_the_original_top_level_message_as_root() {
    delayed_side(false, false, true);
}

fn delayed_side(nested: bool, quote: bool, group: bool) {
    use optchat_chief::state::{SpawnRecord, SubRecord, SubStatus};
    let mut h = Harness::new(no_reply());
    h.connect();
    h.add_side(SIDE, "user_local");
    let root = h.post_side(SIDE, "user_local", "Parent task");
    let parent = h.post_side(SIDE, "user_local", "@Chief Nested task");
    {
        let mut owner = h.owner.lock().unwrap();
        let store = owner.stores.get_mut(SIDE).unwrap();
        if group {
            let mut extra = store.summary.participants[0].clone();
            extra.id = "user_bob".into();
            extra.display_name = "Bob".into();
            store.summary.participants.push(extra);
        }
        let last = &mut store.messages[1];
        if group {
            // The wake rule uses a real mention range, not the text.
            let Part::Text { runs, .. } = &mut last.parts[0] else {
                unreachable!()
            };
            *runs = Some(vec![cmux_conversation::TextRun {
                start: 0,
                length: 6,
                mention: Some("agent_mux".into()),
                link: None,
            }]);
        }
        if nested {
            last.thread_root = Some(root.id.clone());
        }
        if quote || nested {
            last.reply_to = Some(PartRef {
                message_id: root.id.clone(),
                part_index: 0,
            });
        }
    }
    h.wake(&[(SIDE, parent.seq)]);
    h.settle_posts();
    assert!(h.log().iter().any(|(_, line)| line.contains("Nested task")));
    let mut state = h.brain.state().clone();
    let run = "side-run";
    let answers = vec![parent.id.clone()];
    state.spawns.insert(
        "batch".into(),
        SpawnRecord {
            conversation: Some(SIDE.into()),
            turn: Some(run.into()),
            answers: answers.clone(),
            subs: vec![SubRecord {
                id: "a1".into(),
                status: SubStatus::Done,
                answers,
                report: Some("side-only result".into()),
                report_run: Some((SIDE.into(), run.into())),
                ..Default::default()
            }],
            ..Default::default()
        },
    );
    StateFile::new(&h.dir.path().join("host.json"))
        .attach(h.chat.clone())
        .save(&state)
        .unwrap();
    let mut h = restart_with(h, default_script());
    h.agents.hold(true);
    h.connect();
    h.step_to_prompts(1);
    wait_for_registration(&mut h);
    let (reply, rx) = channel();
    h.brain.step(Input::Send {
        call: optchat_chief::tools::SendCall {
            text: Some("Private progress.".into()),
            reply_to: None,
            attachments: vec![],
            long: false,
            delay_seconds: None,
        },
        reply,
    });
    rx.try_recv().unwrap().unwrap();
    release(&mut h);
    if quote {
        let route = h
            .brain
            .state()
            .report_routes
            .values()
            .find(|route| route.message.as_ref() == Some(&parent.id))
            .unwrap();
        assert_eq!(route.root.as_ref(), Some(&parent.id));
    }
    let owner = h.owner.lock().unwrap();
    let store = &owner.stores[SIDE];
    let mut count = 0;
    for pair in &store.ops {
        if let Op::MessageSend {
            parts,
            reply_to,
            thread_root,
            ..
        } = &pair.1
        {
            if !parts.iter().any(|p| matches!(p, Part::Text { .. })) {
                continue;
            }
            accepted(SIDE, pair, &store.messages);
            let expected = if group {
                Some(&parent.id)
            } else {
                nested.then_some(&root.id)
            };
            assert_eq!(thread_root.as_ref(), expected);
            assert_eq!(
                reply_to.as_ref().map(|p| &p.message_id),
                (group || nested).then_some(&parent.id)
            );
            count += 1;
        }
    }
    assert_eq!(count, 2, "side only: {:?}", store.ops);
    assert!(!owner.ops.iter().any(|(_,op)|matches!(op,Op::MessageSend{parts,..} if parts.iter().any(|p|matches!(p,Part::Text{..})))));
}
