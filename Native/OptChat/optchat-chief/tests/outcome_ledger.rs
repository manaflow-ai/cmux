//! The outcome ledger: when a subagent finishes, the person hears its outcome
//! (Lawrence 2026-10-28: "i'm still worried about chief's tenacity/persistence,
//! in acting on + following up with literally every single action i say").
//! Oct 20-27, 32% of the subagents of Lawrence's Chief (108 of 342) finished
//! with no Chief post naming them in the hour after; Austin's 25%, Leo's 33%.
//!
//! A finished subagent (not stopped by the person) waits until a Chief post
//! names it (`a1`). A turn that saw its report and ended without naming it
//! gets one retry turn on an `[untold]` note; after that it is dropped. A
//! mechanical result (final, no open question or decision) is host-posted
//! once its window passes instead (Lucas's latency plan, item 3): no
//! `[untold]` Chief turn relays it.

use crate::common;

use std::sync::Arc;
use std::time::{Duration, Instant};

use common::*;
use optchat_chief::acpmux::AgentEvent;
use optchat_chief::auto_resume::ResumePolicy;
use optchat_chief::brain::{Input, UNTOLD_TAG};
use optchat_chief::subagents::{Spawner, SubagentSettings};
use optchat_chief::tools::Orchestrator;
use serde_json::{Value, json};

/// The subagent's turn reports `REPORT`; the Chief's turns answer `chief(turn,
/// prompt)`, or the default answer when it gives None.
fn script(chief: fn(usize, &str) -> Option<&'static str>) -> Script {
    let default = default_script();
    Box::new(move |turn, blocks: &[Value]| {
        let text = serde_json::to_string(blocks).unwrap_or_default();
        let say = |t: &str| {
            vec![
                json!({"dir": "mux", "kind": "turn_started", "msg": {}}),
                update(
                    "agent_message_chunk",
                    json!({"content": {"type": "text", "text": t}}),
                ),
                json!({"dir": "mux", "kind": "turn_end", "msg": {}}),
            ]
        };
        // A second run of the subagent (a Chief tell sends it back to work).
        if text.contains("REPORT-AGAIN") && !text.contains("<open-items>") {
            return say(
                "Landed the follow-up on feat-cmux-next as 5e6f7a8b..9a0b1c2d; tests green.",
            );
        }
        // The subagent's own prompt (a Chief turn names the task too, in `<open-items>`).
        if text.contains("REPORT-TASK") && !text.contains("<open-items>") {
            return say(
                "Landed the sidebar fix on feat-cmux-next as 1a2b3c4d..5e6f7a8b; tests green.",
            );
        }
        // A judgment report (an open question) keeps the model turn: it is
        // never host-posted, so it waits untold for the Chief.
        if text.contains("REPORT-QUESTION") && !text.contains("<open-items>") {
            return say("Blocked: should I keep the old sidebar? Need you to decide.");
        }
        match chief(turn, &text) {
            Some(t) => say(t),
            None => default(turn, blocks),
        }
    })
}

fn sub_session(h: &Harness) -> Option<String> {
    let inner = h.agents.inner.lock().unwrap();
    let k = inner
        .specs
        .iter()
        .position(|s| s.tags.contains_key("optchat.subagent"))?;
    let session = format!("s{}", k + 1);
    inner.prompt_sessions.contains(&session).then_some(session)
}

fn idle(session: &str) -> cmux_chief::acp::SessionSummary {
    serde_json::from_value(json!({
        "sessionId": session, "name": "a1", "status": "idle", "harness": "claude",
    }))
    .unwrap()
}

fn running(session: &str) -> cmux_chief::acp::SessionSummary {
    serde_json::from_value(json!({
        "sessionId": session, "name": "a1", "status": "running", "harness": "claude",
    }))
    .unwrap()
}

fn prompts(h: &Harness) -> Vec<String> {
    h.agents
        .inner
        .lock()
        .unwrap()
        .prompts
        .iter()
        .map(|b| serde_json::to_string(b).unwrap())
        .collect()
}

/// The texts the host posted as subagent outcomes.
fn host_posts(h: &Harness) -> Vec<String> {
    h.owner
        .lock()
        .unwrap()
        .sends()
        .into_iter()
        .filter(|(key, _)| key.starts_with("host-outcome:"))
        .map(|(_, text)| text)
        .collect()
}

/// Whether the host posted a1's result to the chat itself.
fn host_posted(h: &Harness) -> bool {
    host_posts(h).iter().any(|text| text.contains("a1"))
}

/// A host-posted outcome is one line per subagent, as the Chief writes them,
/// with a body: never an empty `[a1]` and never the Chief's own `zoom(...)`
/// tool call (Lawrence, 2026-12-01: "there's a regression to chief").
fn assert_person_readable(post: &str) {
    assert!(
        !post.contains("zoom("),
        "no Chief tool call in a bubble: {post:?}"
    );
    assert!(!post.contains("Full chat"), "no Chief log footer: {post:?}");
    for line in post.lines() {
        let body = line.split_once(':').map_or("", |(_, b)| b).trim();
        assert!(!body.is_empty(), "a line with no outcome: {post:?}");
    }
}

fn report_and_settle(h: &mut Harness) -> Arc<Spawner> {
    report_task(h, "REPORT-TASK fix it")
}

/// As [`report_and_settle`], with the subagent's task `task` (its report
/// follows the marker it names: REPORT-TASK or REPORT-QUESTION).
fn report_task(h: &mut Harness, task: &str) -> Arc<Spawner> {
    let spawner = report_unsettled(h, task);
    h.settle_posts();
    spawner
}

/// Steps inputs and fires due timers (a cut turn's resume) until the brain
/// is idle with no timer due within a few seconds.
fn settle_with_timers(h: &mut Harness) {
    let deadline = Instant::now() + Duration::from_secs(20);
    loop {
        assert!(
            Instant::now() < deadline,
            "the brain did not settle: idle {}, timer {:?}, prompts {}, log {:?}",
            h.brain.is_idle(),
            h.brain
                .next_timer()
                .map(|t| t.saturating_duration_since(Instant::now())),
            prompts(h).len(),
            h.log().iter().rev().take(6).collect::<Vec<_>>()
        );
        if let Ok(input) = h.rx.recv_timeout(Duration::from_millis(20)) {
            h.brain.step(input);
            continue;
        }
        match h.brain.next_timer() {
            Some(at) if at < Instant::now() + Duration::from_secs(5) => {
                std::thread::sleep(at.saturating_duration_since(Instant::now()));
                h.brain.on_timer();
            }
            _ if h.brain.is_idle() => return,
            _ => {}
        }
    }
}

/// Spawns a1 on `task` and steps until its report is in the Chief log.
fn report_unsettled(h: &mut Harness, task: &str) -> Arc<Spawner> {
    let spawner = Arc::new(Spawner::new(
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
    ));
    h.connect();
    let sp = spawner.clone();
    let task = task.to_owned();
    let worker = std::thread::spawn(move || sp.spawn(vec![task], None));
    let deadline = Instant::now() + Duration::from_secs(20);
    let mut idle_sent = false;
    while !h.log().iter().any(|(_, t)| t.starts_with("[a1] ")) {
        assert!(Instant::now() < deadline, "no report: {:?}", h.log());
        if let Ok(input) = h.rx.recv_timeout(Duration::from_millis(20)) {
            h.brain.step(input);
            continue;
        }
        if !idle_sent
            && worker.is_finished()
            && let Some(session) = sub_session(h)
        {
            idle_sent = true;
            h.brain
                .step(Input::from(AgentEvent::SessionChanged(idle(&session))));
        }
    }
    spawner
}

#[test]
fn a_report_turn_that_never_names_the_subagent_gets_one_untold_retry() {
    // A question keeps the model turn. The Chief's turns answer without
    // naming a1, until the retry names it.
    let mut h = Harness::new(script(|_, prompt| {
        if prompt.contains(UNTOLD_TAG) {
            Some("a1: asks whether to keep the old sidebar.")
        } else {
            None
        }
    }));
    report_task(&mut h, "REPORT-QUESTION fix it");
    assert_eq!(
        h.brain.untold_outcomes(),
        vec!["a1".to_owned()],
        "a1 waits to be told"
    );
    h.brain.fire_outcome_checks_at(u64::MAX / 2);
    h.settle_posts();
    let p = prompts(&h);
    let retry = p
        .iter()
        .find(|t| t.contains(UNTOLD_TAG))
        .expect("an untold retry turn");
    assert!(retry.contains("a1"), "{retry}");
    assert!(
        h.brain.untold_outcomes().is_empty(),
        "named in the retry: told"
    );
}

#[test]
fn a_report_turn_that_names_the_subagent_needs_no_retry() {
    let mut h = Harness::new(script(|_, prompt| {
        prompt
            .contains("[a1]")
            .then_some("a1 landed the sidebar fix.")
    }));
    report_and_settle(&mut h);
    assert!(h.brain.untold_outcomes().is_empty());
    h.brain.fire_outcome_checks_at(u64::MAX / 2);
    h.settle_posts();
    assert!(
        !prompts(&h).iter().any(|t| t.contains(UNTOLD_TAG)),
        "no retry turn"
    );
}

#[test]
fn a_late_empty_report_after_a_told_outcome_does_not_reopen_it() {
    let mut h = Harness::new(script(|_, prompt| {
        prompt
            .contains("[a1]")
            .then_some("a1 landed the sidebar fix.")
    }));
    report_and_settle(&mut h);
    assert!(
        h.brain.untold_outcomes().is_empty(),
        "the first outcome was told"
    );
    let session = sub_session(&h).expect("the subagent session");
    let before = h.brain.state().sub("a1").unwrap().1.clone();
    let prompts_before = prompts(&h).len();
    assert!(
        before.told_ms >= before.reported_ms,
        "the setup must record a told outcome: {before:?}"
    );

    h.agents.append_events(
        &session,
        vec![
            json!({"dir": "mux", "kind": "turn_started", "msg": {}}),
            json!({"dir": "mux", "kind": "turn_end", "msg": {"stopReason": "end_turn"}}),
        ],
    );
    h.brain
        .step(Input::from(AgentEvent::SessionChanged(running(&session))));
    h.brain
        .step(Input::from(AgentEvent::SessionChanged(idle(&session))));

    assert!(
        h.brain.untold_outcomes().is_empty(),
        "an empty late report is not a new outcome"
    );
    let after = h.brain.state().sub("a1").unwrap().1;
    assert_eq!(after.report, before.report, "keep the told report");
    assert_eq!(
        after.reported_ms, before.reported_ms,
        "keep its report time"
    );
    assert!(after.told_ms >= after.reported_ms, "the outcome stays told");
    assert_eq!(after.last_report, before.last_report);
    assert!(after.floor > before.floor, "consume the empty turn");
    h.brain
        .step(Input::from(AgentEvent::Up(vec![idle(&session)])));
    assert!(
        h.brain.untold_outcomes().is_empty(),
        "reconnect cannot redeliver it"
    );
    h.brain.fire_outcome_checks_at(u64::MAX / 2);
    h.settle_posts();
    assert_eq!(
        prompts(&h).len(),
        prompts_before,
        "no report or untold turn"
    );
}

#[test]
fn a_late_retry_exhaustion_notice_after_a_told_outcome_does_not_reopen_it() {
    let mut h = Harness::new(script(|_, prompt| {
        prompt
            .contains("[a1]")
            .then_some("a1 landed the sidebar fix.")
    }));
    report_and_settle(&mut h);
    let session = sub_session(&h).expect("the subagent session");
    let before = h.brain.state().sub("a1").unwrap().1.clone();
    let prompts_before = prompts(&h).len();
    assert!(
        before.told_ms >= before.reported_ms,
        "the setup must record a told outcome"
    );
    h.brain.set_auto_resume(
        Some(ResumePolicy {
            max_attempts: 0,
            ..ResumePolicy::default()
        }),
        None,
    );

    h.agents.append_events(
        &session,
        vec![
            json!({"dir": "mux", "kind": "turn_started", "msg": {}}),
            update(
                "agent_message_chunk",
                json!({"content": {"type": "text", "text": "(turn failed: API Error: 500)"}}),
            ),
            json!({"dir": "mux", "kind": "turn_end", "msg": {"stopReason": "end_turn"}}),
        ],
    );
    h.brain
        .step(Input::from(AgentEvent::SessionChanged(running(&session))));
    h.brain
        .step(Input::from(AgentEvent::SessionChanged(idle(&session))));

    assert!(
        h.brain.untold_outcomes().is_empty(),
        "a late exhausted-retry notice is not a new outcome"
    );
    let after = h.brain.state().sub("a1").unwrap().1;
    assert_eq!(after.report, before.report, "keep the told report");
    assert_eq!(
        after.reported_ms, before.reported_ms,
        "keep its report time"
    );
    assert!(after.told_ms >= after.reported_ms, "the outcome stays told");
    h.brain
        .step(Input::from(AgentEvent::Up(vec![idle(&session)])));
    assert!(
        h.brain.untold_outcomes().is_empty(),
        "reconnect cannot redeliver it"
    );
    h.brain.fire_outcome_checks_at(u64::MAX / 2);
    h.settle_posts();
    assert_eq!(
        prompts(&h).len(),
        prompts_before,
        "no report or untold turn"
    );
}

#[test]
fn a_new_user_task_after_a_told_outcome_still_reports_retry_exhaustion() {
    let mut harness = Harness::new(script(|_, prompt| {
        prompt
            .contains("[a1]")
            .then_some("a1 landed the sidebar fix.")
    }));
    report_and_settle(&mut harness);
    let session = sub_session(&harness).unwrap();
    harness.brain.set_auto_resume(
        Some(ResumePolicy {
            max_attempts: 0,
            ..ResumePolicy::default()
        }),
        None,
    );
    harness.agents.append_events(&session, vec![
        json!({"dir": "mux", "kind": "user_message", "msg": {"text": "Do the next task", "promptId": "person-next"}}),
        json!({"dir": "mux", "kind": "turn_started", "msg": {"promptId": "person-next", "persons": true}}),
        json!({"dir": "mux", "kind": "turn_error", "msg": {"error": "API Error: 500"}}),
    ]);
    harness
        .brain
        .step(Input::from(AgentEvent::SessionChanged(running(&session))));
    harness
        .brain
        .step(Input::from(AgentEvent::SessionChanged(idle(&session))));
    assert_eq!(harness.brain.untold_outcomes(), vec!["a1"]);
    assert!(
        harness
            .brain
            .state()
            .sub("a1")
            .unwrap()
            .1
            .last_report
            .contains("retries are exhausted")
    );
}

#[test]
fn after_one_retry_that_still_does_not_tell_it_is_dropped() {
    let mut h = Harness::new(script(|_, _| None));
    report_task(&mut h, "REPORT-QUESTION fix it");
    h.brain.fire_outcome_checks_at(u64::MAX / 2);
    h.settle_posts();
    h.brain.fire_outcome_checks_at(u64::MAX / 2);
    h.settle_posts();
    let retries = prompts(&h)
        .iter()
        .filter(|t| t.contains(UNTOLD_TAG))
        .count();
    assert_eq!(retries, 1, "one retry, never a loop");
    assert!(h.brain.untold_outcomes().is_empty());
}

#[test]
fn a_subagent_sent_back_to_work_is_not_untold() {
    // Persona replay (Oct 28): a report that finished nothing ("tests still
    // queued") got a restart or a tell from Chief, and the [untold] retry then
    // pushed a ping the person did not want ("this ping is noise"). An agent
    // that runs again reports again; that report is the one to tell.
    let mut h = Harness::new(script(|_, _| None));
    let spawner = report_task(&mut h, "REPORT-QUESTION fix it");
    assert_eq!(h.brain.untold_outcomes(), vec!["a1".to_owned()]);
    let worker = std::thread::spawn(move || spawner.tell("a1", "finish the fleet runs and land"));
    let deadline = Instant::now() + Duration::from_secs(20);
    while !worker.is_finished() {
        assert!(Instant::now() < deadline, "tell did not answer");
        if let Ok(input) = h.rx.recv_timeout(Duration::from_millis(20)) {
            h.brain.step(input);
        }
    }
    assert!(worker.join().unwrap().is_ok());
    assert!(
        h.brain.untold_outcomes().is_empty(),
        "a1 runs again: its next report is the one to tell"
    );
    h.brain.fire_outcome_checks_at(u64::MAX / 2);
    h.settle_posts();
    assert!(
        !prompts(&h).iter().any(|t| t.contains(UNTOLD_TAG)),
        "no untold retry turn"
    );
}

/// Leo, 2026-11-02: one forced `[untold]` turn per finished subagent (22 in
/// four days) made Chief post one status message per report. The check waits
/// a batching window, so outcomes that finish close together go out as one
/// digest turn, and the note asks for one message.
#[test]
fn untold_checks_wait_a_batching_window_and_ask_for_one_digest() {
    assert!(
        optchat_chief::brain::UNTOLD_WAIT >= Duration::from_secs(60),
        "a window, not 5 s"
    );
    let mut h = Harness::new(script(|_, prompt| {
        if prompt.contains(UNTOLD_TAG) {
            Some("a1: asks whether to keep the old sidebar.")
        } else {
            None
        }
    }));
    report_task(&mut h, "REPORT-QUESTION fix it");
    let now = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap()
        .as_millis() as u64;
    h.brain.fire_outcome_checks_at(now + 10_000);
    h.settle_posts();
    assert!(
        !prompts(&h).iter().any(|t| t.contains(UNTOLD_TAG)),
        "no retry turn 10 s after the report"
    );
    h.brain.fire_outcome_checks_at(u64::MAX / 2);
    h.settle_posts();
    let p = prompts(&h);
    let retry = p
        .iter()
        .find(|t| t.contains(UNTOLD_TAG))
        .expect("an untold retry turn once the window passed");
    assert!(retry.contains("one message"), "a digest: {retry}");
}

/// A final report the Chief's turn did not name is host-posted once its
/// batching window passes, not relayed by an `[untold]` turn. The Chief's
/// next turn is told in its log that the host posted it, so the Chief sees
/// the result without a repost.
#[test]
fn a_host_posted_result_shows_in_the_chiefs_next_turn() {
    let mut h = Harness::new(script(|_, _| None));
    report_and_settle(&mut h);
    assert_eq!(h.brain.untold_outcomes(), vec!["a1".to_owned()]);
    h.brain.fire_outcome_checks_at(u64::MAX / 2);
    h.settle_posts();
    assert!(host_posted(&h), "the host posted the result to the chat");
    assert!(
        h.brain.untold_outcomes().is_empty(),
        "host-posted: nothing waits for the Chief"
    );
    assert!(
        !prompts(&h).iter().any(|t| t.contains(UNTOLD_TAG)),
        "no [untold] turn spent relaying it"
    );
    h.say("user_local", "what happened to the sidebar?");
    h.settle();
    let turns = prompts(&h);
    let next = turns
        .iter()
        .rev()
        .find(|t| t.contains("what happened to the sidebar"))
        .expect("the person's turn");
    assert!(
        next.contains("host posted subagent a1's result; it is in the Chief log"),
        "the next turn is told the result was posted: {next}"
    );
}

/// The turn that saw a report logs it, which clears the subagent's pending
/// report: the host post that comes after that turn must still carry it.
/// e770043b4ced read the cleared field, so every host post was an empty
/// `[aN]` bubble with a `Full chat: zoom("aN")` footer.
#[test]
fn a_host_post_after_the_turn_that_saw_the_report_carries_its_text() {
    let mut h = Harness::new(script(|_, _| None));
    report_and_settle(&mut h);
    h.brain.fire_outcome_checks_at(u64::MAX / 2);
    h.settle_posts();
    let posts = host_posts(&h);
    assert_eq!(posts.len(), 1, "one post: {posts:?}");
    assert!(
        posts[0].contains("Landed the sidebar fix on feat-cmux-next as 1a2b3c4d..5e6f7a8b"),
        "the report itself: {posts:?}"
    );
    assert_person_readable(&posts[0]);
}

/// Lawrence, 2026-12-01: the subagent's last turn died on a 429 with no text
/// and its retries ran out; the Chief's own turn then failed on the same
/// 429, and the host posted `[a1379] \nFull chat: zoom("a1379")`. The post
/// says the subagent's real state instead, one line, with its title.
#[test]
fn an_empty_last_turn_and_a_failed_chief_turn_post_the_real_state_not_an_empty_bubble() {
    // The subagent's turn dies on the 429 with no text; the Chief's turn
    // fails too (a limit no retry clears, so it fails at once).
    let mut h = Harness::new(Box::new(|_, blocks: &[Value]| {
        let text = serde_json::to_string(blocks).unwrap_or_default();
        let error = if text.contains("REPORT-EMPTY") && !text.contains("<open-items>") {
            "API Error: Request rejected (429) · no non-exhausted claude accounts available"
        } else {
            "API Error: You've hit your weekly limit · resets Dec 2, 9am"
        };
        vec![
            json!({"dir": "mux", "kind": "turn_started", "msg": {}}),
            json!({"dir": "mux", "kind": "turn_error", "msg": {"error": error}}),
        ]
    }));
    h.brain
        .set_upstream_resume_backoff(vec![Duration::from_millis(1)]);
    h.brain.set_auto_resume(
        Some(ResumePolicy {
            max_attempts: 0,
            ..ResumePolicy::default()
        }),
        None,
    );
    report_unsettled(
        &mut h,
        "Title: Pin animation polish\nREPORT-EMPTY polish the pin animation",
    );
    // The Chief's turn fails.
    settle_with_timers(&mut h);
    assert!(
        h.owner
            .lock()
            .unwrap()
            .sends()
            .iter()
            .any(|(_, t)| t.contains("weekly limit")),
        "the setup must fail the Chief's turn"
    );
    h.brain.fire_outcome_checks_at(u64::MAX / 2);
    settle_with_timers(&mut h);
    let posts = host_posts(&h);
    assert_eq!(posts.len(), 1, "the host tells it once: {posts:?}");
    for post in posts {
        assert_person_readable(&post);
        assert!(post.contains("a1"), "{post:?}");
        assert!(
            post.contains("retries are exhausted"),
            "its state: {post:?}"
        );
        assert!(post.contains("429"), "why it stopped: {post:?}");
        assert!(post.contains("Pin animation polish"), "its title: {post:?}");
    }
    assert!(
        !h.owner
            .lock()
            .unwrap()
            .sends()
            .iter()
            .any(|(_, t)| t.trim_end().ends_with("[a1]") || t.contains("[a1] \n")),
        "no empty report bubble"
    );
}

/// A result a Chief post already named is not posted again by the host.
#[test]
fn a_result_the_chief_already_told_is_not_host_posted_again() {
    let mut h = Harness::new(script(|_, prompt| {
        prompt
            .contains("[a1]")
            .then_some("a1 landed the sidebar fix.")
    }));
    report_and_settle(&mut h);
    h.brain.fire_outcome_checks_at(u64::MAX / 2);
    h.settle_posts();
    assert!(host_posts(&h).is_empty(), "told once: {:?}", host_posts(&h));
}

/// The texts the owner took and shows (a refused op is not among them).
fn shown_texts(h: &Harness) -> Vec<String> {
    h.owner
        .lock()
        .unwrap()
        .messages
        .iter()
        .filter_map(|m| match m.parts.first() {
            Some(cmux_conversation::Part::Text { text, .. }) => Some(text.clone()),
            _ => None,
        })
        .collect()
}

/// Lawrence, 2026-12-01: "earlier message not posted (idempotency_conflict):
/// this message's key was already used for other text" (15 times in
/// host.log, last a1379 at 16:11). The host keyed an outcome post by the
/// subagent alone (`host-outcome:a1379`), so the next report of the same
/// subagent reused the key with other text and the owner refused it. Each
/// report gets its own key: the second outcome shows.
#[test]
fn a_second_report_of_the_same_subagent_is_host_posted_too() {
    let mut h = Harness::new(script(|_, _| None));
    h.owner.lock().unwrap().ledger = Some(std::collections::BTreeMap::new());
    let spawner = report_and_settle(&mut h);
    h.brain.fire_outcome_checks_at(u64::MAX / 2);
    h.settle_posts();
    assert!(
        shown_texts(&h)
            .iter()
            .any(|t| t.contains("Landed the sidebar fix")),
        "the first outcome shows: {:?}",
        shown_texts(&h)
    );

    let worker = std::thread::spawn(move || spawner.tell("a1", "REPORT-AGAIN land the follow-up"));
    let deadline = Instant::now() + Duration::from_secs(20);
    let mut idle_sent = false;
    while h
        .log()
        .iter()
        .filter(|(_, t)| t.starts_with("[a1] "))
        .count()
        < 2
    {
        assert!(Instant::now() < deadline, "no second report: {:?}", h.log());
        if let Ok(input) = h.rx.recv_timeout(Duration::from_millis(20)) {
            h.brain.step(input);
            continue;
        }
        if !idle_sent
            && worker.is_finished()
            && let Some(session) = sub_session(&h)
        {
            idle_sent = true;
            h.brain
                .step(Input::from(AgentEvent::SessionChanged(idle(&session))));
        }
    }
    h.settle_posts();
    assert_eq!(h.brain.untold_outcomes(), vec!["a1".to_owned()]);
    h.brain.fire_outcome_checks_at(u64::MAX / 2);
    h.settle_posts();
    let shown = shown_texts(&h);
    assert!(
        shown.iter().any(|t| t.contains("Landed the follow-up")),
        "the second outcome shows, not refused as a reused key: {shown:?}"
    );
    assert!(
        !h.log()
            .iter()
            .any(|(_, t)| t.contains("idempotency_conflict")),
        "no refusal: {:?}",
        h.log()
    );
}

/// A judgment report (an open question) is never host-posted: the Chief's
/// turn answers it, so the chat gets no `[a1]` post from the host.
#[test]
fn a_judgment_report_is_not_host_posted() {
    let mut h = Harness::new(script(|_, _| None));
    report_task(&mut h, "REPORT-QUESTION fix it");
    assert!(!host_posted(&h), "no host post for a question");
    assert_eq!(h.brain.untold_outcomes(), vec!["a1".to_owned()]);
}
