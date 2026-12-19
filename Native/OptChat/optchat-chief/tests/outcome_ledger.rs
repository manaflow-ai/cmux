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

mod common;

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
            return say("Landed the follow-up on feat-cmux-next.");
        }
        // The subagent's own prompt (a Chief turn names the task too, in `<open-items>`).
        if text.contains("REPORT-TASK") && !text.contains("<open-items>") {
            return say("Landed the sidebar fix on feat-cmux-next.");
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
    assert!(
        retry.contains("REPORT-QUESTION") || retry.contains("fix it"),
        "{retry}"
    );
    assert!(
        h.brain.untold_outcomes().is_empty(),
        "named in the retry: told"
    );
    assert!(host_posts(&h).is_empty(), "never host-post outcomes");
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
fn a_report_turn_that_names_the_workspace_title_needs_no_retry_and_no_agent_id() {
    let mut h = Harness::new(script(|_, prompt| {
        prompt
            .contains("[a1]")
            .then_some("Sidebar badge fix landed on feat-cmux-next.")
    }));
    report_task(&mut h, "Title: Sidebar badge fix\nREPORT-TASK fix it");
    assert!(
        h.brain.untold_outcomes().is_empty(),
        "naming the workspace title marks it told without a1"
    );
    h.brain.fire_outcome_checks_at(u64::MAX / 2);
    h.settle_posts();
    assert!(
        !prompts(&h).iter().any(|t| t.contains(UNTOLD_TAG)),
        "no retry turn"
    );
    assert!(host_posts(&h).is_empty(), "never host-post outcomes");
}

#[test]
fn a_new_user_task_after_a_told_outcome_suppresses_retry_exhaustion_noise() {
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
    assert!(
        harness.brain.untold_outcomes().is_empty(),
        "exhausted retryable-error noise must not enter untold or post to the person"
    );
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

/// A finished outcome the Chief's turn did not tell is never host-posted
/// as a synthetic pill; once its batching window passes, one `[untold]` retry
/// turn asks Chief to tell the person in its own words, naming the workspace
/// title rather than an `aN` id.
#[test]
fn an_untold_final_report_retries_through_chief_and_never_host_posts() {
    let mut h = Harness::new(script(|_, prompt| {
        if prompt.contains(UNTOLD_TAG) {
            Some("Sidebar polish landed on feat-cmux-next.")
        } else {
            None
        }
    }));
    report_task(&mut h, "Title: Sidebar polish\nREPORT-TASK fix it");
    assert_eq!(h.brain.untold_outcomes(), vec!["a1".to_owned()]);
    h.brain.fire_outcome_checks_at(u64::MAX / 2);
    h.settle_posts();
    assert!(
        host_posts(&h).is_empty(),
        "never host-post synthetic outcome bubbles: {:?}",
        host_posts(&h)
    );
    assert!(
        h.brain.untold_outcomes().is_empty(),
        "Chief told it in its own words"
    );
    let retry = prompts(&h)
        .into_iter()
        .find(|t| t.contains(UNTOLD_TAG))
        .expect("one [untold] retry turn");
    assert!(retry.contains("Sidebar polish"), "names the task: {retry}");
}

/// Retryable-error exhaustion (429) must never post a synthetic bubble to the
/// person and must never enter `[untold]`.
#[test]
fn retryable_error_exhaustion_never_posts_to_the_person() {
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
    settle_with_timers(&mut h);
    h.brain.fire_outcome_checks_at(u64::MAX / 2);
    settle_with_timers(&mut h);
    assert!(
        host_posts(&h).is_empty(),
        "never host-post 429 retryable-error bubbles: {:?}",
        host_posts(&h)
    );
    assert!(
        h.brain.untold_outcomes().is_empty(),
        "retryable-error exhaustion stays out of untold"
    );
    assert!(
        !h.owner
            .lock()
            .unwrap()
            .sends()
            .iter()
            .any(|(_, t)| t.contains("retryable error") || t.contains("retries are exhausted")),
        "no retryable-error noise posted to the person: {:?}",
        h.owner.lock().unwrap().sends()
    );
}

/// A result a Chief post already named is not retried or host-posted.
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

/// A judgment report (an open question) is never host-posted: the Chief's
/// turn answers it, so the chat gets no `[a1]` post from the host.
#[test]
fn a_judgment_report_is_not_host_posted() {
    let mut h = Harness::new(script(|_, _| None));
    report_task(&mut h, "REPORT-QUESTION fix it");
    assert!(!host_posted(&h), "no host post for a question");
    assert_eq!(h.brain.untold_outcomes(), vec!["a1".to_owned()]);
}
