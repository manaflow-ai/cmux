use crate::common;
use common::*;
use optchat_host::*;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Arc;

#[test]
fn real_corrections_keep_their_own_budget_across_reports_and_tools() {
    let dir = tempfile::tempdir().unwrap();
    let mut config = config(optchat_core::VIEW).0;
    config.compactor_jobs = Some(4);
    let held = Arc::new(AtomicBool::new(true));
    let gate = held.clone();
    let model = Arc::new(Fake(move |r: &CompactRequest, _: &[Followup]| {
        while gate.load(Ordering::Acquire) {
            std::thread::sleep(std::time::Duration::from_millis(5));
        }
        Ok(Reply::text(summary(r.node, 320)))
    }));
    let chat = OptChat::open_with(dir.path(), config, model, Arc::new(SystemClock)).unwrap();
    chat.set_turn_active(true);
    let correction = format!("steer-please {}", long(0));
    let report = format!("agent-report {}", long(1));
    let mut messages = vec![NewMessage {
        key: Some("home#1".into()),
        ..NewMessage::new(Kind::User, &correction)
    }];
    messages.extend((0..30).map(|_| NewMessage::new(Kind::User, &report)));
    chat.append_with(&messages, |_| Vec::new()).unwrap();
    let busy = chat.status().busy.len();
    let view = chat.turn_input(None, 31).0.view;
    let tool = "z".repeat(475);
    let tools: Vec<_> = (0..1300)
        .map(|_| NewMessage::new(Kind::Tool, &tool))
        .collect();
    chat.append_with(&tools, |_| Vec::new()).unwrap();
    let compact = chat.render_compact_view();
    let full = chat.turn_input(None, 1331).0;
    held.store(false, Ordering::Release);
    assert_eq!(busy, 2);
    assert!(view.contains("steer-please"));
    assert!(view.contains("user: agent-report"));
    assert!(full.view.contains("steer-please"));
    assert!(compact.text.len() <= optchat_core::VIEW / 4);
}

#[test]
fn inspecting_a_trace_after_rollback_leaves_missing_previews_unavailable() {
    let dir = tempfile::tempdir().unwrap();
    let chat = open(dir.path(), optchat_core::VIEW, instant(250));
    let part = NodeId::new(0, 2);
    let old = Frozen {
        parts: vec![part],
        front: 3,
        unbuilt: vec![part],
        previews: vec![part],
        cuts: vec![],
        starts: vec![],
    };
    let (view, _) = chat.turn_input_at(&old, 3, 3);
    assert!(view.contains(optchat_core::PLACEHOLDER));
}
