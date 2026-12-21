//! Warm compactor sessions start only for chat work. The host's start-up
//! probe builds one tiny node at every launch; the Claude Code a warm-up
//! would start after it sat idle until the idle reap (about 100 MB at
//! launch, before anyone wrote to the Chief).

use crate::common;

use common::*;
use optchat_chief::acpmux::Family;
use optchat_chief::compactor::{AcpmuxCompactor, CompactorSpec, compactor_spec};
use serde_json::json;

fn warm_sessions(agents: &FakeAgents) -> Vec<String> {
    agents
        .inner
        .lock()
        .unwrap()
        .specs
        .iter()
        .map(|s| s.name.clone())
        .filter(|name| name.contains("-warm-"))
        .collect()
}

#[test]
fn the_start_up_probe_leaves_no_warm_claude_code_running() {
    let dir = tempfile::tempdir().unwrap();
    let agents = FakeAgents::new(Box::new(|_, _| {
        vec![
            json!({"dir": "mux", "kind": "turn_started", "msg": {}}),
            update(
                "agent_message_chunk",
                json!({"content": {"type": "text", "text": "user: ping"}}),
            ),
            json!({"dir": "mux", "kind": "turn_end", "msg": {"stopReason": "end_turn"}}),
        ]
    }));
    let home = dir.path().join("mux");
    let paths = optchat_chief::paths::Paths::new(&home);
    let spec = CompactorSpec {
        work: dir.path().join("work"),
        ..compactor_spec(&paths, &home, "claude-sr", Family::Claude, None)
    };
    // Not shared: a warm-up runs on the caller's thread, so the assertions
    // below see it without waiting.
    let compactor = AcpmuxCompactor::new(agents.clone(), spec, slots()).with_warm(2);

    optchat_host::probe(&compactor, "SYS").unwrap();
    assert_eq!(
        warm_sessions(&agents),
        Vec::<String>::new(),
        "the start-up probe started a warm compactor session"
    );

    // A chat node still leaves one warm for the next node.
    let request = optchat_host::CompactRequest {
        imported: false,
        node: optchat_host::NodeId::new(0, 0),
        system: "SYS".into(),
        context: "<chat>\n</chat>".into(),
        step: "STEP".into(),
        cut: None,
    };
    optchat_host::run_node(&compactor, &request).unwrap();
    assert_eq!(warm_sessions(&agents).len(), 1);
}

#[test]
fn switching_speed_never_sweeps_an_in_flight_session_on_the_same_slots() {
    use optchat_host::{CompactModel, CompactRequest, NodeId};
    let dir = tempfile::tempdir().unwrap();
    let agents = FakeAgents::new(Box::new(|_, _| {
        vec![
            json!({"dir":"mux","kind":"turn_started","msg":{}}),
            update(
                "agent_message_chunk",
                json!({"content":{"type":"text","text":"user: ping"}}),
            ),
            json!({"dir":"mux","kind":"turn_end","msg":{"stopReason":"end_turn"}}),
        ]
    }));
    let home = dir.path().join("mux");
    let paths = optchat_chief::paths::Paths::new(&home);
    let spec = CompactorSpec {
        work: dir.path().join("work"),
        ..compactor_spec(&paths, &home, "codex", Family::Codex, Some("gpt-6.3-astra"))
    };
    let shared = slots();
    let first = AcpmuxCompactor::new(agents.clone(), spec.clone(), shared.clone()).with_warm(2);
    let second = AcpmuxCompactor::new(
        agents.clone(),
        CompactorSpec {
            fast: true,
            ..spec.clone()
        },
        shared.clone(),
    )
    .with_warm(2);
    let node = |n| CompactRequest {
        imported: false,
        node: NodeId::new(0, n),
        system: "SYS".into(),
        context: "<chat>hello</chat>".into(),
        step: "STEP".into(),
        cut: None,
    };
    optchat_host::run_node(&first, &node(0)).unwrap();
    let name = warm_sessions(&agents).pop().expect("a warm session");
    let running = node(1);
    first.call(&running, &[]).unwrap();
    {
        let mut inner = agents.inner.lock().unwrap();
        let warm_index = inner.specs.iter().position(|s| s.name == name).unwrap();
        assert_eq!(
            inner.prompt_sessions.last().unwrap(),
            &format!("s{}", warm_index + 1)
        );
        // find() simulates persisted sessions by returning the name as id.
        inner.taken.insert(name.clone());
        inner.ended.clear();
        inner.finds.clear();
    }
    let fast = node(2);
    second.call(&fast, &[]).unwrap();
    {
        let inner = agents.inner.lock().unwrap();
        assert!(
            !inner.ended.contains(&name),
            "lost the session that a node just borrowed"
        );
        assert!(!inner.finds.contains(&name));
        assert!(inner.specs.last().unwrap().fast);
    }
    first.end(&running);
    second.end(&fast);
    // A different range on the same host still clears its own orphan once.
    let other = AcpmuxCompactor::new(
        agents.clone(),
        CompactorSpec {
            slot_offset: 100,
            ..spec
        },
        shared,
    )
    .with_warm(2);
    optchat_host::run_node(&other, &node(3)).unwrap();
    assert!(
        agents
            .inner
            .lock()
            .unwrap()
            .finds
            .iter()
            .any(|n| n.ends_with("-warm-100"))
    );
}
