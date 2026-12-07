use serde_json::json;

use super::{Kind, QueryReply, RowRef};
use crate::ops::{call, call_json};

fn sample_snapshot() -> serde_json::Value {
    json!({
        "tabs": [
            { "id": "t1", "title": "cmux sidebar", "detail": "~/fun/cmux", "workspace": "cmux" },
            { "id": "t2", "title": "codex", "detail": "~/fun/codex", "workspace": "tools" }
        ],
        "workspaces": [
            { "id": "w1", "name": "cmux", "detail": "~/fun/cmux" },
            { "id": "w2", "name": "docs", "detail": "~/fun/docs" }
        ],
        "history": [
            { "url": "https://github.com/manaflow-ai/cmux", "title": "cmux repo" }
        ],
        "bookmarks": [
            { "url": "https://linear.app/cmux", "title": "Linear cmux" }
        ],
        "actions": [
            { "id": "palette.newAgentChat", "title": "New Agent Chat", "keywords": ["ai", "agent"] }
        ],
        "chats": [
            { "key": "c1", "title": "Fix cmux sidebar jump", "updatedAt": 200.0 },
            { "key": "c2", "title": "cmux release checklist", "updatedAt": 300.0 }
        ],
        "folders": [
            "/Users/dev/fun/cmux",
            "/Users/dev/fun/docs"
        ],
        "agents": [
            { "id": "claude", "name": "Claude Code" },
            { "id": "codex", "name": "Codex" },
            { "id": "opencode", "name": "OpenCode" }
        ],
        "defaultAgent": "claude",
        "home": "/Users/dev"
    })
}

#[test]
fn empty_query_lists_open_tabs_then_workspaces() {
    let reply: QueryReply = serde_json::from_value(
        call("newtab.rank", &json!({ "snapshot": sample_snapshot(), "query": "", "kind": "agent" }))
            .unwrap(),
    )
    .unwrap();
    assert_eq!(
        reply.rows,
        vec![
            RowRef::Tab { index: 0 },
            RowRef::Tab { index: 1 },
            RowRef::Workspace { index: 0 },
            RowRef::Workspace { index: 1 },
        ]
    );
}

#[test]
fn bang_prefix_stays_on_lead_row_so_host_types_without_auto_exec() {
    let reply: QueryReply = serde_json::from_value(
        call("newtab.rank", &json!({ "snapshot": sample_snapshot(), "query": "!git status", "kind": "agent" }))
            .unwrap(),
    )
    .unwrap();
    assert_eq!(reply.resolved_kind, Kind::Agent);
    assert_eq!(reply.rows.first(), Some(&RowRef::Ask { text: "!git status".into() }));
}

#[test]
fn use_boost_orders_within_kind_without_crossing_kind_tiers() {
    let mut snap = sample_snapshot();
    snap["workspaces"] = json!([
        { "id": "w1", "name": "cmux-alpha" },
        { "id": "w2", "name": "cmux-beta" }
    ]);
    snap["tabs"] = json!([
        { "id": "t1", "title": "cmux-tab" }
    ]);
    snap["uses"] = json!({
        "workspace:w2": 500.0
    });
    let reply: QueryReply = serde_json::from_value(
        call("newtab.rank", &json!({ "snapshot": snap, "query": "cmux", "kind": "agent", "limit": 9 }))
            .unwrap(),
    )
    .unwrap();
    let tab_pos = reply.rows.iter().position(|r| r == &RowRef::Tab { index: 0 }).unwrap();
    let w2_pos = reply.rows.iter().position(|r| r == &RowRef::Workspace { index: 1 }).unwrap();
    let w1_pos = reply.rows.iter().position(|r| r == &RowRef::Workspace { index: 0 }).unwrap();
    assert!(tab_pos < w2_pos, "tab tier must remain above heavily used workspace");
    assert!(w2_pos < w1_pos, "heavily used workspace must outrank unused sibling workspace");
}

#[test]
fn limit_is_strictly_respected_even_with_small_cap() {
    let reply: QueryReply = serde_json::from_value(
        call("newtab.rank", &json!({ "snapshot": sample_snapshot(), "query": "claude cmux", "kind": "agent", "limit": 1 }))
            .unwrap(),
    )
    .unwrap();
    assert_eq!(reply.rows.len(), 1);
}

#[test]
fn named_agent_and_folder_leads_above_ask_unless_exact_tab_name() {
    // "claude cmux" names Claude Code + whole folder name "cmux" -> start leads above Ask
    let reply: QueryReply = serde_json::from_value(
        call("newtab.rank", &json!({ "snapshot": sample_snapshot(), "query": "claude cmux", "kind": "agent" }))
            .unwrap(),
    )
    .unwrap();
    assert_eq!(
        reply.rows.first(),
        Some(&RowRef::Start {
            harness: "claude".into(),
            agent: "Claude Code".into(),
            folder: "/Users/dev/fun/cmux".into(),
        })
    );
    assert!(matches!(reply.rows.get(1), Some(RowRef::Ask { text }) if text == "claude cmux"));

    // "codex" matches exact tab title "codex" -> Ask leads instead of agent start
    let exact: QueryReply = serde_json::from_value(
        call("newtab.rank", &json!({ "snapshot": sample_snapshot(), "query": "codex", "kind": "agent" }))
            .unwrap(),
    )
    .unwrap();
    assert!(matches!(exact.rows.first(), Some(RowRef::Ask { text }) if text == "codex"));
}

#[test]
fn install_query_and_drop_lifecycle_over_typed_bytes() {
    let install_bytes = serde_json::to_vec(&sample_snapshot()).unwrap();
    let installed: serde_json::Value =
        serde_json::from_slice(&call_json("newtab.install", &install_bytes).unwrap()).unwrap();
    let session = installed["session"].as_u64().unwrap();

    let query_bytes = serde_json::to_vec(&json!({
        "session": session,
        "query": "cmux",
        "kind": "browser",
        "limit": 9
    }))
    .unwrap();
    let reply: QueryReply =
        serde_json::from_slice(&call_json("newtab.query", &query_bytes).unwrap()).unwrap();
    assert_eq!(reply.resolved_kind, Kind::Browser);
    assert!(matches!(reply.rows.first(), Some(RowRef::Open { text }) if text == "cmux"));
    assert!(reply.rows.contains(&RowRef::Tab { index: 0 }));
    assert!(reply.rows.contains(&RowRef::Bookmark { index: 0 }));

    let drop_bytes = serde_json::to_vec(&json!({ "session": session })).unwrap();
    let dropped: serde_json::Value =
        serde_json::from_slice(&call_json("newtab.drop", &drop_bytes).unwrap()).unwrap();
    assert_eq!(dropped["dropped"], true);
    assert!(call_json("newtab.query", &query_bytes).is_err());
}
