//! A compactor node whose session name acpmux still holds, and will not let go of (its purge is
//! refused: an unreadable chat "may be a fork" of every chat a purge ends), gets a fresh name
//! and is built. It was not: every try asked for the same taken name, failed at once, and the
//! node stayed stuck for days (default Chief 2e448bc2, Nov 9-11 2026: 67 merges stuck, every
//! later message "(not summarized yet)").

use crate::common;

use std::sync::Arc;

use common::*;
use optchat_chief::acpmux::Family;
use optchat_chief::compactor::{AcpmuxCompactor, CompactorSpec, compactor_spec};
use serde_json::json;

fn request(node: optchat_host::NodeId) -> optchat_host::CompactRequest {
    optchat_host::CompactRequest {
        imported: false,
        node,
        system: "SYS".into(),
        context: "<chat>\n</chat>\n".into(),
        step: format!("STEP {}", node.name()),
        cut: None,
    }
}

fn compactor(dir: &std::path::Path, agents: &Arc<FakeAgents>) -> (AcpmuxCompactor, String) {
    agents.inner.lock().unwrap().system_prompts = true;
    let home = dir.join("mux");
    let paths = optchat_chief::paths::Paths::new(&home);
    let spec = CompactorSpec {
        work: dir.join("work"),
        ..compactor_spec(&paths, &home, "claude-sr", Family::Claude, None)
    };
    let name = spec.name.clone();
    (AcpmuxCompactor::new(agents.clone(), spec, slots()), name)
}

fn answers() -> Script {
    Box::new(|_, _| {
        vec![update(
            "agent_message_chunk",
            json!({"content": {"type": "text", "text": "user: ping"}}),
        )]
    })
}

#[test]
fn memory_review_reaction_and_image_keep_distinct_usage_labels() {
    use optchat_chief::brain::images::Describe;
    use optchat_chief::brain::{JudgeAsk, ReactionJudge};
    use optchat_chief::dream::{DreamModel, JudgeDream};
    use optchat_chief::trace::Trace;

    let dir = tempfile::tempdir().unwrap();
    let traces = dir.path().join("traces");
    let agents = FakeAgents::new(answers());
    let (backend, _) = compactor(dir.path(), &agents);
    let logs = Arc::new(std::sync::Mutex::new(Vec::new()));
    let output = logs.clone();
    let backend = Arc::new(
        backend
            .with_trace(Trace::open(&traces, false).unwrap())
            .with_log(Arc::new(move |line| {
                output.lock().unwrap().push(line.to_owned())
            })),
    );
    backend
        .describe(vec![json!({"type":"text","text":"image"})])
        .unwrap();
    backend
        .judge(&JudgeAsk {
            harness: None,
            model: Some("classifier-choice".to_owned()),
            effort: None,
            prompt: "reaction".to_owned(),
        })
        .unwrap();
    let review = JudgeDream {
        judge: backend,
        pick_route: Arc::new(|| (None, Some("review-choice".to_owned()))),
    };
    review.ask("instructions", "memory").unwrap();
    let mut labels = Vec::new();
    for path in std::fs::read_dir(traces).unwrap() {
        let content = std::fs::read_to_string(path.unwrap().path()).unwrap();
        for line in content.lines() {
            let event: serde_json::Value = serde_json::from_str(line).unwrap();
            if event["ev"] == "node" {
                labels.push(event["node"].as_str().unwrap().to_owned());
            }
        }
    }
    labels.sort();
    assert_eq!(labels, ["describe", "memory_review", "reaction"]);
    let logs = logs.lock().unwrap();
    assert_eq!(
        logs.iter()
            .filter(|line| line.contains("image description"))
            .count(),
        1
    );
    assert!(
        logs.iter()
            .any(|line| line.contains("reaction") && line.contains("classifier-choice"))
    );
    assert!(
        logs.iter()
            .any(|line| line.contains("memory review") && line.contains("review-choice"))
    );
}

#[test]
fn auxiliary_failures_and_served_models_reach_the_ledger() {
    use optchat_chief::brain::images::Describe;
    use optchat_chief::brain::{JudgeAsk, ReactionJudge};
    use optchat_chief::trace::Trace;

    let dir = tempfile::tempdir().unwrap();
    let traces = dir.path().join("traces");
    let agents = FakeAgents::new(Box::new(|_, _| {
        vec![
            json!({"dir":"in","kind":"claude.assistant","msg":{"type":"assistant","message":{
                "model":"claude-receipt","id":"msg_1","usage":{"input_tokens":2,"output_tokens":8}
            }}}),
            update(
                "agent_message_chunk",
                json!({"content":{"type":"text","text":"ready"}}),
            ),
        ]
    }));
    let (backend, _) = compactor(dir.path(), &agents);
    let backend = backend.with_trace(Trace::open(&traces, false).unwrap());
    let ask = JudgeAsk {
        harness: None,
        model: Some("claude-alias".to_owned()),
        effort: None,
        prompt: "question".to_owned(),
    };
    agents.inner.lock().unwrap().answer = Some(json!({"stopReason":"cancelled"}));
    assert!(backend.judge(&ask).is_err());
    agents.inner.lock().unwrap().answer = Some(json!({"stopReason":"max_tokens"}));
    assert!(
        backend
            .describe(vec![json!({"type":"text","text":"image"})])
            .is_err()
    );
    assert_eq!(backend.judge(&ask).unwrap(), "ready");
    let events = optchat_chief::report::read(&traces, 0).unwrap();
    let mut fold = optchat_chief::usage::Fold::new();
    let units: Vec<_> = events
        .iter()
        .filter_map(|e| fold.observe(e, "trace"))
        .collect();
    assert_eq!(units.len(), 3);
    assert_eq!(units[0].status.as_deref(), Some("error"));
    assert_eq!(units[1].status.as_deref(), Some("error"));
    assert_eq!(units[2].status.as_deref(), Some("ok"));
    for unit in units {
        assert_eq!(unit.model.as_deref(), Some("claude-receipt"));
    }
    assert!(
        events
            .iter()
            .any(|e| e["model"] == "claude-alias" && e["served_model"] == "claude-receipt")
    );
}

#[test]
fn a_retry_without_a_receipt_keeps_the_last_confirmed_model_for_this_route() {
    use optchat_chief::trace::Trace;
    let dir = tempfile::tempdir().unwrap();
    let traces = dir.path().join("traces");
    let agents = FakeAgents::new(Box::new(|i, _| {
        if i == 0 {
            vec![
                json!({"dir":"in","kind":"claude.assistant","msg":{"type":"assistant","message":{
                    "model":"claude-real","id":"msg_1","usage":{"input_tokens":12,"output_tokens":28}
                }}}),
                update(
                    "agent_message_chunk",
                    json!({"content":{"type":"text","text":"dense ".repeat(130)}}),
                ),
            ]
        } else {
            answers()(i, &[])
        }
    }));
    let (backend, _) = compactor(dir.path(), &agents);
    let backend = backend.with_trace(Trace::open(&traces, false).unwrap());
    let draft = request(optchat_host::NodeId::new(0, 12));
    assert_eq!(
        optchat_host::run_node(&backend, &draft).unwrap(),
        "user: ping"
    );
    let rows = optchat_chief::report::read(&traces, 0).unwrap();
    let node = rows.iter().find(|e| e["ev"] == "node").unwrap();
    assert_eq!(node["prompts"], 2);
    assert_eq!(node["served_model"], "claude-real");
}

#[test]
fn a_failed_retry_start_does_not_discard_the_first_paid_call() {
    use optchat_chief::trace::Trace;
    use optchat_host::{CompactModel, Followup};
    let dir = tempfile::tempdir().unwrap();
    let traces = dir.path().join("traces");
    let agents = FakeAgents::new(answers());
    let (backend, _) = compactor(dir.path(), &agents);
    let backend = backend.with_trace(Trace::open(&traces, false).unwrap());
    let draft = request(optchat_host::NodeId::new(0, 3));
    agents.inner.lock().unwrap().answer = Some(json!({
        "stopReason":"end_turn", "_meta":{"claude":{"cost_usd":0.04}}
    }));
    let reply = backend.call(&draft, &[]).unwrap();
    agents
        .inner
        .lock()
        .unwrap()
        .session_errors
        .insert("claude-sr".into(), "account unavailable".into());
    let retry = Followup {
        reply,
        retry: "rewrite".into(),
    };
    assert!(backend.call(&draft, &[retry]).is_err());
    backend.end(&draft);
    let rows = optchat_chief::report::read(&traces, 0).unwrap();
    let nodes: Vec<_> = rows.iter().filter(|e| e["ev"] == "node").collect();
    assert_eq!(nodes.len(), 1);
    assert_eq!(nodes[0]["prompts"], 1);
    assert_eq!(nodes[0]["cost_usd"], 0.04);
    assert_eq!(nodes[0]["ok"], false);
}

#[test]
fn a_missing_event_log_does_not_hide_why_an_auxiliary_request_stopped() {
    use optchat_chief::brain::images::Describe;
    let dir = tempfile::tempdir().unwrap();
    let agents = FakeAgents::new(answers());
    let (backend, _) = compactor(dir.path(), &agents);
    agents.inner.lock().unwrap().events_error = Some("events missing".to_owned());
    agents.inner.lock().unwrap().answer = Some(json!({"stopReason":"cancelled"}));
    assert!(
        backend
            .describe(vec![json!({"type":"text","text":"image"})])
            .unwrap_err()
            .contains("cancelled")
    );
}

#[test]
fn a_session_name_acpmux_keeps_taken_gets_a_fresh_name_and_the_node_is_built() {
    let dir = tempfile::tempdir().unwrap();
    let agents = FakeAgents::new(answers());
    let (compactor, base) = compactor(dir.path(), &agents);
    let node = optchat_host::NodeId::new(3, 25592);
    let old = format!("{base}-{}", node.name());
    {
        let mut inner = agents.inner.lock().unwrap();
        inner.taken.insert(old.clone());
        inner.end_error =
            Some("kill: chat 01a0's metadata does not read, and it may be a fork of 01a1".into());
    }
    let text = optchat_host::run_node(&compactor, &request(node))
        .unwrap_or_else(|e| panic!("the node stayed unbuilt behind a taken name: {e:?}"));
    assert_eq!(text, "user: ping");
    let names: Vec<String> = agents
        .inner
        .lock()
        .unwrap()
        .specs
        .iter()
        .map(|s| s.name.clone())
        .collect();
    assert_eq!(names.len(), 1, "one session started: {names:?}");
    assert_ne!(names[0], old, "the taken name was asked for again");
    assert!(
        names[0].starts_with(&old),
        "the fresh name still names the node: {names:?}"
    );
}

/// Two describe sessions (image descriptions, ids counting down from u64::MAX) of two host
/// runs never share a name: the count restarts at 0 with each host, so a run's first
/// description asked for the name the last run's first one still held.
#[test]
fn an_image_description_after_a_restart_does_not_reuse_the_last_runs_name() {
    let dir = tempfile::tempdir().unwrap();
    let agents = FakeAgents::new(answers());
    let (first, base) = compactor(dir.path(), &agents);
    let describe = optchat_host::NodeId::new(0, u64::MAX);
    // The last run's first description, left in acpmux (its end refused).
    let left = format!("{base}-{}", describe.name());
    agents.inner.lock().unwrap().taken.insert(left.clone());
    agents.inner.lock().unwrap().end_error = Some("kill: refused".into());
    let text = optchat_host::run_node(&first, &request(describe))
        .unwrap_or_else(|e| panic!("a description failed on the last run's name: {e:?}"));
    assert_eq!(text, "user: ping");
    let names: Vec<String> = agents
        .inner
        .lock()
        .unwrap()
        .specs
        .iter()
        .map(|s| s.name.clone())
        .collect();
    assert!(!names.contains(&left), "{names:?}");
}

#[test]
fn an_unselected_pi_review_model_does_not_inherit_the_summary_model() {
    use optchat_chief::dream::{DreamModel, JudgeDream};

    let dir = tempfile::tempdir().unwrap();
    let home = dir.path().join("mux");
    let paths = optchat_chief::paths::Paths::new(&home);
    let agents = FakeAgents::new(answers());
    agents.inner.lock().unwrap().catalog = Some(json!({"harnesses":{
        "pi":{"family":"pi","argv":["/bin/custom-pi-acp"]}
    }}));
    let spec = CompactorSpec {
        work: dir.path().join("work"),
        effort: Some("high".into()),
        ..compactor_spec(
            &paths,
            &home,
            "pi",
            Family::Other,
            Some("direct:morph-ultra/morph-kimik31"),
        )
    };
    let review = JudgeDream {
        judge: Arc::new(AcpmuxCompactor::new(agents.clone(), spec, slots())),
        pick_route: Arc::new(|| (Some("pi".into()), None)),
    };
    review.ask("instructions", "memory").unwrap();
    let inner = agents.inner.lock().unwrap();
    assert_eq!(inner.specs.len(), 1);
    assert_eq!(inner.specs[0].harness, "pi");
    assert_eq!(inner.specs[0].policy, "deny-all");
    assert_eq!(inner.specs[0].model, None);
    assert_eq!(inner.specs[0].effort, None);
}
