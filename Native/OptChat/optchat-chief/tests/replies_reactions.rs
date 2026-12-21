//! Replies and reactions (plans/cmux-next/chief-replies-reactions-DESIGN.md,
//! Lawrence 2026-10-20: "I send a message and I should reply to that specific
//! message"): a Chief reply goes into the thread of the message it answers
//! when it no longer sits right under it, and the Chief can react to a
//! message or reply in its thread with its `react` and `reply` tools.

mod common;

use std::sync::Arc;
use std::time::Duration;

use cmux_conversation::{Op, Part, PartRef, ReactionKind, Tapback};
use common::*;
use optchat_chief::brain::Input;
use optchat_chief::state::{SpawnRecord, SubRecord, SubStatus};
use optchat_chief::subagents::{Spawner, SubagentSettings};
use optchat_chief::tools::Orchestrator;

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

/// Runs `f` on its own thread while the brain takes its inputs.
fn run<T: Send + 'static>(h: &mut Harness, f: impl FnOnce() -> T + Send + 'static) -> T {
    let worker = std::thread::spawn(f);
    while !worker.is_finished() {
        if let Ok(input) = h.rx.recv_timeout(Duration::from_millis(10)) {
            h.brain.step(input);
        }
    }
    worker.join().unwrap()
}

/// The `message.send` ops whose text starts with `prefix`: (key, reply_to, thread_root).
fn sends_starting(h: &Harness, prefix: &str) -> Vec<(String, Option<PartRef>, Option<String>)> {
    h.owner
        .lock()
        .unwrap()
        .ops
        .iter()
        .filter_map(|(key, op)| match op {
            Op::MessageSend {
                parts,
                reply_to,
                thread_root,
                ..
            } => match parts.first() {
                Some(Part::Text { text, .. }) if text.starts_with(prefix) => {
                    Some((key.clone(), reply_to.clone(), thread_root.clone()))
                }
                _ => None,
            },
            _ => None,
        })
        .collect()
}

/// A turn is running for `text`, held at the fake agent.
fn running(h: &mut Harness, text: &str) {
    h.agents.hold(true);
    h.connect();
    h.say("user_local", text);
    while h.agents.inner.lock().unwrap().prompts.is_empty() {
        h.poll_step();
    }
}

fn finish(h: &mut Harness) {
    h.agents.hold(false);
    h.agents.release();
    h.settle_posts();
}

/// The view line id of conversation message `seq`.
fn line_of(h: &Harness, seq: u64) -> u64 {
    h.chat
        .logged_id(&format!("{CONV}#{seq}"))
        .expect("the message is in the log")
}

#[test]
fn a_reply_right_under_its_message_stays_at_the_top_level() {
    let mut h = Harness::new(default_script());
    h.connect();
    h.say("user_local", "hi");
    h.settle_posts();
    let replies = sends_starting(&h, "answer");
    assert_eq!(replies.len(), 1, "{replies:?}");
    assert_eq!(replies[0].1, None, "no reply_to: {replies:?}");
    assert_eq!(replies[0].2, None, "no thread: {replies:?}");
}

#[test]
fn a_late_reply_goes_into_the_thread_of_the_message_it_answers() {
    let mut h = Harness::new(default_script());
    running(&mut h, "check the nightly");
    // Something else lands in the conversation while the turn works.
    h.brain.step(Input::Notice {
        key: "notice-1".into(),
        text: "a notice".into(),
    });
    finish(&mut h);
    let replies = sends_starting(&h, "answer");
    assert_eq!(replies.len(), 1, "{replies:?}");
    assert_eq!(
        replies[0].2.as_deref(),
        Some("msg_1"),
        "threaded under the message it answers: {replies:?}"
    );
    assert_eq!(
        replies[0].1.as_ref().map(|r| r.message_id.as_str()),
        Some("msg_1"),
        "{replies:?}"
    );
}

#[test]
fn replies_thread_always_threads_even_a_reply_right_under_its_message() {
    let mut h = Harness::new(default_script());
    h.brain
        .set_setting("replies.thread", "always")
        .expect("replies.thread is a setting");
    h.connect();
    h.say("user_local", "hi");
    h.settle_posts();
    let replies = sends_starting(&h, "answer");
    assert_eq!(replies[0].2.as_deref(), Some("msg_1"), "{replies:?}");
}

#[test]
fn replies_thread_never_keeps_a_late_reply_at_the_top_level() {
    let mut h = Harness::new(default_script());
    h.brain
        .set_setting("replies.thread", "never")
        .expect("replies.thread is a setting");
    running(&mut h, "check the nightly");
    h.brain.step(Input::Notice {
        key: "notice-1".into(),
        text: "a notice".into(),
    });
    finish(&mut h);
    let replies = sends_starting(&h, "answer");
    assert_eq!(replies[0].2, None, "{replies:?}");
}

#[test]
fn a_reply_to_a_message_inside_a_thread_goes_into_that_thread() {
    let mut h = Harness::new(default_script());
    h.brain
        .set_setting("replies.thread", "always")
        .expect("replies.thread is a setting");
    h.connect();
    h.say("user_local", "root");
    h.settle_posts();
    // The user answers in the thread of msg_1.
    let m = {
        let mut owner = h.owner.lock().unwrap();
        let seq = owner.messages.len() as u64 + 1;
        let mut m = message(seq, "user_local", "and this too");
        m.thread_root = Some("msg_1".into());
        m.reply_to = Some(PartRef {
            message_id: "msg_1".into(),
            part_index: 0,
        });
        owner.messages.push(m.clone());
        m
    };
    h.brain
        .step(Input::from(optchat_chief::daemon::DaemonEvent::Changed {
            conversation: CONV.into(),
            change: cmux_conversation::Change::Message { message: m.clone() },
        }));
    h.settle_posts();
    let replies = sends_starting(&h, "answer");
    let last = replies.last().unwrap();
    assert_eq!(
        last.2.as_deref(),
        Some("msg_1"),
        "the thread's root: {replies:?}"
    );
    assert_eq!(
        last.1.as_ref().map(|r| r.message_id.clone()),
        Some(m.id),
        "the parent is the message it answers: {replies:?}"
    );
}

#[test]
fn a_thread_the_owner_refuses_falls_back_to_the_top_level() {
    let mut h = Harness::new(default_script());
    h.brain
        .set_setting("replies.thread", "always")
        .expect("replies.thread is a setting");
    h.owner
        .lock()
        .unwrap()
        .rejects
        .push_back(Some("invalid_thread_root".into()));
    h.connect();
    h.say("user_local", "hi");
    h.settle_posts();
    let replies = sends_starting(&h, "answer");
    assert_eq!(replies.len(), 2, "refused once, then sent: {replies:?}");
    assert!(replies[1].0.ends_with(":top"), "{replies:?}");
    assert_eq!(replies[1].1, None, "{replies:?}");
    assert_eq!(replies[1].2, None, "{replies:?}");
}

#[test]
fn react_puts_a_tapback_on_the_named_message_and_ack_is_a_like() {
    let mut h = Harness::new(default_script());
    h.connect();
    h.say("user_local", "thanks");
    h.settle_posts();
    let line = line_of(&h, 1);
    let sp = spawner(&h);
    let answer = run(&mut h, move || sp.react(line, "ack")).expect("react answers");
    assert!(
        answer.starts_with("outcome: done") || answer.starts_with("outcome: queued"),
        "{answer}"
    );
    let reactions: Vec<(String, ReactionKind)> = h
        .owner
        .lock()
        .unwrap()
        .ops
        .iter()
        .filter_map(|(_, op)| match op {
            Op::ReactionAdd {
                message_id,
                reaction,
                ..
            } => Some((message_id.clone(), reaction.clone())),
            _ => None,
        })
        .collect();
    assert_eq!(
        reactions,
        vec![("msg_1".to_owned(), ReactionKind::Tapback(Tapback::Like))]
    );
    // Again: a noop, not a second op.
    let sp = spawner(&h);
    let again = run(&mut h, move || sp.react(line, "like")).expect("react answers");
    assert!(again.starts_with("outcome: noop"), "{again}");
}

#[test]
fn react_refuses_a_line_that_is_not_a_conversation_message() {
    let mut h = Harness::new(default_script());
    h.connect();
    h.say("user_local", "hi");
    h.settle_posts();
    // The last line is the turn's own (its reply or tool lines), not a user message.
    let last = h.chat.status().messages - 1;
    let sp = spawner(&h);
    let refused = run(&mut h, move || sp.react(last, "love"));
    assert!(refused.is_err(), "{refused:?}");
    let sp = spawner(&h);
    let unknown = run(&mut h, move || sp.react(0, "wink"));
    assert!(unknown.unwrap_err().contains("no reaction"));
}

#[test]
fn reply_posts_now_in_the_thread_of_the_named_message() {
    let mut h = Harness::new(default_script());
    h.connect();
    h.say("user_local", "two asks: the build and the docs");
    h.settle_posts();
    let line = line_of(&h, 1);
    let sp = spawner(&h);
    let answer = run(&mut h, move || sp.reply(line, "The build is green.")).expect("reply answers");
    assert!(
        answer.starts_with("outcome: done") || answer.starts_with("outcome: queued"),
        "{answer}"
    );
    h.settle_posts();
    let replies = sends_starting(&h, "The build is green.");
    assert_eq!(replies.len(), 1, "{replies:?}");
    assert_eq!(replies[0].2.as_deref(), Some("msg_1"), "{replies:?}");
    assert_eq!(
        replies[0].1.as_ref().map(|r| r.message_id.as_str()),
        Some("msg_1")
    );
}

#[test]
fn no_reply_posts_nothing_in_the_chief_dm() {
    let mut h = Harness::new(Box::new(|_, _| {
        vec![
            serde_json::json!({"dir": "mux", "kind": "turn_started", "msg": {}}),
            update(
                "agent_message_chunk",
                serde_json::json!({"content": {"type": "text", "text": "NO_REPLY"}}),
            ),
            serde_json::json!({"dir": "mux", "kind": "turn_end", "msg": {}}),
        ]
    }));
    h.connect();
    h.say("user_local", "ok thanks");
    h.settle_posts();
    assert!(sends_starting(&h, "NO_REPLY").is_empty(), "nothing posted");
}

#[test]
fn a_subagent_works_for_the_message_its_tell_was_for() {
    let record = SpawnRecord {
        answers: vec!["msg_1".into()],
        subs: vec![
            SubRecord {
                id: "a1".into(),
                status: SubStatus::Running,
                ..SubRecord::default()
            },
            SubRecord {
                id: "a2".into(),
                status: SubStatus::Running,
                answers: vec!["msg_5".into()],
                ..SubRecord::default()
            },
        ],
        ..SpawnRecord::default()
    };
    assert!(
        record.working_for("msg_1"),
        "a1 still works for the spawn's message"
    );
    assert!(record.working_for("msg_5"), "a2 was told for msg_5");
    let mut done = record.clone();
    done.subs[0].status = SubStatus::Reported;
    assert!(!done.working_for("msg_1"), "a2 works for msg_5, not msg_1");
}

/// The user (2026-10-20): Chief reacts with 👍 ❤️ 😂 ‼️ ❓ "and any emoji". The iMessage tapback
/// emoji map to their tapbacks; any other single emoji is an emoji reaction.
#[test]
fn react_takes_tapback_emoji_and_any_other_emoji() {
    let mut h = Harness::new(default_script());
    h.connect();
    h.say("user_local", "shipped it");
    h.settle_posts();
    let line = line_of(&h, 1);
    for reaction in ["😂", "‼️", "❓", "🔥"] {
        let sp = spawner(&h);
        let answer = run(&mut h, move || sp.react(line, reaction)).expect("react answers");
        assert!(answer.starts_with("outcome: done"), "{reaction}: {answer}");
    }
    let reactions: Vec<ReactionKind> = h
        .owner
        .lock()
        .unwrap()
        .ops
        .iter()
        .filter_map(|(_, op)| match op {
            Op::ReactionAdd { reaction, .. } => Some(reaction.clone()),
            _ => None,
        })
        .collect();
    assert_eq!(
        reactions,
        vec![
            ReactionKind::Tapback(Tapback::Laugh),
            ReactionKind::Tapback(Tapback::Emphasize),
            ReactionKind::Tapback(Tapback::Question),
            ReactionKind::Emoji("🔥".to_owned()),
        ]
    );
    // The same emoji again is a noop; words that are no reaction stay refused.
    let sp = spawner(&h);
    let again = run(&mut h, move || sp.react(line, "🔥")).expect("react answers");
    assert!(again.starts_with("outcome: noop"), "{again}");
    let sp = spawner(&h);
    assert!(
        run(&mut h, move || sp.react(line, "wink"))
            .unwrap_err()
            .contains("no reaction")
    );
    let sp = spawner(&h);
    assert!(
        run(&mut h, move || sp.react(line, "🔥 🔥"))
            .unwrap_err()
            .contains("no reaction")
    );
}

/// The user's own tapback on a Chief reply (Lawrence 2026-10-21, "chief
/// needs to be able to send reactions"; a416): the update reaches the Chief,
/// as a note that says who reacted, with what, to which reply, and the next
/// turn reads it. A replayed update logs it once; the Chief's own reaction
/// and a removed one log nothing.
#[test]
fn a_user_tapback_on_a_chief_reply_reaches_the_next_turn() {
    use cmux_conversation::{Change, Reaction};
    use optchat_chief::daemon::DaemonEvent;
    let mut h = Harness::new(default_script());
    h.connect();
    h.say("user_local", "hi");
    h.settle_posts();
    let mut reply = h
        .owner
        .lock()
        .unwrap()
        .messages
        .iter()
        .find(|m| m.author == "agent_mux")
        .cloned()
        .expect("the Chief replied");
    let reply_text = match &reply.parts[0] {
        Part::Text { text, .. } => text.clone(),
        _ => panic!("a text reply"),
    };
    let react = |reply: &mut cmux_conversation::Message, author: &str, kind: ReactionKind| {
        reply.reactions.push(Reaction {
            author: author.into(),
            part_index: 0,
            kind,
            at: "2026-10-21T18:00:00Z".into(),
        });
    };
    react(
        &mut reply,
        "user_local",
        ReactionKind::Tapback(Tapback::Love),
    );
    react(
        &mut reply,
        "agent_mux",
        ReactionKind::Tapback(Tapback::Like),
    );
    react(&mut reply, "user_local", ReactionKind::Emoji("🔥".into()));
    for _ in 0..2 {
        h.brain.step(Input::from(DaemonEvent::Changed {
            conversation: CONV.into(),
            change: Change::MessageUpdated {
                message: reply.clone(),
            },
        }));
    }
    let notes: Vec<String> = h
        .log()
        .into_iter()
        .filter(|(kind, text)| kind == "note" && text.starts_with("reaction "))
        .map(|(_, text)| text)
        .collect();
    let quoted = reply_text.lines().next().unwrap_or_default().to_owned();
    let who = h
        .owner
        .lock()
        .unwrap()
        .summary
        .as_ref()
        .and_then(|s| s.participants.iter().find(|p| p.id == "user_local"))
        .map(|p| p.display_name.clone())
        .filter(|n| !n.is_empty())
        .unwrap_or_else(|| "user_local".into());
    assert_eq!(
        notes,
        vec![
            format!("reaction ❤️ love from {who} on your message: {quoted}"),
            format!("reaction 🔥 from {who} on your message: {quoted}"),
        ],
        "one note per user reaction, none for the Chief's own"
    );
    h.say("user_local", "next");
    h.settle_posts();
    let prompts = h.agents.inner.lock().unwrap().prompts.clone();
    let next: String = prompts
        .last()
        .expect("a second turn")
        .iter()
        .map(|b| b["text"].as_str().unwrap_or_default())
        .collect();
    assert!(
        next.contains(&format!("reaction ❤️ love from {who} on your message")),
        "the next turn reads the tapback: {next}"
    );
}

#[test]
fn auto_threads_reply_to_specific_message_and_frames_parent_inline() {
    use cmux_conversation::Change;
    use optchat_chief::daemon::DaemonEvent;
    let mut h = Harness::new(default_script());
    h.connect();
    // An earlier Chief bubble (like the welcome message) + an unrelated later turn.
    let welcome = {
        let mut owner = h.owner.lock().unwrap();
        let seq = owner.messages.len() as u64 + 1;
        let m = message(
            seq,
            "agent_mux",
            "I run cmux for you. Ask me to send off agents.",
        );
        owner.messages.push(m.clone());
        m
    };
    h.brain.step(Input::from(DaemonEvent::Changed {
        conversation: CONV.into(),
        change: Change::Message {
            message: welcome.clone(),
        },
    }));
    let earlier_user = h.say("user_local", "what model r u");
    h.settle_posts();

    // User replies inline to the welcome bubble: under default `replies.thread = auto`,
    // the user's turn message itself names what it replies to, AND Chief's reply stays
    // inside welcome's thread even though it lands right below the user's reply.
    let elaborate = {
        let mut owner = h.owner.lock().unwrap();
        let seq = owner.messages.len() as u64 + 1;
        let mut m = message(seq, "user_local", "elaborate");
        m.reply_to = Some(PartRef {
            message_id: welcome.id.clone(),
            part_index: 0,
        });
        m.thread_root = Some(welcome.id.clone());
        owner.messages.push(m.clone());
        m
    };
    h.brain.step(Input::from(DaemonEvent::Changed {
        conversation: CONV.into(),
        change: Change::Message {
            message: elaborate.clone(),
        },
    }));
    h.settle_posts();

    let prompts = h.agents.inner.lock().unwrap().prompts.clone();
    let prompt_text: String = prompts
        .last()
        .expect("a turn ran for elaborate")
        .iter()
        .map(|b| b["text"].as_str().unwrap_or_default())
        .collect();
    assert!(
        prompt_text.contains(
            "[replying to #1 (Chief): I run cmux for you. Ask me to send off agents.] elaborate"
        ),
        "turn must carry inline reply parent on the user message: {prompt_text}"
    );
    let replies = sends_starting(&h, "answer");
    let last = replies.last().expect("Chief replied");
    assert_eq!(
        last.2.as_deref(),
        Some(welcome.id.as_str()),
        "Chief must stay in the replied-to thread under auto: {replies:?}"
    );
    assert_eq!(
        last.1.as_ref().map(|r| r.message_id.as_str()),
        Some(elaborate.id.as_str()),
        "Chief replies to the user's inline reply: {replies:?}"
    );

    // Replying inline to an earlier logged user message ALSO frames the parent inline
    // and keeps Chief's answer in that thread under `auto`.
    let follow_user = {
        let mut owner = h.owner.lock().unwrap();
        let seq = owner.messages.len() as u64 + 1;
        let mut m = message(seq, "user_local", "and what effort level");
        m.reply_to = Some(PartRef {
            message_id: earlier_user.id.clone(),
            part_index: 0,
        });
        m.thread_root = Some(earlier_user.id.clone());
        owner.messages.push(m.clone());
        m
    };
    h.brain.step(Input::from(DaemonEvent::Changed {
        conversation: CONV.into(),
        change: Change::Message {
            message: follow_user.clone(),
        },
    }));
    h.settle_posts();
    let prompts = h.agents.inner.lock().unwrap().prompts.clone();
    let prompt_text: String = prompts
        .last()
        .expect("a turn ran for follow_user")
        .iter()
        .map(|b| b["text"].as_str().unwrap_or_default())
        .collect();
    assert!(
        prompt_text.contains("what model r u] and what effort level"),
        "reply to a logged user message must also frame its parent inline: {prompt_text}"
    );
    let replies = sends_starting(&h, "answer");
    let last = replies.last().expect("Chief replied");
    assert_eq!(
        last.2.as_deref(),
        Some(earlier_user.id.as_str()),
        "Chief must stay in the user root's thread under auto: {replies:?}"
    );
}

#[test]
fn send_without_reply_to_stays_in_active_user_thread() {
    use cmux_conversation::Change;
    use optchat_chief::daemon::DaemonEvent;
    use optchat_chief::tools::SendCall;
    let mut h = Harness::new(default_script());
    h.connect();
    let root = h.say("user_local", "first question");
    h.settle_posts();

    // Hold the turn for an inline thread reply so Chief can call `send(text)` mid-turn.
    h.agents.hold(true);
    let threaded = {
        let mut owner = h.owner.lock().unwrap();
        let seq = owner.messages.len() as u64 + 1;
        let mut m = message(seq, "user_local", "i'm confused");
        m.reply_to = Some(PartRef {
            message_id: root.id.clone(),
            part_index: 0,
        });
        m.thread_root = Some(root.id.clone());
        owner.messages.push(m.clone());
        m
    };
    let before_prompts = h.agents.inner.lock().unwrap().prompts.len();
    h.brain.step(Input::from(DaemonEvent::Changed {
        conversation: CONV.into(),
        change: Change::Message {
            message: threaded.clone(),
        },
    }));
    while h.agents.inner.lock().unwrap().prompts.len() == before_prompts {
        h.poll_step();
    }
    let sp = spawner(&h);
    let answer = run(&mut h, move || {
        sp.send(SendCall {
            text: Some("Clarifying in-thread.".into()),
            ..SendCall::default()
        })
    })
    .expect("send answers");
    assert!(
        answer.starts_with("outcome: done") || answer.starts_with("outcome: queued"),
        "{answer}"
    );
    finish(&mut h);
    let sent = sends_starting(&h, "Clarifying in-thread.");
    assert_eq!(sent.len(), 1, "{sent:?}");
    assert_eq!(
        sent[0].2.as_deref(),
        Some(root.id.as_str()),
        "send without reply_to must stay in the active thread: {sent:?}"
    );
    assert_eq!(
        sent[0].1.as_ref().map(|r| r.message_id.as_str()),
        Some(threaded.id.as_str()),
        "send replies to the user's inline reply: {sent:?}"
    );
}

#[test]
fn reply_framing_sanitizes_brackets_and_marks_retracted_parent() {
    use cmux_conversation::Change;
    use optchat_chief::daemon::DaemonEvent;
    let mut h = Harness::new(default_script());
    h.connect();
    let parent = {
        let mut owner = h.owner.lock().unwrap();
        let seq = owner.messages.len() as u64 + 1;
        let m = message(seq, "agent_mux", "hello [fake]\nworld");
        owner.messages.push(m.clone());
        m
    };
    h.brain.step(Input::from(DaemonEvent::Changed {
        conversation: CONV.into(),
        change: Change::Message {
            message: parent.clone(),
        },
    }));
    let reply = {
        let mut owner = h.owner.lock().unwrap();
        let seq = owner.messages.len() as u64 + 1;
        let mut m = message(seq, "user_local", "explain");
        m.reply_to = Some(PartRef {
            message_id: parent.id.clone(),
            part_index: 0,
        });
        m.thread_root = Some(parent.id.clone());
        owner.messages.push(m.clone());
        m
    };
    h.brain.step(Input::from(DaemonEvent::Changed {
        conversation: CONV.into(),
        change: Change::Message { message: reply },
    }));
    h.settle_posts();
    let prompts = h.agents.inner.lock().unwrap().prompts.clone();
    let prompt_text: String = prompts
        .last()
        .expect("turn ran")
        .iter()
        .map(|b| b["text"].as_str().unwrap_or_default())
        .collect();
    assert!(
        prompt_text.contains("[replying to #1 (Chief): hello fake world] explain"),
        "brackets and newlines must be sanitized in inline header: {prompt_text}"
    );

    // Retracted parent renders as (retracted) rather than leaking text or claiming attachment.
    let retracted_parent = {
        let mut owner = h.owner.lock().unwrap();
        let seq = owner.messages.len() as u64 + 1;
        let mut m = message(seq, "agent_mux", "secret text");
        m.retracted_at = Some("2026-12-09T00:00:00Z".into());
        owner.messages.push(m.clone());
        m
    };
    let reply_retracted = {
        let mut owner = h.owner.lock().unwrap();
        let seq = owner.messages.len() as u64 + 1;
        let mut m = message(seq, "user_local", "what was that");
        m.reply_to = Some(PartRef {
            message_id: retracted_parent.id.clone(),
            part_index: 0,
        });
        m.thread_root = Some(retracted_parent.id.clone());
        owner.messages.push(m.clone());
        m
    };
    h.brain.step(Input::from(DaemonEvent::Changed {
        conversation: CONV.into(),
        change: Change::Message {
            message: reply_retracted,
        },
    }));
    h.settle_posts();
    let prompts = h.agents.inner.lock().unwrap().prompts.clone();
    let prompt_text: String = prompts
        .last()
        .expect("turn ran for retracted parent")
        .iter()
        .map(|b| b["text"].as_str().unwrap_or_default())
        .collect();
    assert!(
        prompt_text.contains("(retracted)] what was that"),
        "retracted parent must be labeled (retracted): {prompt_text}"
    );
    assert!(
        !prompt_text.contains("secret text"),
        "retracted parent text must not leak: {prompt_text}"
    );
}

#[test]
fn a_reply_to_an_agent_explicitly_addresses_only_that_waiter() {
    let mut h = Harness::new(default_script());
    h.agents.hold(true);
    h.connect();
    let mut m = message(1, "user_local", "Which build should I open?");
    m.client_msg_id = "agent~Basil~question~~xyz".into();
    let id = m.id.clone();
    h.owner.lock().unwrap().messages.push(m.clone());
    h.brain
        .step(Input::from(optchat_chief::daemon::DaemonEvent::Changed {
            conversation: CONV.into(),
            change: cmux_conversation::Change::Message { message: m },
        }));
    h.step_to_prompts(1);
    let line = line_of(&h, 1);
    let sp = spawner(&h);
    run(&mut h, move || sp.reply(line, "Open the blue build.")).unwrap();
    finish(&mut h);
    let owner = h.owner.lock().unwrap();
    let direct = owner.ops.iter().find_map(|(_, op)| match op {
        Op::MessageSend { reply_to: Some(parent), parts, answers, .. }
            if parent.message_id == id && matches!(parts.first(), Some(Part::Text { text, .. }) if text == "Open the blue build.") => Some(answers),
        _ => None,
    });
    assert_eq!(direct.unwrap(), &[id]);
}

fn explicit_answer(h: &mut Harness, target: Option<u64>, text: &str) -> Result<String, String> {
    let sp = spawner(h);
    let text = text.to_owned();
    run(h, move || {
        sp.send(optchat_chief::tools::SendCall {
            text: Some(text),
            reply_to: target,
            ..Default::default()
        })
    })
}

fn expect_one_answer(mut h: Harness) {
    finish(&mut h);
    let replies = sends_starting(&h, "answer 0");
    assert_eq!(
        replies.len(),
        1,
        "an acknowledged tool reply was echoed: {replies:?}"
    );
    assert!(replies[0].0.starts_with("send-") || replies[0].0.starts_with("reply-"));
    assert!(h.brain.state().awaiting.is_empty());
    let owner = h.owner.lock().unwrap();
    assert!(owner.ops.iter().any(|(_,op)|matches!(op,
        Op::MessageSend {parts,answers,..}
            if answers==&["msg_1"] && matches!(parts.as_slice(),[Part::Work {status:cmux_conversation::WorkStatus::Done,..}])
    )), "the request still needs its exact final receipt");
}

#[test]
fn a_tool_echo_of_the_accepted_send_is_a_receipt() {
    let mut h = Harness::new(default_script());
    running(&mut h, "Report the token.");
    explicit_answer(&mut h, None, "answer 0").unwrap();
    expect_one_answer(h);
}

#[test]
fn a_tool_echo_of_the_accepted_threaded_send_is_a_receipt() {
    let mut h = Harness::new(default_script());
    running(&mut h, "Report the token.");
    let one = line_of(&h, 1);
    explicit_answer(&mut h, Some(one), "answer 0").unwrap();
    expect_one_answer(h);
}

#[test]
fn a_tool_echo_of_the_accepted_reply_is_a_receipt() {
    let mut h = Harness::new(default_script());
    running(&mut h, "Report the token.");
    let one = line_of(&h, 1);
    let sp = spawner(&h);
    run(&mut h, move || sp.reply(one, "answer 0")).unwrap();
    expect_one_answer(h);
}

#[test]
fn a_tool_echo_after_refusal_still_posts_the_final() {
    let mut h = Harness::new(default_script());
    running(&mut h, "Report the token.");
    h.owner
        .lock()
        .unwrap()
        .rejects
        .push_back(Some("not_allowed".into()));
    let _ = explicit_answer(&mut h, None, "answer 0");
    finish(&mut h);
    assert!(
        sends_starting(&h, "answer 0")
            .iter()
            .any(|r| r.0.starts_with("turn:optchat:"))
    );
}

#[test]
fn a_tool_echo_for_a_different_message_never_swallows_the_final() {
    let mut h = Harness::new(default_script());
    h.connect();
    h.say("user_local", "first question");
    h.settle_posts();
    let one = line_of(&h, 1);
    h.agents.hold(true);
    h.say("user_local", "second question");
    h.step_to_prompts(2);
    explicit_answer(&mut h, Some(one), "answer 1").unwrap();
    finish(&mut h);
    assert_eq!(sends_starting(&h, "answer 1").len(), 2);
}

#[test]
fn a_tool_echo_after_a_failed_thread_cannot_cover_the_newer_question() {
    let mut h = Harness::new(default_script());
    h.connect();
    h.say("user_local", "first question");
    h.settle_posts();
    let one = line_of(&h, 1);
    h.agents.hold(true);
    h.say("user_local", "second question");
    h.step_to_prompts(2);
    h.owner
        .lock()
        .unwrap()
        .rejects
        .push_back(Some("invalid_thread_root".into()));
    explicit_answer(&mut h, Some(one), "answer 1").unwrap();
    finish(&mut h);
    let posts = sends_starting(&h, "answer 1");
    assert!(posts.iter().any(|p| p.0.ends_with(":top")), "{posts:?}");
    assert!(
        posts.iter().any(|p| p.0.starts_with("turn:optchat:")),
        "{posts:?}"
    );
    assert!(h.brain.state().awaiting.is_empty());
}

#[test]
fn a_tool_echo_on_a_new_turn_is_still_a_new_answer() {
    let mut h = Harness::new(Box::new(|_, blocks| default_script()(0, blocks)));
    running(&mut h, "First reading?");
    explicit_answer(&mut h, None, "answer 0").unwrap();
    finish(&mut h);
    h.say("user_local", "Second reading?");
    h.settle_posts();
    let posts = sends_starting(&h, "answer 0");
    assert_eq!(posts.len(), 2, "{posts:?}");
    assert!(posts[1].0.starts_with("turn:optchat:"));
}

#[test]
fn a_tool_echo_after_throttling_is_still_only_one_visible_message() {
    let mut h = Harness::new(default_script());
    running(&mut h, "What is the token?");
    h.owner
        .lock()
        .unwrap()
        .rejects
        .push_back(Some("agent_rate".into()));
    let state = explicit_answer(&mut h, None, "answer 0").unwrap();
    assert!(state.contains("queued"), "{state}");
    finish(&mut h);
    let owner = h.owner.lock().unwrap();
    let posts:Vec<_>=owner.ops.iter().filter(|(key,op)|key.starts_with("turn:optchat:") && matches!(op,Op::MessageSend {parts, ..} if matches!(parts.first(),Some(Part::Text{text,..}) if text=="answer 0"))).collect();
    assert!(posts.is_empty(), "{posts:?}");
    assert!(
        owner
            .messages
            .iter()
            .any(|m| m.client_msg_id.starts_with("send-")
                && matches!(m.parts.first(),Some(Part::Text{text,..}) if text=="answer 0"))
    );
    assert!(owner.ops.iter().any(|(_,op)|matches!(op,Op::MessageSend{parts,answers,..} if answers==&["msg_1"] && matches!(parts.first(),Some(Part::Work{status:cmux_conversation::WorkStatus::Done,..})))));
    assert!(h.brain.state().awaiting.is_empty());
}
