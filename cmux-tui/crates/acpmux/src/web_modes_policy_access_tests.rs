//! The person, 2026-12-14, on a DeepSeek chat with no permission chip: "does the deepseek harness
//! not have perms, is that right? no allow access and stuff like that". DeepSeek Harness
//! (`dsh --profile acp`, @deepseek-ai/dsh 0.3.0-rc.2) answers `session/new` with no `modes` and
//! no `mode` option, only `model` and `reasoning_effort`; its `acp` profile runs the
//! workspace-write sandbox with approval policy `ask`, and each ask reaches the client as
//! `session/request_permission` with `allow-once` and `reject-once` (dsh-acp `approval/request`).
//! So, as OpenCode, its chat takes cmux's own policy picks.

use super::family_has_access;
use crate::config::StoreMode;
use serde_json::json;

#[test]
fn deepseek_and_opencode_take_the_composer_policy_picks() {
    assert!(family_has_access("opencode"));
    assert!(family_has_access("deepseek"));
    for family in ["claude", "codex", "grok", "cursor", "antigravity", "pi", "gemini"] {
        assert!(!family_has_access(family), "{family}");
    }
}

fn meta(family: &str, policy: &str) -> crate::store::SessionMeta {
    serde_json::from_value(json!({
        "schema": crate::store::META_SCHEMA, "id": "s", "name": "s", "harness": family,
        "family": family, "cwd": "/tmp", "status": "idle", "createdAt": 1, "updatedAt": 2,
        "permissionPolicy": policy,
    }))
    .unwrap()
}

fn hub() -> std::sync::Arc<crate::hub::Hub> {
    let mut config: crate::config::Config = serde_json::from_value(json!({"harnesses": {
        "deepseek": {"argv": ["dsh", "--profile", "acp"], "family": "deepseek"},
    }}))
    .unwrap();
    config.store.mode = StoreMode::Memory;
    crate::hub::Hub::new(config, Box::new(crate::store::MemoryStore::default()))
}

/// A local DeepSeek chat at `ask` or `approve-all` says so in its enforcement, which is what draws
/// the composer's "Ask for approval" / "Full access" chip; a narrower policy keeps it off.
#[test]
fn a_local_deepseek_chat_reports_its_policy_picks() {
    let hub = hub();
    for policy in ["ask", "approve-all"] {
        let report = hub.session_enforcement(&meta("deepseek", policy));
        assert_eq!(report["openCodeAccess"], json!(true), "{policy}: {report}");
    }
    let narrow = hub.session_enforcement(&meta("deepseek", "deny-all"));
    assert!(narrow.get("openCodeAccess").is_none(), "{narrow}");
}
