//! The Chief's turn tools (plans/cmux-next/chief-tools-DESIGN.md; the user,
//! 2026-10-20: "you probably should have replied twice separately to the two
//! different messages ... a `send message` tool ... a `stop` tool call ...
//! another tool called `sleep`"): `send` posts one message now (text, files,
//! a thread), `stop` ends the turn with no final text, `sleep` ends it and
//! wakes the Chief later.

mod common;

use std::sync::{Arc, Mutex};
use std::time::Duration;

use cmux_conversation::{Op, Part, PartRef};
use common::*;
use optchat_chief::brain::{Input, Settings};
use optchat_chief::subagents::{Spawner, SubagentSettings};
use optchat_chief::tools::{Call, Orchestrator, SendCall, SleepCall};
use serde_json::json;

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

/// One `message.send` the owner took: (key, parts, reply_to, thread_root).
type Sent = (String, Vec<Part>, Option<PartRef>, Option<String>);

/// Every `message.send` the owner took.
fn sends(h: &Harness) -> Vec<Sent> {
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
            } => Some((
                key.clone(),
                parts.clone(),
                reply_to.clone(),
                thread_root.clone(),
            )),
            _ => None,
        })
        .collect()
}

fn texts(parts: &[Part]) -> String {
    parts
        .iter()
        .filter_map(|p| match p {
            Part::Text { text, .. } => Some(text.as_str()),
            _ => None,
        })
        .collect::<Vec<_>>()
        .join("\n")
}

/// The sends whose text contains `needle`, stepping the brain until one
/// lands (an attachment goes through the upload thread first).
fn wait_send(h: &mut Harness, needle: &str) -> Vec<Sent> {
    let deadline = std::time::Instant::now() + Duration::from_secs(10);
    loop {
        let found: Vec<_> = sends(h)
            .into_iter()
            .filter(|(_, parts, _, _)| {
                texts(parts).contains(needle)
                    || parts.iter().any(
                        |p| matches!(p, Part::Attachment { name, .. } if name.contains(needle)),
                    )
            })
            .collect();
        if !found.is_empty() {
            return found;
        }
        assert!(
            std::time::Instant::now() < deadline,
            "no send with {needle:?}: {:?}",
            sends(h)
        );
        if let Ok(input) = h.rx.recv_timeout(Duration::from_millis(20)) {
            h.brain.step(input);
        }
        if let Some(at) = h.brain.next_timer()
            && at <= std::time::Instant::now()
        {
            h.brain.on_timer();
        }
    }
}

/// The default script, except that the first turn never ends by itself: it
/// works until something stops it (here: the Chief's `stop` or `sleep`).
fn endless_first_turn() -> Script {
    let base = default_script();
    Box::new(move |turn, blocks| {
        let mut events = base(turn, blocks);
        if turn == 0 {
            events.pop();
        }
        events
    })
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

fn line_of(h: &Harness, seq: u64) -> u64 {
    h.chat
        .logged_id(&format!("{CONV}#{seq}"))
        .expect("the message is in the log")
}

fn send(text: &str) -> SendCall {
    SendCall {
        text: Some(text.to_owned()),
        ..SendCall::default()
    }
}

#[test]
fn turn_tools_send_posts_a_top_level_message_now_and_a_repeat_is_a_noop() {
    let mut h = Harness::new(default_script());
    running(&mut h, "two asks: the build and the docs");
    let sp = spawner(&h);
    let answer = run(&mut h, move || sp.send(send("The build is green."))).expect("send answers");
    assert!(answer.starts_with("outcome: done"), "{answer}");
    let posted = wait_send(&mut h, "The build is green.");
    assert_eq!(posted.len(), 1, "{posted:?}");
    assert_eq!(posted[0].2, None, "top level: {posted:?}");
    assert_eq!(posted[0].3, None, "top level: {posted:?}");
    let state = h.brain.state();
    let turn = state.turn.as_ref().unwrap();
    assert!(!turn.answers.is_empty());
    assert_eq!(
        turn.sent_progress.keys().cloned().collect::<Vec<_>>(),
        turn.answers
    );
    assert_eq!(turn.sent_progress.get(&turn.answers[0]), Some(&1));
    assert!(state.awaiting.is_empty());
    let sp = spawner(&h);
    let again = run(&mut h, move || sp.send(send("The build is green."))).expect("send answers");
    assert!(again.starts_with("outcome: noop"), "{again}");
    h.agents.hold(false);
    h.agents.release();
    h.settle_posts();
}

/// cmux#25634: `send` with `delay_seconds` posts nothing now; the owner
/// holds the message as the Chief's own `message.send` for that time
/// (`conversation-scheduled-v1`), a repeat is a noop, and a local file (whose
/// upload belongs to a live send) is refused before anything is queued.
#[test]
fn turn_tools_send_with_a_delay_queues_it_on_the_owner_and_posts_nothing_now() {
    let mut h = Harness::new(default_script());
    h.connect();
    h.say("user_local", "remind me about the standup in an hour");
    h.settle_posts();
    let before = sends(&h).len();
    let started = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap()
        .as_millis() as u64;
    let call = || SendCall {
        delay_seconds: Some(3_600),
        ..send("Standup starts now.")
    };
    let sp = spawner(&h);
    let first = call();
    let answer = run(&mut h, move || sp.send(first)).expect("send answers");
    assert!(answer.contains("scheduled sch_1"), "{answer}");
    let scheduled = h.owner.lock().unwrap().scheduled.clone();
    assert_eq!(scheduled.len(), 1, "{scheduled:?}");
    let (conversation, op, send_at_ms) = &scheduled[0];
    assert!(
        h.owner.lock().unwrap().is_main(conversation),
        "{conversation}"
    );
    let Op::MessageSend {
        client_msg_id,
        parts,
        ..
    } = op
    else {
        panic!("a message.send: {op:?}");
    };
    assert!(!client_msg_id.is_empty());
    assert_eq!(texts(parts), "Standup starts now.");
    assert!(
        (started + 3_600_000..started + 3_660_000).contains(send_at_ms),
        "an hour from now: {send_at_ms} vs {started}"
    );
    assert_eq!(sends(&h).len(), before, "nothing posted now");

    let sp = spawner(&h);
    let again = call();
    let repeat = run(&mut h, move || sp.send(again)).expect("send answers");
    assert!(repeat.starts_with("outcome: noop"), "{repeat}");
    assert_eq!(h.owner.lock().unwrap().scheduled.len(), 1);

    let report = h.dir.path().join("REPORT.pdf");
    std::fs::write(&report, b"%PDF-1.4 fake").unwrap();
    let sp = spawner(&h);
    let refused = run(&mut h, move || {
        sp.send(SendCall {
            attachments: vec![report.display().to_string()],
            delay_seconds: Some(600),
            ..send("the report, later")
        })
    });
    assert!(refused.is_err(), "{refused:?}");
    assert_eq!(h.owner.lock().unwrap().scheduled.len(), 1, "nothing queued");
    assert!(
        Call::parse("send", &json!({"text": "soon", "delay_seconds": 5})).is_err(),
        "under a minute is refused"
    );
}

#[test]
fn turn_tools_send_with_reply_to_goes_into_that_messages_thread() {
    let mut h = Harness::new(default_script());
    h.connect();
    h.say("user_local", "the build?");
    h.settle_posts();
    let line = line_of(&h, 1);
    let sp = spawner(&h);
    let call = SendCall {
        reply_to: Some(line),
        ..send("Green on every Mac mini.")
    };
    let answer = run(&mut h, move || sp.send(call)).expect("send answers");
    // Taken: posted now, or queued behind an upload or the gap.
    assert!(
        answer.starts_with("outcome: done") || answer.starts_with("outcome: queued"),
        "{answer}"
    );
    let posted = wait_send(&mut h, "Green on every Mac mini.");
    assert_eq!(posted[0].3.as_deref(), Some("msg_1"), "{posted:?}");
    assert_eq!(
        posted[0].2.as_ref().map(|r| r.message_id.as_str()),
        Some("msg_1")
    );
}

#[test]
fn turn_tools_send_attaches_any_file_and_refuses_a_missing_one() {
    let mut h = Harness::new(default_script());
    h.connect();
    h.say("user_local", "send me the report");
    h.settle_posts();
    let report = h.dir.path().join("REPORT.pdf");
    std::fs::write(&report, b"%PDF-1.4 fake").unwrap();
    let sp = spawner(&h);
    let call = SendCall {
        attachments: vec![report.display().to_string()],
        ..send("Here is the report.")
    };
    let answer = run(&mut h, move || sp.send(call)).expect("send answers");
    // Taken: posted now, or queued behind an upload or the gap.
    assert!(
        answer.starts_with("outcome: done") || answer.starts_with("outcome: queued"),
        "{answer}"
    );
    let posted = wait_send(&mut h, "REPORT.pdf");
    let parts = &posted[0].1;
    assert!(
        parts
            .iter()
            .any(|p| matches!(p, Part::Attachment { name, mime_type, .. }
            if name == "REPORT.pdf" && mime_type == "application/pdf")),
        "a pdf attachment part: {parts:?}"
    );
    assert!(texts(parts).contains("Here is the report."), "{parts:?}");

    let missing = h.dir.path().join("nope.png").display().to_string();
    let before = sends(&h).len();
    let sp = spawner(&h);
    let refused = run(&mut h, move || {
        sp.send(SendCall {
            attachments: vec![missing],
            ..send("and the screenshot")
        })
    });
    assert!(refused.is_err(), "{refused:?}");
    assert_eq!(sends(&h).len(), before, "nothing posted");
}

#[test]
fn turn_tools_send_delivers_sixty_four_explicit_attachments() {
    let mut h = Harness::new(default_script());
    h.connect();
    h.say("user_local", "send all the reports");
    h.settle_posts();
    let attachments: Vec<_> = (0..64)
        .map(|index| {
            let path = h.dir.path().join(format!("report-{index:02}.txt"));
            std::fs::write(&path, format!("report {index}")).unwrap();
            path.display().to_string()
        })
        .collect();
    let sp = spawner(&h);
    let answer = run(&mut h, move || {
        sp.send(SendCall {
            attachments,
            ..send("All 64 reports.")
        })
    })
    .unwrap();
    assert!(answer.contains("64 attachment(s)"), "{answer}");
    let posted = wait_send(&mut h, "report-63.txt");
    let names: Vec<_> = posted[0]
        .1
        .iter()
        .filter_map(|part| match part {
            Part::Attachment { name, .. } => Some(name.clone()),
            _ => None,
        })
        .collect();
    assert_eq!(
        names,
        (0..64)
            .map(|index| format!("report-{index:02}.txt"))
            .collect::<Vec<_>>()
    );
}

#[test]
fn turn_tools_send_keeps_originals_when_the_owner_refuses_link_cards() {
    struct NoPicture;
    impl optchat_chief::link_preview::Fetcher for NoPicture {
        fn fetch(
            &self,
            _: &str,
            _: std::time::Instant,
        ) -> Option<optchat_chief::link_preview::Fetched> {
            None
        }
    }
    let mut h = Harness::new(default_script());
    h.brain.set_previewer(Arc::new(NoPicture));
    h.connect();
    h.say("user_local", "send https://example.com/report and the file");
    h.settle_posts();
    let path = h.dir.path().join("original.pdf");
    std::fs::write(&path, b"%PDF original").unwrap();
    h.owner
        .lock()
        .unwrap()
        .rejects
        .push_back(Some("unsupported_link_preview".into()));
    let sp = spawner(&h);
    run(&mut h, move || {
        sp.send(SendCall {
            attachments: vec![path.display().to_string()],
            ..send("Here it is:\nhttps://example.com/report")
        })
    })
    .unwrap();
    let posted = wait_send(&mut h, "original.pdf");
    assert_eq!(posted.len(), 2, "card attempt and text retry: {posted:?}");
    let owner = h.owner.lock().unwrap();
    let delivered = &owner.messages.last().unwrap().parts;
    assert!(
        delivered
            .iter()
            .any(|part| matches!(part, Part::Attachment { name, .. } if name == "original.pdf")),
        "{delivered:?}"
    );
    assert!(
        !delivered
            .iter()
            .any(|part| matches!(part, Part::LinkPreview { .. })),
        "{delivered:?}"
    );
    assert!(texts(delivered).contains("https://example.com/report"));
}

/// The user, 2026-10-26: a screenshot whose upload the owner refused showed
/// in Home as the text "!alarm-fired-100542Z.png". A file that does not
/// upload goes as a link to it (a file chip Home can open), never as image
/// syntax Home will not draw.
#[test]
fn turn_tools_send_a_refused_upload_goes_as_a_file_link() {
    let mut h = Harness::new(default_script());
    h.connect();
    h.say("user_local", "send me the screenshot");
    h.settle_posts();
    h.owner.lock().unwrap().refuse_uploads = Some("chunk_too_large".into());
    let shot = h.dir.path().join("alarm[fired]\n.png");
    std::fs::write(&shot, b"\x89PNG fake").unwrap();
    let sp = spawner(&h);
    let call = SendCall {
        attachments: vec![shot.display().to_string()],
        ..send("The test alarm rang.")
    };
    let answer = run(&mut h, move || sp.send(call)).expect("send answers");
    // Taken: posted now, or queued behind an upload or the gap.
    assert!(
        answer.starts_with("outcome: done") || answer.starts_with("outcome: queued"),
        "{answer}"
    );
    let posted = wait_send(&mut h, "Attachment upload failed:");
    let text = texts(&posted[0].1);
    assert_eq!(
        text,
        format!(
            "The test alarm rang.\nAttachment upload failed: [alarm fired  .png]({})",
            url::Url::from_file_path(&shot).unwrap()
        ),
        "{posted:?}"
    );
}

#[test]
fn turn_tools_stop_ends_the_turn_with_no_final_text_and_no_failure() {
    let mut h = Harness::new(endless_first_turn());
    running(&mut h, "start the work");
    // A person's message gets words before stop (eval_replies.rs).
    let sp = spawner(&h);
    run(&mut h, move || sp.send(send("On it."))).expect("send answers");
    let sp = spawner(&h);
    let answer = run(&mut h, move || sp.stop_turn()).expect("stop answers");
    assert!(answer.starts_with("outcome: done"), "{answer}");
    // The tool acknowledges the stop before the runner dispatches it.
    // Releasing the fake first lets its normal completion win the race,
    // covered separately by assert_tool_stop_trace.
    h.agents.wait_cancels(1);
    h.agents.hold(false);
    h.settle_posts();
    assert!(
        !h.agents.inner.lock().unwrap().cancels.is_empty(),
        "the session was cancelled"
    );
    let all = sends(&h);
    assert!(
        all.iter().all(|(_, parts, _, _)| {
            let t = texts(parts);
            !t.contains("answer") && !t.contains("Checking") && !t.contains("turn failed")
        }),
        "no final text, no failure: {all:?}"
    );
    // The next message runs a normal turn: the stop did not stick.
    h.say("user_local", "and now?");
    h.settle_posts();
    assert!(
        sends(&h)
            .iter()
            .any(|(_, parts, _, _)| texts(parts).contains("answer")),
        "{:?}",
        sends(&h)
    );
}

/// The trace names a turn the Chief ended itself `stopped`, not `cancelled`:
/// counted as a cancel, 611 such turns read as 53% of Lawrence's turns failing
/// (Oct 20-26, chief_health.py).
#[test]
fn turn_tools_a_turn_the_chief_stops_is_traced_as_stopped_not_cancelled() {
    assert_tool_stop_trace(false);
}

#[test]
fn turn_tools_accepted_stop_is_traced_when_normal_completion_wins() {
    assert_tool_stop_trace(true);
}

fn assert_tool_stop_trace(normal_completion: bool) {
    let mut h = Harness::new(endless_first_turn());
    if normal_completion {
        // Force the harness to finish normally after the accepted stop,
        // regardless of whether the runner has sent cancellation yet.
        h.agents.inner.lock().unwrap().ignore_cancels = usize::MAX;
    }
    let traces = h.dir.path().join("traces");
    h.brain
        .set_trace(optchat_chief::trace::Trace::open(&traces, false).unwrap());
    running(&mut h, "start the work");
    let sp = spawner(&h);
    run(&mut h, move || sp.send(send("On it."))).expect("send answers");
    let sp = spawner(&h);
    let stopped = run(&mut h, move || sp.stop_turn()).expect("stop answers");
    assert!(stopped.contains("outcome: done"), "{stopped}");
    h.agents.hold(false);
    h.settle_posts();
    let ends: Vec<serde_json::Value> = std::fs::read_dir(&traces)
        .unwrap()
        .flatten()
        .flat_map(|e| {
            std::fs::read_to_string(e.path())
                .unwrap()
                .lines()
                .filter_map(|l| serde_json::from_str::<serde_json::Value>(l).ok())
                .collect::<Vec<_>>()
        })
        .filter(|e| e["ev"] == "turn.end")
        .collect();
    assert_eq!(ends.len(), 1, "{ends:?}");
    assert_eq!(ends[0]["status"], "stopped", "{}", ends[0]);
    assert!(
        ends[0]["error"].is_null(),
        "a stop is no error: {}",
        ends[0]
    );
}

#[test]
fn turn_tools_stop_outside_a_turn_is_a_noop() {
    let mut h = Harness::new(default_script());
    h.connect();
    let sp = spawner(&h);
    let answer = run(&mut h, move || sp.stop_turn()).expect("stop answers");
    assert!(answer.starts_with("outcome: noop"), "{answer}");
}

#[test]
fn turn_tools_sleep_ends_the_turn_and_wakes_the_chief_with_its_note() {
    let mut h = Harness::new(endless_first_turn());
    running(&mut h, "watch the nightly");
    let sp = spawner(&h);
    run(&mut h, move || sp.send(send("Watching it."))).expect("send answers");
    let sp = spawner(&h);
    let answer = run(&mut h, move || {
        sp.sleep(SleepCall {
            seconds: 600,
            note: Some("check nightly run 123".into()),
            until: None,
        })
    })
    .expect("sleep answers");
    assert!(answer.starts_with("outcome: done"), "{answer}");
    // The tool acknowledges the stop before the runner dispatches it.
    // Releasing the fake first lets its normal completion win the race,
    // covered separately by assert_tool_stop_trace.
    h.agents.wait_cancels(1);
    h.agents.hold(false);
    h.settle_posts();
    assert!(
        !h.agents.inner.lock().unwrap().cancels.is_empty(),
        "the session was cancelled"
    );
    let wakes = h.brain.pending_wakes();
    assert_eq!(wakes.len(), 1, "{wakes:?}");
    assert_eq!(wakes[0].note, "check nightly run 123");
    let prompts = h.agents.inner.lock().unwrap().prompts.len();
    // Not due yet: nothing happens.
    h.brain.fire_wakes_at(wakes[0].at_ms - 1);
    assert_eq!(h.brain.pending_wakes().len(), 1);
    // Due: a turn starts with the note.
    h.brain.fire_wakes_at(wakes[0].at_ms);
    h.settle_posts();
    assert!(h.brain.pending_wakes().is_empty());
    let inner = h.agents.inner.lock().unwrap();
    assert_eq!(inner.prompts.len(), prompts + 1, "the wake ran a turn");
    let last = serde_json::to_string(inner.prompts.last().unwrap()).unwrap();
    assert!(
        last.contains("[wake]") && last.contains("check nightly run 123"),
        "{last}"
    );
}

#[test]
fn turn_tools_sleep_until_event_is_dropped_when_a_message_comes_first() {
    let mut h = Harness::new(default_script());
    h.connect();
    h.say("user_local", "wait for a12");
    h.settle_posts();
    let sp = spawner(&h);
    run(&mut h, move || {
        sp.sleep(SleepCall {
            seconds: 1800,
            note: Some("a12 should have reported".into()),
            until: Some("event".into()),
        })
    })
    .expect("sleep answers");
    assert_eq!(h.brain.pending_wakes().len(), 1);
    h.say("user_local", "a12 says it is done");
    h.settle_posts();
    assert!(
        h.brain.pending_wakes().is_empty(),
        "a turn for a message replaced the wake"
    );
}

#[test]
fn spawn_place_parser_preserves_machine_names_and_checks_cloud_sizes() {
    for place in [
        "here",
        "local",
        "mac",
        "cloud",
        "cloud:small",
        "cloud:medium",
        "cloud:large",
        "design-mini",
    ] {
        let call = Call::parse(
            "spawn",
            &json!({"tasks": ["build a hello web page"], "place": format!(" {place} ")}),
        )
        .unwrap();
        assert!(matches!(call, Call::Spawn { place: Some(actual), .. } if actual == place));
    }
    let error = Call::parse(
        "spawn",
        &json!({"tasks": ["build it"], "place": "cloud:giant"}),
    )
    .unwrap_err();
    assert!(error.contains("no Cloud size giant"), "{error}");
    assert!(error.contains("small, medium, large"), "{error}");
}

#[test]
fn turn_tools_sleep_zero_clears_wakes_and_bounds_hold() {
    assert!(
        Call::parse("sleep", &json!({"seconds": 5})).is_err(),
        "under 30 s"
    );
    assert!(
        Call::parse("sleep", &json!({"seconds": 100000})).is_err(),
        "over 24 h"
    );
    assert!(
        Call::parse("sleep", &json!({"seconds": 0})).is_ok(),
        "0 clears"
    );
    assert!(
        Call::parse("sleep", &json!({"seconds": 60, "until": "never"})).is_err(),
        "until is time or event"
    );
    assert!(
        Call::parse("send", &json!({})).is_err(),
        "text or attachments"
    );
    let mut h = Harness::new(default_script());
    h.connect();
    let sp = spawner(&h);
    run(&mut h, move || {
        sp.sleep(SleepCall {
            seconds: 60,
            note: None,
            until: None,
        })
    })
    .unwrap();
    assert_eq!(h.brain.pending_wakes().len(), 1);
    let sp = spawner(&h);
    let cleared = run(&mut h, move || {
        sp.sleep(SleepCall {
            seconds: 0,
            note: None,
            until: None,
        })
    })
    .unwrap();
    assert!(cleared.contains("cleared"), "{cleared}");
    assert!(h.brain.pending_wakes().is_empty());
}

#[test]
fn turn_tools_the_chief_has_send_stop_and_sleep_and_a_subagent_does_not() {
    let names = |v: serde_json::Value| -> Vec<String> {
        v.as_array()
            .unwrap()
            .iter()
            .map(|t| t["name"].as_str().unwrap().to_owned())
            .collect()
    };
    let chief = names(optchat_chief::mcp::tool_list());
    for tool in ["send", "stop", "sleep"] {
        assert!(chief.contains(&tool.to_owned()), "{chief:?}");
    }
    let sub = names(optchat_chief::mcp::tools_for(true));
    for tool in ["send", "stop", "sleep"] {
        assert!(!sub.contains(&tool.to_owned()), "{sub:?}");
    }
}

/// The reply length gate (chief_kernel::replies): the first send of a turn
/// over `replies.maxWords` posts nothing and answers with its word count, so
/// Chief cuts it; the next send of that turn posts as is.
#[test]
fn turn_tools_send_refuses_the_first_long_reply_of_a_turn_then_posts_the_next() {
    let mut h = Harness::new(default_script());
    running(&mut h, "status?");
    let long = format!("{} end.", "word ".repeat(80));
    let sp = spawner(&h);
    let first = long.clone();
    let refused = run(&mut h, move || sp.send(send(&first))).expect_err("refused");
    assert!(
        refused.contains("80 words") || refused.contains("81 words"),
        "{refused}"
    );
    assert!(refused.contains("nothing was posted"), "{refused}");
    assert!(
        sends(&h).iter().all(|s| !texts(&s.1).contains("word word")),
        "nothing posted"
    );
    let sp = spawner(&h);
    let again = long.clone();
    let answer = run(&mut h, move || sp.send(send(&again))).expect("the second send posts");
    assert!(answer.starts_with("outcome: done"), "{answer}");
    wait_send(&mut h, "end.");
    h.agents.hold(false);
    h.agents.release();
    h.settle_posts();
}

/// Issue 73987: "Starting a Claude chat ... now." posted, then the send with the
/// workspace link came back refused for length, and the Chief stopped: the
/// person never got the link. A refused send that no later send of the turn
/// replaced posts as is when the turn ends.
#[test]
fn turn_tools_a_refused_long_send_posts_when_the_turn_stops_without_resending() {
    let mut h = Harness::new(endless_first_turn());
    running(&mut h, "send claude on the projection memory issue");
    let sp = spawner(&h);
    run(&mut h, move || {
        sp.send(send("Starting a Claude chat on it now."))
    })
    .expect("first line");
    let link = format!(
        "Claude is on it in [Projection memory](cmux://workspace/ws_f43aab3e7d20adf60e7162aa0beeb21d). {} end.",
        "word ".repeat(60)
    );
    let sp = spawner(&h);
    let first = link.clone();
    let refused = run(&mut h, move || sp.send(send(&first))).expect_err("refused for length");
    assert!(refused.contains("nothing was posted"), "{refused}");
    let sp = spawner(&h);
    run(&mut h, move || sp.stop_turn()).expect("stop answers");
    h.agents.hold(false);
    h.settle_posts();
    let posted = wait_send(&mut h, "ws_f43aab3e7d20adf60e7162aa0beeb21d");
    assert!(
        posted
            .iter()
            .any(|s| texts(&s.1).contains("cmux://workspace/ws_f43aab3e7d20adf60e7162aa0beeb21d")),
        "the link posted: {posted:?}"
    );
}

/// A refused send the Chief cut and sent again posts once: the turn's end adds nothing.
#[test]
fn turn_tools_a_refused_send_that_was_resent_does_not_post_twice() {
    let mut h = Harness::new(endless_first_turn());
    running(&mut h, "status?");
    let sp = spawner(&h);
    let long = format!("{} end.", "word ".repeat(80));
    run(&mut h, move || sp.send(send(&long))).expect_err("refused");
    let sp = spawner(&h);
    run(&mut h, move || sp.send(send("Short answer."))).expect("posts");
    let sp = spawner(&h);
    run(&mut h, move || sp.stop_turn()).expect("stop answers");
    h.agents.hold(false);
    h.settle_posts();
    assert!(
        sends(&h).iter().all(|s| !texts(&s.1).contains("word word")),
        "the refused text never posts: {:?}",
        sends(&h)
    );
}

/// Leo, 2026-11-02: the 45-word refusal cost a resend each time Chief already
/// knew its answer was long (a status list he asked for). `long: true` says so
/// up front: the first send posts as is, and `send` without it is still gated.
#[test]
fn turn_tools_send_marked_long_posts_on_the_first_try() {
    assert_eq!(
        Call::parse("send", &json!({"text": "hi", "long": true})),
        Ok(Call::Send(SendCall {
            long: true,
            ..send("hi")
        })),
        "`long` parses"
    );
    assert!(
        Call::parse("send", &json!({"text": "hi", "long": "yes"})).is_err(),
        "`long` must be a boolean"
    );
    let mut h = Harness::new(default_script());
    running(&mut h, "list every open PR");
    let long_text = "item ".repeat(80);
    let sp = spawner(&h);
    let gated = long_text.clone();
    let refused = run(&mut h, move || sp.send(send(&gated)));
    assert!(
        refused.is_err(),
        "unmarked long send is refused once: {refused:?}"
    );
    let mut h = Harness::new(default_script());
    running(&mut h, "list every open PR");
    let sp = spawner(&h);
    let call = SendCall {
        long: true,
        ..send(&long_text)
    };
    let answer = run(&mut h, move || sp.send(call)).expect("send answers");
    assert!(answer.starts_with("outcome: done"), "{answer}");
    let posted = wait_send(&mut h, "item item");
    assert_eq!(posted.len(), 1, "{posted:?}");
}

/// A follow-up the Chief set for a loop fires on time as a wake run; the run
/// posts (its default turn reply), so a loop that says `Closes when:
/// follow-up sent` closes by code, and the run is recorded with outcome send.
#[test]
fn turn_tools_an_on_time_follow_up_closes_its_loop_when_its_run_posts() {
    let mut h = Harness::new(endless_first_turn());
    let files = Arc::new(
        optchat_chief::memory_files::MemoryFiles::open_in(&h.dir.path().join("optchat")).unwrap(),
    );
    h.brain.set_memory_files(files.clone());
    files
        .write(
            "loops/renew-domain.md",
            "renew cmux.dev before Fri",
            "Left: tell the person it is due\nCloses when: follow-up sent",
            optchat_chief::memory_files::Trust::Person,
            "t",
        )
        .unwrap();
    running(&mut h, "remind me tomorrow to renew the domain");
    let sp = spawner(&h);
    run(&mut h, move || sp.send(send("I'll remind you."))).expect("send answers");
    let sp = spawner(&h);
    let set = run(&mut h, move || {
        sp.wake_tool(optchat_chief::tools::WakeCall::FollowUp {
            note: "tell the person the domain renewal is due".into(),
            at: None,
            within: Some("2h".into()),
            loop_path: Some("loops/renew-domain.md".into()),
            for_person: true,
        })
    })
    .expect("follow_up answers");
    assert!(set.starts_with("outcome: done. follow-up fu_"), "{set}");
    let sp = spawner(&h);
    run(&mut h, move || sp.stop_turn()).expect("stop answers");
    h.agents.hold(false);
    h.settle_posts();
    let wakes = h.brain.pending_wakes();
    assert_eq!(wakes.len(), 1, "{wakes:?}");
    assert_eq!(wakes[0].loop_path.as_deref(), Some("loops/renew-domain.md"));
    // On time: no "late" text after the loop.
    h.brain.fire_wakes_at(wakes[0].at_ms);
    h.settle_posts();
    let last =
        serde_json::to_string(h.agents.inner.lock().unwrap().prompts.last().unwrap()).unwrap();
    assert!(last.contains("[follow-up loops/renew-domain.md]"), "{last}");
    let runs = files.wake_runs(5).unwrap();
    let posts = sends(&h).len();
    assert!(
        files.get("loops/renew-domain.md").unwrap().is_none(),
        "the loop closed when its follow-up's run posted: runs {runs:?}, posts {posts}"
    );
    assert_eq!(runs.len(), 1, "{runs:?}");
    assert_eq!(runs[0].outcome, "send", "{runs:?}");
    // The spec's fields: the wake's planned time, and what the send posted.
    assert_eq!(
        runs[0].scheduled_at,
        Some(wakes[0].at_ms as i64),
        "{runs:?}"
    );
    assert!(!runs[0].result.is_empty(), "{runs:?}");
    assert!(runs[0].outcome_text.is_empty(), "{runs:?}");
}

/// The owner refuses a send it would not store (here the agent turn budget:
/// six agent texts since the person last wrote). `send` must say so, not
/// "sent": on 2026-11-20 the Chief got "outcome: done. sent" for 25 messages
/// the owner refused, and the person saw none of them.
#[test]
fn turn_tools_send_reports_an_owner_refusal_instead_of_sent() {
    let mut h = Harness::new(default_script());
    running(&mut h, "how is the fleet?");
    h.owner
        .lock()
        .unwrap()
        .rejects
        .push_back(Some("agent_budget".into()));
    let sp = spawner(&h);
    let answer = run(&mut h, move || sp.send(send("Fleet is at 9 of 28.")));
    let error = answer.expect_err("a refused send is an error, not \"sent\"");
    assert!(error.contains("nothing was posted"), "{error}");
    assert!(error.contains("agent_budget"), "{error}");
    assert!(
        !sends(&h).is_empty(),
        "the owner was asked: {:?}",
        sends(&h)
    );
    // The refused key is not "already sent": the same send may try again,
    // and posts once the owner takes it.
    let sp = spawner(&h);
    let again =
        run(&mut h, move || sp.send(send("Fleet is at 9 of 28."))).expect("the owner takes it now");
    assert!(again.starts_with("outcome: done"), "{again}");
    h.agents.hold(false);
    h.agents.release();
    h.settle_posts();
}

/// A send still waiting in the outbox (the gap after the last agent message)
/// says it is queued, not sent; a later refusal of it is told on the next
/// `send`, so no refusal goes untold.
#[test]
fn turn_tools_send_says_queued_and_tells_a_later_refusal() {
    // A gap the second send lands inside on any host: the harness's 30 ms passed before it on
    // the fleet (a debug build, the run loop's 10 ms waits), so it went out at once and its
    // refusal came back on that send instead of the next one.
    let dir = tempfile::tempdir().unwrap();
    let owner = Arc::new(Mutex::new(Owner {
        summary: Some(summary()),
        ..Owner::default()
    }));
    let settings = Settings {
        agent_gap: Duration::from_secs(2),
        ..settings(dir.path())
    };
    let mut h = Harness::configured(
        dir,
        default_script(),
        owner,
        settings,
        Arc::new(|_: &str| {}),
    );
    running(&mut h, "two asks");
    let sp = spawner(&h);
    let first = run(&mut h, move || sp.send(send("First answer."))).expect("send answers");
    assert!(first.starts_with("outcome: done. sent"), "{first}");
    h.owner
        .lock()
        .unwrap()
        .rejects
        .push_back(Some("agent_budget".into()));
    // Inside the gap: it waits in the outbox.
    let sp = spawner(&h);
    let second = run(&mut h, move || sp.send(send("Second answer."))).expect("send answers");
    assert!(second.starts_with("outcome: queued"), "{second}");
    // The gap passes and the owner refuses it.
    let deadline = std::time::Instant::now() + Duration::from_secs(5);
    while sends(&h).len() < 2 {
        assert!(std::time::Instant::now() < deadline, "{:?}", sends(&h));
        std::thread::sleep(Duration::from_millis(10));
        if let Some(at) = h.brain.next_timer()
            && at <= std::time::Instant::now()
        {
            h.brain.on_timer();
        }
    }
    let sp = spawner(&h);
    let third = run(&mut h, move || sp.send(send("Third answer."))).expect("send answers");
    assert!(third.contains("Second answer."), "{third}");
    assert!(third.contains("agent_budget"), "{third}");
    assert!(third.contains("not posted"), "{third}");
    h.agents.hold(false);
    h.agents.release();
    h.settle_posts();
}

/// A wake run that ends with the Chief's own `sleep` succeeded: the cancel
/// that ends it is the Chief's. On 2026-12-02 turn 57418 (a follow-up run)
/// ended with sleep(300) and its row said failed, "the turn stopped early
/// (cancelled)".
#[test]
fn turn_tools_a_wake_run_ended_by_sleep_is_recorded_as_succeeded() {
    let mut h = Harness::new(endless_first_turn());
    let files = Arc::new(
        optchat_chief::memory_files::MemoryFiles::open_in(&h.dir.path().join("optchat")).unwrap(),
    );
    h.brain.set_memory_files(files.clone());
    h.agents.hold(true);
    h.connect();
    let sp = spawner(&h);
    run(&mut h, move || {
        sp.sleep(SleepCall {
            seconds: 300,
            note: Some("check the restart test".into()),
            until: None,
        })
    })
    .expect("sleep answers");
    let at = h.brain.pending_wakes()[0].at_ms;
    h.brain.fire_wakes_at(at);
    while h.agents.inner.lock().unwrap().prompts.is_empty() {
        h.poll_step();
    }
    let sp = spawner(&h);
    run(&mut h, move || sp.send(send("The restart test passed."))).expect("send answers");
    let sp = spawner(&h);
    let answer = run(&mut h, move || {
        sp.sleep(SleepCall {
            seconds: 600,
            note: Some("look again".into()),
            until: None,
        })
    })
    .expect("sleep answers");
    assert!(answer.contains("the turn ends now"), "{answer}");
    h.agents.hold(false);
    h.settle_posts();
    let runs = files.wake_runs(5).unwrap();
    assert_eq!(runs.len(), 1, "{runs:?}");
    assert_eq!(runs[0].outcome, "send", "{runs:?}");
    assert_eq!(runs[0].state, "succeeded", "{runs:?}");
    assert!(runs[0].reason.is_empty(), "{runs:?}");
}

/// The Chief's `sleep(300)` wake, set at 20:44:21 on 2026-12-02, came at
/// 20:52:26, 3 min late: the lid closed at 20:45:20 and opened at 20:52:26.
/// Its note said "the host was not running", though the host ran the whole
/// time. A wake late because the Mac slept says the Mac was asleep.
#[test]
fn turn_tools_a_wake_the_mac_slept_through_says_the_mac_was_asleep() {
    use std::sync::atomic::{AtomicU64, Ordering};
    let mut h = Harness::new(default_script());
    let slept = Arc::new(AtomicU64::new(0));
    let clock = slept.clone();
    h.brain
        .set_sleep_clock(Arc::new(move || clock.load(Ordering::SeqCst)));
    h.connect();
    let sp = spawner(&h);
    run(&mut h, move || {
        sp.sleep(SleepCall {
            seconds: 300,
            note: Some("verify the restart test".into()),
            until: None,
        })
    })
    .expect("sleep answers");
    let at = h.brain.pending_wakes()[0].at_ms;
    // Asleep for 7 min, waking 3 min after the wake was due.
    slept.store(7 * 60_000, Ordering::SeqCst);
    h.brain.fire_wakes_at(at + 3 * 60_000);
    h.settle_posts();
    let last =
        serde_json::to_string(h.agents.inner.lock().unwrap().prompts.last().unwrap()).unwrap();
    assert!(last.contains("[wake] verify the restart test"), "{last}");
    assert!(
        last.contains("3 min late: this Mac was asleep from "),
        "{last}"
    );
    assert!(!last.contains("not running"), "{last}");
}

/// A wake late while the Mac was awake and the host ran (its loop held up)
/// never says the host was not running.
#[test]
fn turn_tools_a_wake_late_with_the_host_running_does_not_say_it_was_not_running() {
    let mut h = Harness::new(default_script());
    h.brain.set_sleep_clock(Arc::new(|| 0));
    h.connect();
    let sp = spawner(&h);
    run(&mut h, move || {
        sp.sleep(SleepCall {
            seconds: 300,
            note: Some("look at the build".into()),
            until: None,
        })
    })
    .expect("sleep answers");
    let at = h.brain.pending_wakes()[0].at_ms;
    h.brain.fire_wakes_at(at + 3 * 60_000);
    h.settle_posts();
    let last =
        serde_json::to_string(h.agents.inner.lock().unwrap().prompts.last().unwrap()).unwrap();
    assert!(last.contains("3 min late: "), "{last}");
    assert!(!last.contains("not running"), "{last}");
    assert!(!last.contains("asleep"), "{last}");
}

/// The host's own loop (`Brain::run`) fires a due wake from its timer with no
/// other input: the timer that counts sleep (sleep_clock.rs) sends the tick.
#[test]
fn turn_tools_the_brain_loop_fires_a_due_wake_from_its_own_timer() {
    let mut h = Harness::new(default_script());
    h.connect();
    let sp = spawner(&h);
    run(&mut h, move || {
        sp.sleep(SleepCall {
            seconds: 1,
            note: Some("the timer fired".into()),
            until: None,
        })
    })
    .expect("sleep answers");
    let Harness {
        brain,
        rx,
        agents,
        dir,
        chat,
        owner,
        tx,
    } = h;
    // The loop takes its inputs on its own thread; a shutdown ends it.
    let looping = std::thread::spawn(move || brain.run(rx));
    agents.wait_prompts(1);
    let prompt =
        serde_json::to_string(agents.inner.lock().unwrap().prompts.last().unwrap()).unwrap();
    assert!(prompt.contains("[wake] the timer fired"), "{prompt}");
    tx.send(Input::Shutdown { signal: 15 }).unwrap();
    let fatal = looping.join().unwrap();
    assert!(fatal.contains("signal 15"), "{fatal}");
    drop((dir, chat, owner));
}

#[test]
fn a_person_interrupts_a_scheduled_wake_without_steering_the_automation() {
    let mut h = Harness::new(endless_first_turn());
    h.agents.inner.lock().unwrap().steering = true;
    let files = Arc::new(
        optchat_chief::memory_files::MemoryFiles::open_in(&h.dir.path().join("optchat")).unwrap(),
    );
    h.brain.set_memory_files(files.clone());
    h.agents.hold(true);
    h.connect();
    let sp = spawner(&h);
    run(&mut h, move || {
        sp.sleep(SleepCall {
            seconds: 300,
            note: Some("check scheduled task".into()),
            until: None,
        })
    })
    .unwrap();
    h.brain.fire_wakes_at(h.brain.pending_wakes()[0].at_ms);
    while h.agents.inner.lock().unwrap().prompts.is_empty() {
        h.poll_step();
    }
    h.say("user_local", "look at my change now");
    h.say("user_local", "only review it");
    while h.agents.inner.lock().unwrap().cancels.is_empty() {
        assert!(h.agents.inner.lock().unwrap().steers.is_empty());
        h.poll_step();
    }
    h.agents.hold(false);
    h.settle_posts();
    let inner = h.agents.inner.lock().unwrap();
    assert!(
        inner.steers.is_empty(),
        "a wake must not consume human input"
    );
    assert_eq!(inner.prompts.len(), 2);
    let second = serde_json::to_string(&inner.prompts[1]).unwrap();
    assert!(second.contains("look at my change now") && second.contains("only review it"));
    drop(inner);
    for line in ["look at my change now", "only review it"] {
        assert_eq!(
            h.log()
                .iter()
                .filter(|(k, t)| k == "user" && t.contains(line))
                .count(),
            1
        );
    }
    assert!(
        h.owner
            .lock()
            .unwrap()
            .sends()
            .iter()
            .all(|(_, t)| !t.contains("turn failed"))
    );
    let runs = files.wake_runs(5).unwrap();
    assert_eq!(runs.len(), 1);
    assert_eq!(runs[0].state, "cancelled");
    assert_eq!(runs[0].reason, "superseded");
}

#[test]
fn turn_tools_send_accepted_after_stop_still_answers_its_original_question() {
    let mut h = Harness::new(endless_first_turn());
    running(&mut h, "Check this once");
    h.owner
        .lock()
        .unwrap()
        .rejects
        .push_back(Some("agent_rate".into()));
    let sp = spawner(&h);
    let receipt = run(&mut h, move || sp.send(send("Confirmed."))).unwrap();
    assert!(receipt.starts_with("outcome: queued"), "{receipt}");
    let sp = spawner(&h);
    let answer = run(&mut h, move || sp.stop_turn()).unwrap();
    assert!(answer.starts_with("outcome: done"), "{answer}");
    h.agents.hold(false);
    h.settle_posts();
    assert_eq!(h.owner.lock().unwrap().messages.len(), 2);
    assert!(h.brain.state().turn.is_none());
    assert!(
        h.brain.awaiting_replies().is_empty(),
        "{:?}",
        h.brain.awaiting_replies()
    );
    h.brain.fire_reply_checks_at(u64::MAX / 2);
    h.settle_posts();
    assert_eq!(h.agents.inner.lock().unwrap().prompts.len(), 1);
}

#[test]
fn turn_tools_reply_records_progress_for_the_named_message() {
    let mut h = Harness::new(default_script());
    running(&mut h, "Please check this.");
    let id = line_of(&h, 1);
    let (reply, result) = std::sync::mpsc::channel();
    h.brain.step(optchat_chief::brain::Input::Reply {
        id,
        text: "Checking the build.".into(),
        reply,
    });
    result.recv().unwrap().unwrap();
    let posted = wait_send(&mut h, "Checking the build.");
    assert_eq!(posted[0].2.as_ref().unwrap().message_id, "msg_1");
    assert!(h.brain.awaiting_replies().is_empty());
    assert_eq!(
        h.brain
            .state()
            .turn
            .as_ref()
            .unwrap()
            .sent_progress
            .get("msg_1"),
        Some(&1)
    );
    h.agents.hold(false);
    h.agents.release();
    h.settle_posts();
}

/// A late acknowledgement must still deliver the old post, without
/// closing the watchdog of a request the earlier turn never saw.
fn delayed_ack(tool: bool, retry: bool) {
    let mut h = Harness::new(if tool {
        endless_first_turn()
    } else {
        default_script()
    });
    running(&mut h, "Check the first request.");
    h.owner
        .lock()
        .unwrap()
        .rejects
        .extend(std::iter::repeat_n(Some("agent_rate".into()), 8));
    if tool {
        let sp = spawner(&h);
        let receipt = run(&mut h, move || sp.send(send("First request handled."))).unwrap();
        assert!(receipt.starts_with("outcome: queued"), "{receipt}");
        let sp = spawner(&h);
        let answer = run(&mut h, move || sp.stop_turn()).unwrap();
        assert!(answer.starts_with("outcome: done"), "{answer}");
        h.agents.wait_cancels(1);
    }
    h.agents.release();
    h.settle();
    assert_eq!(h.brain.state().outbox.len(), 1);
    let target = if retry {
        let (reply, answer) = std::sync::mpsc::channel();
        h.brain.step(Input::Retry {
            message: "msg_1".into(),
            reply,
        });
        let outcome = answer.recv().unwrap();
        assert_eq!(outcome["retried"], true, "{outcome}");
        "msg_1".to_owned()
    } else {
        h.say("user_local", "Check a different request.").id
    };
    h.step_to_prompts(2);
    h.owner.lock().unwrap().rejects.clear();
    assert_eq!(h.brain.state().outbox.len(), 1);
    let at = h.brain.next_timer().expect("queued post");
    std::thread::sleep(at.saturating_duration_since(std::time::Instant::now()));
    h.brain.on_timer();
    assert!(h.brain.state().outbox.is_empty());
    let awaiting = h.brain.awaiting_replies();
    assert!(
        awaiting.iter().any(|a| a.id == target),
        "{target} pending after old ACK: {awaiting:?}"
    );
    h.agents.hold(false);
    h.settle_posts();
    assert!(h.brain.awaiting_replies().is_empty());
}

#[test]
fn turn_tools_old_send_cannot_settle_explicit_retry() {
    delayed_ack(true, true);
}

#[test]
fn turn_tools_old_final_cannot_settle_explicit_retry() {
    delayed_ack(false, true);
}

#[test]
fn turn_tools_old_final_cannot_settle_later_question() {
    delayed_ack(false, false);
}
