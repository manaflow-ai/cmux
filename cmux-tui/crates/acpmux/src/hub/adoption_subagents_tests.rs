//! An adopted Claude Code chat shows its Agent calls as subagents (Leo, 2026-12-14: "still cant
//! see subagent transcripts............."): its log holds each one's `subagent_spawned` and end,
//! annotated with the subagent model as a live chat's are, the end naming the agent id its own
//! transcript is read by (`adopt_subagents.rs`).

use super::super::Hub;
use serde_json::{Value, json};
use std::path::{Path, PathBuf};
use std::sync::Arc;

fn home(name: &str) -> PathBuf {
    let home =
        std::env::temp_dir().join(format!("acpmux-adopt-subagents-{}-{name}", std::process::id()));
    let _ = std::fs::remove_dir_all(&home);
    std::fs::create_dir_all(home.join("projects/-work")).unwrap();
    home
}

fn hub(home: &Path) -> Arc<Hub> {
    let cfg: crate::config::Config = serde_json::from_value(json!({
        "harnesses": {"claude": {"kind": "claude-stdio", "argv": ["claude"],
            "env": {"CLAUDE_CONFIG_DIR": home}}},
        "defaultHarness": "claude", "store": {"mode": "memory"}
    }))
    .unwrap();
    let store = crate::store::open(&cfg.store, home).unwrap();
    let meta: crate::store::SessionMeta = serde_json::from_value(json!({
        "schema": crate::store::META_SCHEMA, "id": "chat", "name": "chat",
        "harness": "claude", "cwd": home, "status": "idle",
        "createdAt": 1, "updatedAt": 1, "agentSessionId": "s1"
    }))
    .unwrap();
    store.save(&meta).unwrap();
    Hub::new(cfg, store)
}

fn logged(hub: &Hub, kinds: &[&str]) -> Vec<(String, Value)> {
    let mut out = Vec::new();
    hub.store
        .scan_kinds("chat", kinds, &mut |rec| {
            out.push((rec.kind.clone(), rec.msg.clone()));
            true
        })
        .unwrap();
    out
}

#[tokio::test]
async fn an_adopted_chats_background_agents_show_as_subagents() {
    let home = home("adopt");
    let hub = hub(&home);
    let file = crate::adopt_subagents::fixture::background_session(
        &home.join("projects/-work"),
        [true, true, true],
    );
    let session = hub.resolve("chat").unwrap();
    assert!(hub.replay_adopted(&session, "claude", file).await);
    let kinds = ["subagent_spawned", "subagent_state_update", "subagent_progress", "tool_call"];
    let records = logged(&hub, &kinds);
    let order: Vec<&str> = records.iter().map(|(k, _)| k.as_str()).collect();
    assert_eq!(
        order,
        [
            "subagent_spawned",
            "tool_call",
            "subagent_state_update",
            "subagent_spawned",
            "tool_call",
            "subagent_state_update",
            "subagent_spawned",
            "tool_call",
            "subagent_state_update",
        ],
        "each Agent call is its subagent, spawned before the call and ended after it"
    );
    let spawned: Vec<&Value> =
        records.iter().filter(|(k, _)| k == "subagent_spawned").map(|(_, m)| m).collect();
    let first = &spawned[0]["params"];
    assert_eq!(first["update"]["subagentSessionId"], "chat/toolu_01SAREPRO0001");
    assert_eq!(first["update"]["task"], "Helper 1 checks part 1");
    // Annotated with the subagent model, as the tap annotates a live one.
    let model = &first["_meta"]["acpmux"]["subagents"][0];
    assert_eq!(model["id"], "chat/toolu_01SAREPRO0001");
    assert_eq!(model["toolCallId"], "toolu_01SAREPRO0001");
    let ends: Vec<&Value> =
        records.iter().filter(|(k, _)| k == "subagent_state_update").map(|(_, m)| m).collect();
    let end = &ends[0]["params"];
    assert_eq!(end["update"]["state"], "completed");
    assert_eq!(end["update"]["agentId"], format!("a{:016x}", 0xa11ce001u64));
    assert_eq!(end["_meta"]["acpmux"]["subagents"][0]["state"], "completed");
    // Past agents that ended: none runs.
    assert_eq!(session.subagents.lock().unwrap().running_count(), 0);
    let _ = std::fs::remove_dir_all(home);
}
