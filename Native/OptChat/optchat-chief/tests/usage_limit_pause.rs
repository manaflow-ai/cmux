//! Usage-limit pause: when the Chief's turn harness hits an account usage
//! limit (e.g. Codex "You’ve hit your usage limit..."), the host pauses at
//! once instead of letting automations, wakes, check-ins, subagent reports,
//! or retry ledgers fire doomed turns into the same limit.

use crate::common;

use std::collections::BTreeMap;
use std::sync::mpsc::channel;
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use common::*;
use optchat_chief::acpmux::Family;
use optchat_chief::automations::Event;
use optchat_chief::brain::{EngineRequest, Input, ReactionFields, Settings};
use optchat_chief::subagents::{Spawner, SubagentSettings};
use optchat_chief::tools::{Call, Orchestrator};
use serde_json::{Value, json};

/// Exact Codex usage-limit error (including curly apostrophe U+2019).
const CODEX_LIMIT: &str = "You’ve hit your usage limit. Visit https://chatgpt.com/settings/usage to purchase more credits or try again at Dec 26th, 2026 1:59 PM.";

/// Script that emits `turn_error` whenever `fail_with` holds an error, else
/// delegates to `default_script`.
fn toggle_error_script(fail_with: Arc<Mutex<Option<String>>>) -> Script {
    let ok = default_script();
    Box::new(move |turn, blocks| {
        if let Some(error) = fail_with.lock().unwrap().clone() {
            vec![
                json!({"dir": "mux", "kind": "turn_started", "msg": {}}),
                json!({"dir": "mux", "kind": "turn_error", "msg": {"error": error}}),
            ]
        } else {
            ok(turn, blocks)
        }
    })
}

fn harness_with_engines(
    dir: tempfile::TempDir,
    owner: Arc<Mutex<Owner>>,
    script: Script,
) -> Harness {
    let engine_file = dir.path().join("engine.json");
    let families = BTreeMap::from([
        ("codex-app-server".to_owned(), Family::Codex),
        ("claude".to_owned(), Family::Claude),
    ]);
    let s = Settings {
        harness: "codex-app-server".into(),
        engine_file: Some(engine_file),
        families,
        ..common::settings(dir.path())
    };
    let h = Harness::configured(dir, script, owner, s, Arc::new(|_: &str| {}));
    {
        let mut inner = h.agents.inner.lock().unwrap();
        inner.catalog = Some(json!({
            "harnesses": {
                "codex-app-server": {"kind": "acp", "argv": ["/usr/bin/codex", "app-server"], "family": "codex"},
                "claude": {"kind": "claude-stdio", "argv": ["/usr/bin/claude"], "family": "claude"},
            },
            "defaultHarness": "codex-app-server"
        }));
    }
    h
}

fn prompts(h: &Harness) -> usize {
    h.agents.inner.lock().unwrap().prompts.len()
}

fn sends(h: &Harness) -> Vec<String> {
    h.owner
        .lock()
        .unwrap()
        .sends()
        .into_iter()
        .map(|(_, text)| text)
        .collect()
}

fn engine_get(h: &mut Harness) -> Value {
    let (reply, answer) = channel();
    h.brain.step(Input::Engine {
        request: EngineRequest::Show,
        reply,
    });
    answer.recv_timeout(WAIT).unwrap()
}

fn set_harness(h: &mut Harness, harness: &str) -> Value {
    let (reply, answer) = channel();
    h.brain.step(Input::Engine {
        request: EngineRequest::Set {
            harness: Some(harness.to_owned()),
            model: Some("default".to_owned()),
            effort: Some("default".to_owned()),
            speed: Some("default".to_owned()),
            compactor_speed: None,
            compactor_harness: None,
            compactor_model: None,
            turn_routing: None,
            reactions: Box::new(ReactionFields::default()),
        },
        reply,
    });
    answer.recv_timeout(WAIT).unwrap()
}

fn spawner(h: &Harness) -> Arc<Spawner> {
    Arc::new(Spawner::new(
        h.chat.clone(),
        h.agents.clone(),
        SubagentSettings {
            harness: "codex-app-server".into(),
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

fn run_tool<T: Send + 'static>(h: &mut Harness, f: impl FnOnce() -> T + Send + 'static) -> T {
    let worker = std::thread::spawn(f);
    while !worker.is_finished() {
        if let Ok(input) = h.rx.recv_timeout(Duration::from_millis(10)) {
            h.brain.step(input);
        }
    }
    worker.join().unwrap()
}

fn drain(h: &mut Harness) {
    let deadline = Instant::now() + Duration::from_millis(150);
    while Instant::now() < deadline {
        if let Ok(input) = h.rx.recv_timeout(Duration::from_millis(15)) {
            h.brain.step(input);
        }
    }
}

#[test]
fn codex_usage_limit_pauses_chief_immediately_and_blocks_autonomous_wakes() {
    let dir = tempfile::tempdir().unwrap();
    let owner = Arc::new(Mutex::new(Owner {
        summary: Some(summary()),
        ..Owner::default()
    }));
    let fail = Arc::new(Mutex::new(Some(CODEX_LIMIT.to_owned())));
    let mut h = harness_with_engines(dir, owner, toggle_error_script(fail));
    h.connect();

    // Register a scheduled automation and an agent-done automation before hitting the limit.
    let sp = spawner(&h);
    let added = run_tool(&mut h, move || {
        let call = match Call::parse(
            "automation",
            &json!({"action": "add", "name": "Half-hourly check", "prompt": "check status", "cron": "*/30 * * * *"}),
        )
        .unwrap()
        {
            Call::Automation(call) => call,
            other => panic!("{other:?}"),
        };
        sp.automation(call)
    })
    .unwrap();
    assert!(added.starts_with("outcome: done"), "{added}");

    let sp = spawner(&h);
    let added_event = run_tool(&mut h, move || {
        let call = match Call::parse(
            "automation",
            &json!({"action": "add", "name": "On done", "prompt": "summarize done", "event": "agent_done"}),
        )
        .unwrap()
        {
            Call::Automation(call) => call,
            other => panic!("{other:?}"),
        };
        sp.automation(call)
    })
    .unwrap();
    assert!(added_event.starts_with("outcome: done"), "{added_event}");

    let sp = spawner(&h);
    let slept = run_tool(&mut h, move || {
        let call =
            match Call::parse("sleep", &json!({"seconds": 60, "note": "check build"})).unwrap() {
                Call::Sleep(call) => call,
                other => panic!("{other:?}"),
            };
        sp.sleep(call)
    })
    .unwrap();
    assert!(slept.starts_with("outcome: done"), "{slept}");

    // Turn 0 hits the Codex usage limit.
    h.say("user_local", "check CI");
    h.settle_posts();

    assert_eq!(prompts(&h), 1, "usage limit is not retried");
    let posted = sends(&h);
    assert_eq!(posted.len(), 1, "{posted:?}");
    assert!(
        posted[0].contains("hit your usage limit"),
        "posts the harness error: {}",
        posted[0]
    );
    assert!(
        posted[0].contains("Chief is paused until you switch engines or send a message."),
        "tells the person Chief is paused: {}",
        posted[0]
    );

    let hold = h
        .brain
        .usage_limit_hold()
        .expect("Chief enters usage-limit pause immediately");
    assert_eq!(hold.harness, "codex-app-server");
    assert!(hold.reason.contains("hit your usage limit"));

    let engine = engine_get(&mut h);
    assert_eq!(engine["usage_limit_pause"]["harness"], "codex-app-server");

    let prewarms_before = h.agents.inner.lock().unwrap().prewarms.len();

    // Automations, event automations, sleep wakes, peer notes, and ledger timers
    // must not fire doomed turns while paused.
    let far_future = h.brain.automations()[0].next_ms.unwrap() + 60_000;
    h.brain.fire_automations_at(far_future);
    h.brain.automation_event(Event::AgentDone {
        id: "a1".into(),
        title: "build".into(),
        run_ms: 1,
        report: "done".into(),
    });
    let wake_due = h.brain.pending_wakes()[0].at_ms + 1_000;
    h.brain.fire_wakes_at(wake_due);
    h.brain.fire_reply_checks_at(far_future);
    h.brain.fire_outcome_checks_at(far_future);
    h.brain.step(Input::PeerChiefNote {
        text: "[chief:peer] status ping".into(),
    });
    h.brain.on_timer();
    drain(&mut h);

    assert_eq!(prompts(&h), 1, "no autonomous turn starts while paused");
    assert_eq!(sends(&h).len(), 1, "no repeated failure spam");
    assert_eq!(
        h.agents.inner.lock().unwrap().prewarms.len(),
        prewarms_before,
        "does not prewarm the exhausted harness while paused"
    );
    assert_eq!(
        h.brain.pending_wakes().len(),
        1,
        "pending wakes stay saved instead of being dropped"
    );

    // Manual "run now" on an automation is refused while paused instead of
    // mutating run counts and silently parking the note.
    let run_now = h
        .brain
        .automations_control(optchat_chief::brain::AutomationsRequest::Update {
            id: "au1".into(),
            action: "run".into(),
        });
    assert!(
        run_now["error"]["message"]
            .as_str()
            .is_some_and(|m| m.contains("paused")),
        "expected pause refusal for manual automation run: {run_now}"
    );
    assert_eq!(h.brain.automations()[0].runs, 0);
}

#[test]
fn usage_limit_pause_persists_across_restart_and_resumes_when_engine_switches() {
    let dir = tempfile::tempdir().unwrap();
    let owner = Arc::new(Mutex::new(Owner {
        summary: Some(summary()),
        ..Owner::default()
    }));

    let fail = Arc::new(Mutex::new(Some(CODEX_LIMIT.to_owned())));
    let mut h = harness_with_engines(dir, owner.clone(), toggle_error_script(fail));
    h.connect();

    let sp = spawner(&h);
    run_tool(&mut h, move || {
        let call = match Call::parse(
            "automation",
            &json!({"action": "add", "name": "Periodic", "prompt": "periodic check", "cron": "*/30 * * * *"}),
        )
        .unwrap()
        {
            Call::Automation(call) => call,
            other => panic!("{other:?}"),
        };
        sp.automation(call)
    })
    .unwrap();

    h.say("user_local", "status?");
    h.settle_posts();
    assert!(h.brain.usage_limit_hold().is_some());

    // Simulate a host restart on the same SQLite state and engine.json.
    let Harness {
        dir,
        brain,
        chat,
        agents,
        tx,
        rx,
        ..
    } = h;
    drop(brain);
    drop(agents);
    drop(tx);
    drop(rx);
    drop(chat);
    let mut h = harness_with_engines(dir, owner.clone(), default_script());
    h.connect();

    assert!(
        h.brain.usage_limit_hold().is_some(),
        "usage-limit pause survives a host restart"
    );

    // Queue a background note while still paused on codex-app-server.
    let due_before = h.brain.automations()[0].next_ms.unwrap();
    h.brain.fire_automations_at(due_before + 60_000);
    h.brain.step(Input::PeerChiefNote {
        text: "[chief:peer] held background update".into(),
    });
    drain(&mut h);
    assert_eq!(prompts(&h), 0, "still paused after restart");

    // Switching the Chief's engine to Claude ends the pause and immediately
    // runs the held background update on Claude.
    let switched = set_harness(&mut h, "claude");
    assert!(
        switched["usage_limit_pause"].is_null(),
        "engine.set clears usage_limit_pause: {switched}"
    );
    assert!(h.brain.usage_limit_hold().is_none());

    h.step_to_prompts(1);
    h.settle_posts();
    let inner = h.agents.inner.lock().unwrap();
    assert_eq!(inner.prompts.len(), 1);
    assert_eq!(
        inner.specs.last().unwrap().harness,
        "claude",
        "held work runs on the newly chosen harness"
    );
    assert!(
        Value::Array(inner.prompts[0].clone())
            .to_string()
            .contains("held background update"),
        "held work was preserved across the pause"
    );
}

#[test]
fn owner_retry_or_message_resumes_pause_and_repauses_if_limit_still_holds() {
    let dir = tempfile::tempdir().unwrap();
    let owner = Arc::new(Mutex::new(Owner {
        summary: Some(summary()),
        ..Owner::default()
    }));
    let fail = Arc::new(Mutex::new(Some(CODEX_LIMIT.to_owned())));
    let mut h = harness_with_engines(dir, owner, toggle_error_script(fail.clone()));
    h.connect();

    let first = h.say("user_local", "ship the build");
    h.settle_posts();
    assert_eq!(prompts(&h), 1);
    assert!(h.brain.usage_limit_hold().is_some());

    // A held background note sits in the queue while paused, and must not make
    // Retry report "busy".
    h.brain.step(Input::PeerChiefNote {
        text: "[chief:peer] background ping".into(),
    });
    drain(&mut h);
    assert_eq!(prompts(&h), 1);

    // Clicking Retry tries once; since the limit still holds, Chief re-pauses
    // immediately instead of looping.
    let (reply, answer) = channel();
    h.brain.step(Input::Retry {
        message: first.id.clone(),
        reply,
    });
    let retried = answer.recv_timeout(WAIT).unwrap();
    assert_eq!(retried["retried"], true, "{retried}");
    h.step_to_prompts(2);
    h.settle_posts();
    assert_eq!(prompts(&h), 2);
    assert!(
        h.brain.usage_limit_hold().is_some(),
        "re-pauses immediately if the usage limit still holds"
    );

    // Once credits are added (error clears), a new owner message resumes Chief
    // and succeeds.
    *fail.lock().unwrap() = None;
    h.say("user_local", "try again now");
    h.step_to_prompts(3);
    h.settle_posts();
    assert_eq!(prompts(&h), 3);
    assert!(
        h.brain.usage_limit_hold().is_none(),
        "successful turn leaves Chief unpaused"
    );
    assert!(
        sends(&h).last().unwrap().contains("answer 2"),
        "{:?}",
        sends(&h)
    );
}

#[test]
fn owner_message_queued_during_failing_turn_does_not_immediately_unpause() {
    let dir = tempfile::tempdir().unwrap();
    let owner = Arc::new(Mutex::new(Owner {
        summary: Some(summary()),
        ..Owner::default()
    }));
    let fail = Arc::new(Mutex::new(Some(CODEX_LIMIT.to_owned())));
    let mut h = harness_with_engines(dir, owner, toggle_error_script(fail.clone()));
    h.agents.hold(true);
    h.connect();

    h.say("user_local", "first request");
    while prompts(&h) == 0 {
        h.poll_step();
    }

    // A second message arrives while turn 0 is already in flight.
    h.say("user_local", "second request while running");
    h.agents.hold(false);
    h.agents.release();
    drain(&mut h);

    assert_eq!(
        prompts(&h),
        1,
        "the in-flight message does not immediately trigger a second doomed turn"
    );
    assert!(h.brain.usage_limit_hold().is_some());

    // Even across a host restart, the pre-pause unlogged owner message must not
    // immediately unpause Chief and fire a doomed turn into the same limit.
    let Harness {
        dir,
        brain,
        chat,
        agents,
        tx,
        rx,
        owner,
        ..
    } = h;
    drop(brain);
    drop(agents);
    drop(tx);
    drop(rx);
    drop(chat);
    let mut h = harness_with_engines(dir, owner, toggle_error_script(fail.clone()));
    h.connect();
    drain(&mut h);
    assert_eq!(
        prompts(&h),
        0,
        "replayed pre-pause unlogged message stays paused after restart"
    );
    assert!(h.brain.usage_limit_hold().is_some());

    // Switching engines immediately picks up the queued second request.
    *fail.lock().unwrap() = None;
    set_harness(&mut h, "claude");
    h.step_to_prompts(1);
    h.settle_posts();
    assert_eq!(prompts(&h), 1);
    assert!(
        Value::Array(h.agents.inner.lock().unwrap().prompts[0].clone())
            .to_string()
            .contains("second request while running")
    );
}
