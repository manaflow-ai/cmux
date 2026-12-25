//! Per-turn native routing must reach both the API and its usage trace.

use crate::common;

use std::collections::BTreeMap;
use std::sync::{Arc, Mutex};
use std::time::Duration;

use optchat_chief::acpmux::SessionSpec;
use optchat_chief::native::{CallError, ChatModel, Native, NativeConfig};
use optchat_chief::trace::Trace;
use optchat_chief::turn::TurnStart;
use serde_json::{Value, json};

#[derive(Default)]
struct RecordingModel(Mutex<Vec<Value>>);

impl ChatModel for RecordingModel {
    fn send(&self, body: &Value, _: &dyn Fn() -> bool) -> Result<Value, CallError> {
        let mut calls = self.0.lock().unwrap();
        calls.push(body.clone());
        Ok(json!({
            "id": format!("message-{}", calls.len()),
            "content": [{"type": "text", "text": "Done."}],
            "stop_reason": "end_turn",
            "usage": {"input_tokens": 5, "output_tokens": 2}
        }))
    }
}

fn native_in(dir: &std::path::Path, model: Arc<dyn ChatModel>) -> Native {
    Native::new(
        NativeConfig {
            model: "configured-model".into(),
            effort: Some("medium".into()),
            max_tokens: 128,
            server_fallback: false,
            system: "Answer briefly.".into(),
            cwd: dir.to_owned(),
            env: BTreeMap::new(),
            bash_timeout: Duration::from_secs(1),
            pwd_file: dir.join("pwd"),
        },
        model.clone(),
        Duration::ZERO,
    )
}

#[test]
fn native_turns_override_model_and_effort_without_changing_defaults() {
    let dir = tempfile::tempdir().unwrap();
    let chat = common::open_chat(&dir.path().join("chat"));
    let trace_dir = dir.path().join("trace");
    let model = Arc::new(RecordingModel::default());
    let native =
        native_in(dir.path(), model.clone()).with_trace(Trace::open(&trace_dir, false).unwrap());
    let cases = [
        (Some("claude-haiku-5-5"), Some("low")),
        (Some("claude-opus-5-5"), Some("medium")),
        (None, None),
    ];
    for (n, (model, effort)) in cases.into_iter().enumerate() {
        let start = TurnStart {
            key: format!("turn:native-route:{n}"),
            session: SessionSpec {
                model: model.map(str::to_owned),
                effort: effort.map(str::to_owned),
                ..Default::default()
            },
            blocks: vec![json!({"type": "text", "text": "Hello."})],
            limit: Some(Duration::from_secs(1)),
            ..Default::default()
        };
        let outcome = native.run(&chat, &start, &|_| {}, &Vec::new, &|| false);
        assert_eq!(outcome.error, None);
        assert_eq!(outcome.reply.as_deref(), Some("Done."));
    }

    let calls = model.0.lock().unwrap();
    assert_eq!(calls.len(), 3);
    let expected = [
        ("claude-haiku-5-5", "low"),
        ("claude-opus-5-5", "medium"),
        ("configured-model", "medium"),
    ];
    for (body, (model, effort)) in calls.iter().zip(expected) {
        assert_eq!(body["model"], model);
        assert_eq!(body["output_config"]["effort"], effort);
    }
    let mut requests = BTreeMap::new();
    for file in std::fs::read_dir(&trace_dir).unwrap() {
        let contents = std::fs::read_to_string(file.unwrap().path()).unwrap();
        for line in contents.lines() {
            let event: Value = serde_json::from_str(line).unwrap();
            if event["ev"] == "request" {
                requests.insert(event["turn"].as_str().unwrap().to_owned(), event);
            }
        }
    }
    assert_eq!(requests.len(), 3);
    for (n, (model, _)) in expected.into_iter().enumerate() {
        assert_eq!(requests[&format!("turn:native-route:{n}")]["model"], model);
    }
}

#[test]
fn native_brain_ignores_saved_model_unless_turn_routing_is_on() {
    use common::*;
    let dir = tempfile::tempdir().unwrap();
    let file = dir.path().join("engine.json");
    let trace_dir = dir.path().join("traces");
    let trace = Trace::open(&trace_dir, false).unwrap();
    let model = Arc::new(RecordingModel::default());
    let native = native_in(dir.path(), model.clone()).with_trace(trace.clone());
    let mut s = settings(dir.path());
    s.engine = optchat_chief::brain::Engine::Native(Arc::new(native));
    s.engine_file = Some(file.clone());
    let mut h = Harness::configured(
        dir,
        default_script(),
        Arc::new(Mutex::new(Owner {
            summary: Some(summary()),
            ..Owner::default()
        })),
        s,
        Arc::new(|_| {}),
    );
    h.brain.set_trace(trace);
    h.connect();
    for (routing, expected) in [
        (Some("off"), "configured-model"),
        (Some("auto"), "claude-sonnet-5-5"),
        (Some("off"), "configured-model"),
        (None, "configured-model"),
    ] {
        std::fs::write(
            &file,
            json!({"model": "gpt-6.1-sol", "effort": "high", "turn_routing": routing}).to_string(),
        )
        .unwrap();
        h.say("user_local", "Hello there");
        h.settle_posts();
        let calls = model.0.lock().unwrap();
        let body = calls.last().expect("the native request ran");
        assert_eq!(body["model"], expected);
        assert_eq!(body["output_config"]["effort"], "medium");
        let events = optchat_chief::report::read(&trace_dir, 0).unwrap();
        let end = events.iter().rev().find(|e| e["ev"] == "turn.end").unwrap();
        assert_eq!(end["model"], expected);
    }
    assert_eq!(model.0.lock().unwrap().len(), 4);
}

enum AcpmuxCrash {
    Adopted,
    Pending,
    FoldOnly,
}

#[test]
fn native_replacement_still_waits_for_an_adopted_acpmux_session() {
    wait_for_cleanup(AcpmuxCrash::Adopted);
}

#[test]
fn native_replacement_adopts_a_pending_acpmux_session_on_restart() {
    wait_for_cleanup(AcpmuxCrash::Pending);
}

#[test]
fn native_replacement_adopts_a_session_before_its_first_progress_update() {
    wait_for_cleanup(AcpmuxCrash::FoldOnly);
}

fn wait_for_cleanup(crash: AcpmuxCrash) {
    use common::*;
    use optchat_chief::acpmux::AgentEvent;
    use optchat_chief::brain::{Brain, Engine, Input};
    use optchat_chief::state::StateFile;
    use optchat_chief::turn::Orphan;

    let dir = tempfile::tempdir().unwrap();
    let model = Arc::new(RecordingModel::default());
    let initial = settings(dir.path());
    let mut h = Harness::configured(
        dir,
        default_script(),
        Arc::new(Mutex::new(Owner {
            summary: Some(summary()),
            ..Owner::default()
        })),
        initial,
        Arc::new(|_| {}),
    );
    let file = StateFile::new(&h.dir.path().join("host.json")).attach(h.chat.clone());
    let mut state = file.load();
    match crash {
        AcpmuxCrash::Adopted => state.orphans.push(Orphan {
            session: "old".into(),
            after: 0,
            owner_stopped: false,
        }),
        AcpmuxCrash::Pending | AcpmuxCrash::FoldOnly => {
            state.turn = Some(optchat_chief::state::PendingTurn {
                session: "old-name".into(),
                session_id: matches!(crash, AcpmuxCrash::Pending).then(|| "old".into()),
                ..Default::default()
            });
            if matches!(crash, AcpmuxCrash::FoldOnly) {
                h.chat
                    .put_state(&[optchat_chief::state::fold_write("old", 1)])
                    .unwrap();
            }
        }
    }
    file.save(&state).unwrap();
    let mut s = settings(h.dir.path());
    s.engine = Engine::Native(Arc::new(native_in(h.dir.path(), model.clone())));
    h.brain = Brain::new(
        h.chat.clone(),
        h.agents.clone(),
        s,
        file,
        h.tx.clone(),
        Arc::new(|_| {}),
    );
    h.agents.inner.lock().unwrap().end_error = Some("retry cleanup".into());
    h.connect();
    h.say("user_local", "now switch to the native engine");
    while let Ok(input) = h.rx.recv_timeout(Duration::from_millis(200)) {
        h.brain.step(input);
    }
    assert!(model.0.lock().unwrap().is_empty());
    h.agents.inner.lock().unwrap().end_error = None;
    h.brain.step(Input::from(AgentEvent::Up(Vec::new())));
    h.settle_posts();
    assert_eq!(model.0.lock().unwrap().len(), 1);
}

#[test]
fn one_native_boundary_delivers_both_owner_edits_around_a_waiting_report() {
    native_edits(false);
}

#[test]
fn a_same_chat_watch_note_cannot_delay_the_owners_correction() {
    native_edits(true);
}

fn native_edits(with_note: bool) {
    use common::*;
    use optchat_chief::brain::Input;
    #[derive(Default)]
    struct ToolThenAnswer(Mutex<Vec<Value>>);
    impl ChatModel for ToolThenAnswer {
        fn send(&self, body: &Value, _: &dyn Fn() -> bool) -> Result<Value, CallError> {
            let mut calls = self.0.lock().unwrap();
            calls.push(body.clone());
            if calls.len() == 1 {
                return Ok(json!({
                    "id":"first", "stop_reason":"tool_use",
                    "content":[{"type":"tool_use","id":"status","name":"bash","input":{"command":"printf ready"}}],
                    "usage":{"input_tokens":10,"output_tokens":2}
                }));
            }
            Ok(json!({
                "id":format!("answer-{}", calls.len()),"stop_reason":"end_turn",
                "content":[{"type":"text","text":"Noted."}],
                "usage":{"input_tokens":10,"output_tokens":2}
            }))
        }
    }
    let dir = tempfile::tempdir().unwrap();
    let model = Arc::new(ToolThenAnswer::default());
    let mut s = settings(dir.path());
    s.engine = optchat_chief::brain::Engine::Native(Arc::new(native_in(dir.path(), model.clone())));
    let mut h = Harness::configured(
        dir,
        default_script(),
        Arc::new(Mutex::new(Owner {
            summary: Some(summary()),
            ..Owner::default()
        })),
        s,
        Arc::new(|_| {}),
    );
    h.connect();
    h.say("user_local", "check status first");
    let boundary = loop {
        let input = h.rx.recv_timeout(Duration::from_secs(10)).unwrap();
        if matches!(input, Input::Boundary { .. }) {
            break input;
        }
        h.brain.step(input);
    };
    // The edits arrive before the brain delivers the tool boundary.
    h.say("user_local", "GO-AHEAD-116");
    let report = {
        let mut owner = h.owner.lock().unwrap();
        let mut m = message(owner.messages.len() as u64 + 1, "user_local", "REPORT-116");
        m.client_msg_id = "agent~unverified~fyi~~status".into();
        owner.messages.push(m.clone());
        m
    };
    h.brain
        .step(Input::from(optchat_chief::daemon::DaemonEvent::Changed {
            conversation: CONV.into(),
            change: cmux_conversation::Change::Message {
                message: report.clone(),
            },
        }));
    if with_note {
        h.brain.step(Input::SpawnStartNote {
            text: "ROUTINE-116".into(),
        });
    }
    h.say("user_local", "CANCEL-116");
    h.brain.step(boundary);
    h.settle_posts();
    let calls = model.0.lock().unwrap();
    let next = calls[1]["messages"].to_string();
    assert!(
        next.contains("GO-AHEAD-116") && next.contains("CANCEL-116"),
        "{next}"
    );
    assert!(next.find("GO-AHEAD-116") < next.find("CANCEL-116"));
    assert!(!next.contains("REPORT-116"));
    if with_note {
        assert!(!next.contains("ROUTINE-116"));
        assert!(calls[2]["messages"].to_string().contains("ROUTINE-116"));
    }
    assert_eq!(calls.len(), 3);
    assert!(calls[2]["messages"].to_string().contains("REPORT-116"));
    assert_eq!(h.brain.state().last_answers, [report.id]);
}
