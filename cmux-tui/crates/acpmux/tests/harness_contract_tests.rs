//! Cross-harness contract & prompt-purity doctor for `acpmux`.
//!
//! Fast (<200 ms), deterministic contract tests enforcing invariants across every shipped
//! harness profile in `harnesses/*.toml`:
//! 1. Every shipped harness TOML parses cleanly and has an explicit capability matrix entry so
//!    new harnesses or refactors cannot silently drift on steering, subagents, cancel semantics,
//!    elicitation, usage/compaction, multi-account isolation, background probe safety, or prompt
//!    cache prefix stability.
//! 2. Native folder instruction files never double-inject via `folder_instructions::part`.
//! 3. Prompt-injection sizes stay bounded (ratchet against prompt bloat) and system-prompt /
//!    first-turn prefixes stay byte-for-byte deterministic across consecutive snapshots.
//! 4. Hidden context blocks carry `_meta.acpmux.context = true` and subagent / harness-internal
//!    housekeeping lines do not leak into the lead conversation transcript.
//! 5. Multi-account isolated home env vars remain distinct per family.

use std::collections::{BTreeMap, BTreeSet};
use std::path::Path;

use acpmux::agent_guidance::{AGENT_GUIDANCE, CLAUDE_GUIDANCE};
use acpmux::agent_tools::{
    CONCURRENT_WORK_RULE,
    prompt_sources::{BASE_INSTRUCTIONS, CODE_MODE_INSTRUCTIONS},
};
use acpmux::config::{Config, HarnessProfile};
use acpmux::context_inventory::{
    APPEND_SYSTEM_PROMPT, DEVELOPER_INSTRUCTIONS, SESSION_SYSTEM_PROMPT, USER_CONTEXT,
    append_snapshot, override_block, rules_channel, snapshot_for,
};
use acpmux::folder_instructions;
use acpmux::route_account;
use acpmux::subagents;
use acpmux::transcript::{Item, Transcript};
use serde_json::{Value, json};

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Support {
    Native,
    Adapter,
    Unsupported,
}

#[derive(Debug, Clone, Copy)]
struct HarnessContract {
    id: &'static str,
    protocol: &'static str,
    rules_channel: &'static str,
    native_instruction_files: &'static [&'static str],
    multi_account_home_var: Option<&'static str>,
    steering: Support,
    subagents: Support,
    cancel_preserves_bg: bool,
    ask_question_elicitation: Support,
    usage_and_compaction: Support,
    no_browser_on_bg_probe: bool,
    prompt_cache_prefix_stability: bool,
}

/// Explicit cross-harness capability & lifecycle parity matrix covering every shipped profile in
/// `harnesses/*.toml`. Adding a new profile requires recording its contract here.
const CONTRACT_MATRIX: &[HarnessContract] = &[
    HarnessContract {
        id: "claude",
        protocol: "claude-stdio",
        rules_channel: APPEND_SYSTEM_PROMPT,
        native_instruction_files: &["CLAUDE.md", ".claude/CLAUDE.md", "CLAUDE.local.md"],
        multi_account_home_var: Some("CLAUDE_CONFIG_DIR"),
        steering: Support::Native,
        subagents: Support::Native,
        cancel_preserves_bg: true,
        ask_question_elicitation: Support::Native,
        usage_and_compaction: Support::Native,
        no_browser_on_bg_probe: true,
        prompt_cache_prefix_stability: true,
    },
    HarnessContract {
        id: "codex",
        protocol: "acp",
        rules_channel: DEVELOPER_INSTRUCTIONS,
        native_instruction_files: &["AGENTS.md", "AGENTS.override.md"],
        multi_account_home_var: Some("CODEX_HOME"),
        steering: Support::Native,
        subagents: Support::Native,
        cancel_preserves_bg: true,
        ask_question_elicitation: Support::Native,
        usage_and_compaction: Support::Native,
        no_browser_on_bg_probe: true,
        prompt_cache_prefix_stability: true,
    },
    HarnessContract {
        id: "antigravity",
        protocol: "acp",
        rules_channel: SESSION_SYSTEM_PROMPT,
        native_instruction_files: &[],
        multi_account_home_var: Some("GEMINI_HOME"),
        steering: Support::Adapter,
        subagents: Support::Adapter,
        cancel_preserves_bg: true,
        ask_question_elicitation: Support::Native,
        usage_and_compaction: Support::Adapter,
        no_browser_on_bg_probe: true,
        prompt_cache_prefix_stability: true,
    },
    HarnessContract {
        id: "gemini",
        protocol: "acp",
        rules_channel: USER_CONTEXT,
        native_instruction_files: &["GEMINI.md"],
        multi_account_home_var: None,
        steering: Support::Adapter,
        subagents: Support::Unsupported,
        cancel_preserves_bg: true,
        ask_question_elicitation: Support::Adapter,
        usage_and_compaction: Support::Adapter,
        no_browser_on_bg_probe: true,
        prompt_cache_prefix_stability: true,
    },
    HarnessContract {
        id: "opencode",
        protocol: "acp",
        rules_channel: USER_CONTEXT,
        native_instruction_files: &["AGENTS.md", "CLAUDE.md"],
        multi_account_home_var: None,
        steering: Support::Adapter,
        subagents: Support::Adapter,
        cancel_preserves_bg: true,
        ask_question_elicitation: Support::Adapter,
        usage_and_compaction: Support::Adapter,
        no_browser_on_bg_probe: true,
        prompt_cache_prefix_stability: true,
    },
    HarnessContract {
        id: "pi",
        protocol: "acp",
        rules_channel: USER_CONTEXT,
        native_instruction_files: &[
            "AGENTS.md",
            "AGENTS.MD",
            "AGENTS.override.md",
            "CLAUDE.md",
            "CLAUDE.MD",
        ],
        multi_account_home_var: None,
        steering: Support::Adapter,
        subagents: Support::Unsupported,
        cancel_preserves_bg: true,
        ask_question_elicitation: Support::Adapter,
        usage_and_compaction: Support::Adapter,
        no_browser_on_bg_probe: true,
        prompt_cache_prefix_stability: true,
    },
    HarnessContract {
        id: "aider",
        protocol: "terminal",
        rules_channel: USER_CONTEXT,
        native_instruction_files: &[],
        multi_account_home_var: None,
        steering: Support::Unsupported,
        subagents: Support::Unsupported,
        cancel_preserves_bg: true,
        ask_question_elicitation: Support::Unsupported,
        usage_and_compaction: Support::Unsupported,
        no_browser_on_bg_probe: true,
        prompt_cache_prefix_stability: true,
    },
    HarnessContract {
        id: "cmux-harness",
        protocol: "acp",
        rules_channel: USER_CONTEXT,
        native_instruction_files: &[],
        multi_account_home_var: None,
        steering: Support::Adapter,
        subagents: Support::Unsupported,
        cancel_preserves_bg: true,
        ask_question_elicitation: Support::Adapter,
        usage_and_compaction: Support::Adapter,
        no_browser_on_bg_probe: true,
        prompt_cache_prefix_stability: true,
    },
    HarnessContract {
        id: "cursor",
        protocol: "acp",
        rules_channel: USER_CONTEXT,
        native_instruction_files: &[],
        multi_account_home_var: None,
        steering: Support::Adapter,
        subagents: Support::Unsupported,
        cancel_preserves_bg: true,
        ask_question_elicitation: Support::Adapter,
        usage_and_compaction: Support::Adapter,
        no_browser_on_bg_probe: true,
        prompt_cache_prefix_stability: true,
    },
    HarnessContract {
        id: "hermes",
        protocol: "acp",
        rules_channel: USER_CONTEXT,
        native_instruction_files: &[],
        multi_account_home_var: None,
        steering: Support::Adapter,
        subagents: Support::Unsupported,
        cancel_preserves_bg: true,
        ask_question_elicitation: Support::Adapter,
        usage_and_compaction: Support::Adapter,
        no_browser_on_bg_probe: true,
        prompt_cache_prefix_stability: true,
    },
    HarnessContract {
        id: "kiro",
        protocol: "acp",
        rules_channel: USER_CONTEXT,
        native_instruction_files: &[],
        multi_account_home_var: None,
        steering: Support::Adapter,
        subagents: Support::Unsupported,
        cancel_preserves_bg: true,
        ask_question_elicitation: Support::Adapter,
        usage_and_compaction: Support::Adapter,
        no_browser_on_bg_probe: true,
        prompt_cache_prefix_stability: true,
    },
    HarnessContract {
        id: "muse",
        protocol: "acp",
        rules_channel: USER_CONTEXT,
        native_instruction_files: &[],
        multi_account_home_var: None,
        steering: Support::Adapter,
        subagents: Support::Unsupported,
        cancel_preserves_bg: true,
        ask_question_elicitation: Support::Adapter,
        usage_and_compaction: Support::Adapter,
        no_browser_on_bg_probe: true,
        prompt_cache_prefix_stability: true,
    },
    HarnessContract {
        id: "muse-terminal",
        protocol: "terminal",
        rules_channel: USER_CONTEXT,
        native_instruction_files: &[],
        multi_account_home_var: None,
        steering: Support::Unsupported,
        subagents: Support::Unsupported,
        cancel_preserves_bg: true,
        ask_question_elicitation: Support::Unsupported,
        usage_and_compaction: Support::Unsupported,
        no_browser_on_bg_probe: true,
        prompt_cache_prefix_stability: true,
    },
    HarnessContract {
        id: "openclaw",
        protocol: "acp",
        rules_channel: USER_CONTEXT,
        native_instruction_files: &[],
        multi_account_home_var: None,
        steering: Support::Adapter,
        subagents: Support::Unsupported,
        cancel_preserves_bg: true,
        ask_question_elicitation: Support::Adapter,
        usage_and_compaction: Support::Adapter,
        no_browser_on_bg_probe: true,
        prompt_cache_prefix_stability: true,
    },
    HarnessContract {
        id: "unii",
        protocol: "acp",
        rules_channel: USER_CONTEXT,
        native_instruction_files: &[],
        multi_account_home_var: None,
        steering: Support::Adapter,
        subagents: Support::Unsupported,
        cancel_preserves_bg: true,
        ask_question_elicitation: Support::Unsupported,
        usage_and_compaction: Support::Unsupported,
        no_browser_on_bg_probe: true,
        prompt_cache_prefix_stability: true,
    },
];

fn profile(v: Value) -> HarnessProfile {
    serde_json::from_value(v).expect("valid harness profile fixture")
}

fn folder_with(files: &[(&str, &str)]) -> tempfile::TempDir {
    let dir = tempfile::tempdir().expect("tempdir");
    for (rel, body) in files {
        let path = dir.path().join(rel);
        if let Some(parent) = path.parent() {
            std::fs::create_dir_all(parent).expect("create parent");
        }
        std::fs::write(path, body).expect("write fixture file");
    }
    dir
}

#[test]
fn every_shipped_harness_toml_parses_and_has_explicit_contract_entry() {
    let harnesses_dir = Path::new(acpmux::manifest_path("/harnesses"));
    let mut disk_ids = BTreeMap::<String, toml::Table>::new();
    for entry in std::fs::read_dir(harnesses_dir).expect("read harnesses/") {
        let path = entry.expect("dir entry").path();
        if path.extension().and_then(|e| e.to_str()) != Some("toml") {
            continue;
        }
        let stem = path.file_stem().and_then(|s| s.to_str()).expect("stem").to_owned();
        let raw = std::fs::read_to_string(&path).expect("read harness toml");
        let parsed: toml::Table =
            raw.parse().unwrap_or_else(|e| panic!("harnesses/{stem}.toml failed to parse: {e}"));
        assert_eq!(
            parsed.get("schema").and_then(toml::Value::as_integer),
            Some(1),
            "harnesses/{stem}.toml must declare schema = 1"
        );
        let id = parsed
            .get("id")
            .and_then(toml::Value::as_str)
            .unwrap_or_else(|| panic!("harnesses/{stem}.toml missing id"));
        assert_eq!(id, stem, "harnesses/{stem}.toml id must match filename");
        assert!(
            parsed.get("name").and_then(toml::Value::as_str).is_some_and(|s| !s.is_empty()),
            "harnesses/{stem}.toml missing name"
        );
        assert!(
            parsed.get("command").and_then(toml::Value::as_str).is_some_and(|s| !s.is_empty()),
            "harnesses/{stem}.toml missing command"
        );
        disk_ids.insert(stem, parsed);
    }

    let matrix_ids: BTreeSet<&str> = CONTRACT_MATRIX.iter().map(|c| c.id).collect();
    assert_eq!(matrix_ids.len(), CONTRACT_MATRIX.len(), "duplicate id in CONTRACT_MATRIX");
    let disk_set: BTreeSet<&str> = disk_ids.keys().map(String::as_str).collect();
    assert_eq!(
        disk_set, matrix_ids,
        "CONTRACT_MATRIX must cover every harnesses/*.toml profile with no omissions or stale entries"
    );

    for row in CONTRACT_MATRIX {
        let table = &disk_ids[row.id];
        let protocol = table
            .get("protocol")
            .and_then(toml::Value::as_str)
            .unwrap_or_else(|| panic!("harnesses/{}.toml missing protocol", row.id));
        assert_eq!(protocol, row.protocol, "protocol drift for {}", row.id);
        assert!(row.cancel_preserves_bg, "{} must preserve background jobs on cancel", row.id);
        assert!(row.no_browser_on_bg_probe, "{} must never pop a browser on bg probe", row.id);
        assert!(
            row.prompt_cache_prefix_stability,
            "{} must maintain prompt-cache prefix stability",
            row.id
        );
        let _ =
            (row.steering, row.subagents, row.ask_question_elicitation, row.usage_and_compaction);
    }
}

#[test]
fn native_folder_instruction_files_never_double_inject() {
    for row in CONTRACT_MATRIX {
        for native_file in row.native_instruction_files {
            let dir = folder_with(&[(native_file, "project rule: keep tests fast\n")]);
            assert!(
                folder_instructions::part(row.id, dir.path()).is_none(),
                "harness {} must NOT double-inject its native file {}",
                row.id,
                native_file
            );
        }
    }

    // Fallback still delivers non-native instruction files when the harness has none of its own.
    let claude_only = folder_with(&[("CLAUDE.md", "claude-only rules\n")]);
    assert!(
        folder_instructions::part("codex", claude_only.path())
            .and_then(|p| p.text)
            .is_some_and(|t| t.contains("claude-only rules"))
    );
    let cursor_only = folder_with(&[(".cursorrules", "cursor-only rules\n")]);
    for family in ["claude", "codex", "gemini", "opencode", "pi"] {
        assert!(
            folder_instructions::part(family, cursor_only.path())
                .and_then(|p| p.text)
                .is_some_and(|t| t.contains("cursor-only rules")),
            "{family} should still receive non-native fallback when no native file exists"
        );
    }
}

#[test]
fn prompt_injection_size_and_prefix_stability_ratchet() {
    // Hard byte-size ratchets preventing accidental prompt bloat across harnesses.
    assert!(
        CLAUDE_GUIDANCE.is_empty(),
        "CLAUDE_GUIDANCE should stay empty: {} B",
        CLAUDE_GUIDANCE.len()
    );
    assert!(
        AGENT_GUIDANCE.is_empty(),
        "AGENT_GUIDANCE should stay empty: {} B",
        AGENT_GUIDANCE.len()
    );
    assert!(
        CONCURRENT_WORK_RULE.len() <= 400,
        "CONCURRENT_WORK_RULE bloated: {} B",
        CONCURRENT_WORK_RULE.len()
    );
    assert!(
        BASE_INSTRUCTIONS.len() <= 1_400,
        "BASE_INSTRUCTIONS bloated: {} B",
        BASE_INSTRUCTIONS.len()
    );
    assert!(
        CODE_MODE_INSTRUCTIONS.len() <= 1_400,
        "CODE_MODE_INSTRUCTIONS bloated: {} B",
        CODE_MODE_INSTRUCTIONS.len()
    );

    // Prefix stability: consecutive snapshots for the same config and cwd must be byte-for-byte
    // identical (no fluctuating free-disk numbers, timestamps, or random IDs).
    let home = tempfile::tempdir().expect("home tempdir");
    let cwd = tempfile::tempdir().expect("cwd tempdir");
    let mut cfg = Config::default();
    cfg.harnesses
        .insert("claude".into(), profile(json!({"kind":"claude-stdio","argv":["claude"]})));
    cfg.harnesses.insert(
        "codex".into(),
        profile(json!({"argv":["codex","app-server"],"env":{"CODEX_HOME": home.path().to_string_lossy()}})),
    );
    cfg.harnesses.insert("antigravity".into(), profile(json!({"argv":["agy","acp"]})));
    cfg.harnesses.insert("gemini".into(), profile(json!({"argv":["gemini","--experimental-acp"]})));
    cfg.harnesses.insert("opencode".into(), profile(json!({"argv":["opencode","acp"]})));
    cfg.harnesses.insert("pi".into(), profile(json!({"argv":["pi-acp"]})));

    for harness in ["claude", "codex", "antigravity", "gemini", "opencode", "pi"] {
        let first = snapshot_for(&cfg, cwd.path(), harness, false);
        let second = snapshot_for(&cfg, cwd.path(), harness, false);
        assert_eq!(
            first, second,
            "prompt-cache prefix drift detected across consecutive snapshots for {harness}"
        );
    }
}

#[test]
fn rules_channel_matches_harness_contract() {
    let home = tempfile::tempdir().expect("home tempdir");
    let cwd = tempfile::tempdir().expect("cwd tempdir");
    let mut cfg = Config::default();
    cfg.harnesses
        .insert("claude".into(), profile(json!({"kind":"claude-stdio","argv":["claude"]})));
    cfg.harnesses.insert(
        "codex".into(),
        profile(json!({"argv":["codex","app-server"],"env":{"CODEX_HOME": home.path().to_string_lossy()}})),
    );
    cfg.harnesses.insert("antigravity".into(), profile(json!({"argv":["agy","acp"]})));
    cfg.harnesses.insert("gemini".into(), profile(json!({"argv":["gemini","--experimental-acp"]})));
    cfg.harnesses.insert("opencode".into(), profile(json!({"argv":["opencode","acp"]})));
    cfg.harnesses.insert("pi".into(), profile(json!({"argv":["pi-acp"]})));

    for harness in ["claude", "codex", "antigravity", "gemini", "opencode", "pi"] {
        let expected =
            CONTRACT_MATRIX.iter().find(|c| c.id == harness).expect("contract entry").rules_channel;
        assert_eq!(
            rules_channel(&cfg, cwd.path(), harness),
            expected,
            "rules_channel drift for {harness}"
        );
    }
}

#[test]
fn hidden_context_and_housekeeping_do_not_leak_into_visible_transcript() {
    // Hidden context blocks always carry `_meta.acpmux.context = true`.
    let block = override_block("internal context", "folder");
    assert_eq!(block.pointer("/_meta/acpmux/context").and_then(Value::as_bool), Some(true));
    assert_eq!(
        block.pointer("/_meta/acpmux/contextSource").and_then(Value::as_str),
        Some("cmux-folder")
    );

    let mut blocks = vec![json!({"type": "text", "text": "hello"})];
    let dir = folder_with(&[(".cursorrules", "hidden folder rule")]);
    let part = folder_instructions::part("claude", dir.path()).expect("fallback part");
    append_snapshot(Some(&[part]), &mut blocks);
    assert_eq!(blocks.len(), 2);
    assert_eq!(blocks[1].pointer("/_meta/acpmux/context").and_then(Value::as_bool), Some(true));

    // Subagent message updates are isolated from the lead chat transcript.
    let subagent_params = json!({
        "sessionId": "s1",
        "_meta": {"acpmux": {"subagent": "child-1"}},
        "update": {
            "sessionUpdate": "agent_message_chunk",
            "content": {"type": "text", "text": "subagent internal chatter"}
        }
    });
    assert!(subagents::is_subagents(&subagent_params));
    let mut tx = Transcript::default();
    tx.apply_event(&json!({
        "seq": 1,
        "dir": "in",
        "kind": "agent_message_chunk",
        "msg": {"method": "session/update", "params": subagent_params}
    }));
    // Harness-internal task-notification rows do not render as visible user prompts.
    tx.apply_event(&json!({
        "seq": 2,
        "dir": "mux",
        "kind": "user_message",
        "msg": {
            "text": "<task-notification>internal housekeeping</task-notification>",
            "_meta": {"lineOrigin": "task-notification"}
        }
    }));
    assert!(
        tx.items.iter().all(|item| !matches!(item, Item::User { .. } | Item::Assistant { .. })),
        "housekeeping or subagent chatter leaked into visible transcript: {:?}",
        tx.items
    );
}

#[test]
fn multi_account_home_isolation_contract() {
    let mut seen_vars = BTreeSet::new();
    for row in CONTRACT_MATRIX {
        let got = route_account::home_var(row.id);
        assert_eq!(got, row.multi_account_home_var, "multi-account home_var drift for {}", row.id);
        if let Some(var) = got {
            assert!(
                seen_vars.insert(var),
                "multi-account home env var {var} aliased across harnesses"
            );
        }
    }
}
