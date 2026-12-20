//! An unrelated relay or side chat cannot settle or reclassify Home work.

use super::*;
use optchat_chief::state::{AdoptedReply, Resume};
use optchat_chief::turn::Orphan;

fn restored(saved: HostState) -> Harness {
    let dir = tempfile::tempdir().unwrap();
    StateFile::new(&dir.path().join("host.json"))
        .save(&saved)
        .unwrap();
    let owner = std::sync::Arc::new(std::sync::Mutex::new(Owner {
        summary: Some(summary()),
        ..Default::default()
    }));
    Harness::in_dir(dir, no_reply(), owner)
}

#[test]
fn a_relay_only_answer_does_not_clear_the_owner_watchdog() {
    let mut h = Harness::new(Box::new(|i, _| {
        vec![
            json!({"dir":"mux","kind":"turn_started","msg":{}}),
            update(
                "agent_message_chunk",
                json!({"content":{"type":"text","text":if i==0 {"NO_REPLY"} else {"Answer for Basil."}}}),
            ),
            json!({"dir":"mux","kind":"turn_end","msg":{"stopReason":"end_turn"}}),
        ]
    }));
    h.connect();
    let person = h.say("user_local", "Where is my own build?");
    let relay = report(&mut h, "agent~Basil~question~~qa");
    h.settle_posts();
    assert_eq!(h.agents.inner.lock().unwrap().prompts.len(), 2);
    assert!(h.owner.lock().unwrap().ops.iter().any(|(_,op)|matches!(op, Op::MessageSend {answers,..} if answers==std::slice::from_ref(&relay))));
    assert!(
        h.brain
            .awaiting_replies()
            .iter()
            .any(|a| a.id == person.id && a.due_ms.is_some()),
        "the owner lost their retry"
    );
}

#[test]
fn a_silent_side_fyi_can_finish_while_home_still_has_a_correction() {
    let side = "conv_side";
    let saved = HostState {
        conversation: Some(CONV.into()),
        carry_answers: vec!["home".into()],
        carry_conversations: [("home".into(), CONV.into())].into(),
        relay_waiters: [("side_id".into(), side.into())].into(),
        resumes: vec![Resume {
            conversation: Some(side.into()),
            answers: vec!["side_id".into()],
            requires_approval: true,
            agent_fyi: true,
            messages: vec!["Report only".into()],
            ..Default::default()
        }],
        ..Default::default()
    };
    let mut h = restored(saved);
    h.add_side(side, "user_local");
    h.agents.inner.lock().unwrap().session_errors_once.push_back(
        "session/new: Harness pi cannot ask before tools, so a chat on it runs only under permission policy approve-all".into()
    );
    h.connect();
    h.settle_posts();
    let owner = h.owner.lock().unwrap();
    let ops = &owner.stores[side].ops;
    assert!(ops.iter().any(|(_,op)|matches!(op,Op::MessageSend {answers,parts,..} if answers == &["side_id"] && matches!(parts.as_slice(),[Part::Work{status:WorkStatus::Done,preview:None,..}]))),"{ops:?}");
    assert_eq!(h.brain.state().carry_answers, ["home"]);
}

#[test]
fn stopping_an_adopted_relay_retires_only_that_chats_waiter() {
    let saved = HostState {
        conversation: Some(CONV.into()),
        orphans: vec![Orphan {
            session: "adopted".into(),
            after: 2,
            owner_stopped: false,
        }],
        orphan_replies: [(
            "adopted".into(),
            AdoptedReply {
                answers: vec!["old".into()],
                requires_approval: true,
                ..Default::default()
            },
        )]
        .into(),
        relay_waiters: [
            ("old".into(), CONV.into()),
            ("new".into(), CONV.into()),
            ("side".into(), "conv_side".into()),
        ]
        .into(),
        ..Default::default()
    };
    let mut h = restored(saved);
    let (reply, answer) = std::sync::mpsc::channel();
    h.brain.step(optchat_chief::brain::Input::Stop { reply });
    assert_eq!(answer.try_recv().unwrap()["stopped"], true);
    let state = StateFile::new(&h.dir.path().join("host.json"))
        .attach(h.chat.clone())
        .load();
    assert!(state.orphans[0].owner_stopped);
    assert_eq!(
        state.relay_waiters,
        [
            ("new".into(), CONV.into()),
            ("side".into(), "conv_side".into())
        ]
        .into()
    );
}

#[test]
fn a_legacy_carried_relay_cannot_inherit_the_next_owners_permission() {
    // Hosts predating per-ID policy saved a superseded relay as a waiter
    // without setting either the aggregate floor or the per-ID floor.
    for relay in [false, true] {
        let mut saved = HostState {
            conversation: Some(CONV.into()),
            carry_answers: vec!["old".into()],
            carry_conversations: [("old".into(), CONV.into())].into(),
            ..Default::default()
        };
        if relay {
            saved.relay_waiters.insert("old".into(), CONV.into());
        }
        let mut h = restored(saved);
        h.connect();
        h.say("user_local", "What about my own task?");
        h.settle_posts();
        let policy = h.agents.inner.lock().unwrap().specs[0].policy.clone();
        assert_eq!(policy, if relay { "ask" } else { "approve-all" });
    }
}

#[test]
fn a_legacy_relay_already_in_a_resume_still_requires_approval() {
    for migrated in [true, false] {
        for waiter in [None, Some("conv_side"), Some(CONV)] {
            let mut saved = HostState {
                conversation: Some(CONV.into()),
                inbox_origins_migrated: migrated,
                resumes: vec![Resume {
                    answers: vec!["old".into(), "owner".into()],
                    messages: vec!["What about my own task?".into()],
                    ..Default::default()
                }],
                ..Default::default()
            };
            if let Some(chat) = waiter {
                saved.relay_waiters.insert("old".into(), chat.into());
            }
            let mut h = restored(saved);
            h.connect();
            h.settle_posts();
            let policy = h.agents.inner.lock().unwrap().specs[0].policy.clone();
            assert_eq!(
                policy,
                if waiter == Some(CONV) {
                    "ask"
                } else {
                    "approve-all"
                }
            );
        }
    }
}

#[test]
fn a_legacy_replacement_interrupted_before_resume_keeps_its_relay_policy() {
    use optchat_chief::state::{Item, PendingTurn};
    let mut h = restored(HostState {
        conversation: Some(CONV.into()),
        inbox_origins_migrated: true,
        relay_waiters: [("relay".into(), CONV.into())].into(),
        turn: Some(PendingTurn {
            key: "turn:optchat:owner".into(),
            conversation: Some(CONV.into()),
            items: vec![Item {
                seq: Some(1),
                ..Default::default()
            }],
            answers: vec!["relay".into(), "owner".into()],
            ..Default::default()
        }),
        ..Default::default()
    });
    h.connect();
    h.settle_posts();
    assert_eq!(h.agents.inner.lock().unwrap().specs[0].policy, "ask");
}
