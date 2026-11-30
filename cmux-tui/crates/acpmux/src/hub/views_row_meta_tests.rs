//! `Session::row_meta`'s tests: a list row built from the lean copy is the row the whole meta
//! gives, and the meta keeps every field the copy leaves out.

use super::*;
use serde_json::json;

fn hub() -> std::sync::Arc<Hub> {
    let cfg: crate::config::Config =
        serde_json::from_value(json!({"store": {"mode": "memory"}})).unwrap();
    Hub::new(
        cfg.clone(),
        crate::store::open(&cfg.store, std::path::Path::new("/nonexistent")).unwrap(),
    )
}

#[tokio::test]
async fn lean_meta_row_is_the_whole_meta_row() {
    let hub = hub();
    let mut meta: SessionMeta = serde_json::from_value(json!({
        "schema": crate::store::META_SCHEMA, "id": "s1", "name": "s1",
        "harness": "claude", "family": "claude", "cwd": "/w", "status": "idle",
        "createdAt": 1, "updatedAt": 1, "preview": "hello",
    }))
    .unwrap();
    meta.harness_argv = vec!["claude".into(), "--flag".into()];
    meta.spawn_argv = Some(vec!["claude".into(), "--resume".into()]);
    meta.agent_info = Some(json!({"name": "claude-code", "version": "9"}));
    meta.agent_capabilities =
        Some(json!({"loadSession": true, "promptCapabilities": {"image": true}}));
    meta.context_breakdown =
        Some(json!({"total": 1234, "parts": [{"label": "system", "tokens": 1000}]}));
    meta.cmux_context = Some(vec![
        serde_json::from_value(json!({
            "id": "rules", "source": "cmux", "label": "Rules", "tokens": 42,
            "included": true, "editable": false, "measurement": "estimated",
        }))
        .unwrap(),
    ]);
    let session = hub.make_session(meta.clone());
    hub.sessions.lock().unwrap().insert(session.id.clone(), session.clone());
    hub.update_live_session_index(&session);

    for with_tools in [false, true] {
        let lean = hub.row_inputs(&session, with_tools, None);
        let whole = hub.row_inputs_from(&session, session.meta(), with_tools, None);
        assert_eq!(lean, whole, "with_tools={with_tools}");
    }

    let copy = session.row_meta();
    assert!(
        copy.cmux_context.is_none() && copy.spawn_argv.is_none() && copy.harness_argv.is_empty()
    );
    assert!(
        copy.agent_info.is_none()
            && copy.agent_capabilities.is_none()
            && copy.context_breakdown.is_none()
    );
    let kept = session.meta();
    assert_eq!(kept.harness_argv, meta.harness_argv);
    assert_eq!(kept.spawn_argv, meta.spawn_argv);
    assert_eq!(kept.agent_info, meta.agent_info);
    assert_eq!(kept.agent_capabilities, meta.agent_capabilities);
    assert_eq!(kept.context_breakdown, meta.context_breakdown);
    assert_eq!(kept.cmux_context, meta.cmux_context);
}
