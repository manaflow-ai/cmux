//! Claude Code's `/context` as acpmux keeps it: the answer to the `get_context_usage` a turn's
//! result asks, trimmed to what the pane draws (`contextBreakdown`).

use crate::no_panic::JsonExt;
use serde_json::{Value, json};

/// Whether a raw Claude line answers the `get_context_usage` a turn's result
/// asked (`ctx-*`); its trimmed breakdown is what acpmux keeps.
pub fn is_context_answer(line: &Value) -> bool {
    line.pointer("/response/request_id")
        .and_then(Value::as_str)
        .is_some_and(|id| id.starts_with("ctx-"))
}

/// Claude Code's answer to `get_context_usage` (its `/context`), retaining
/// every reported category, memory file, MCP tool and skill with token counts.
/// Detail rows are sorted by size; presentation-only grid and colors are omitted.
/// None without categories: a
/// Claude Code too old to answer, or one that answered something else.
pub(super) fn context_breakdown(usage: &Value) -> Option<Value> {
    let categories = usage.get("categories")?.as_array()?;
    let count = |v: &Value, key: &str| v.get(key).and_then(Value::as_u64).unwrap_or(0);
    let tokens = |v: &Value| count(v, "tokens");
    let rows = |list: Option<&Value>, fields: &[&str]| -> Vec<Value> {
        let mut rows: Vec<Value> = list
            .and_then(Value::as_array)
            .into_iter()
            .flatten()
            .map(|row| {
                let mut kept = serde_json::Map::new();
                for field in fields {
                    if let Some(v) = row.get(*field).filter(|v| v.is_string()) {
                        kept.insert((*field).into(), v.clone());
                    }
                }
                kept.insert("tokens".into(), json!(tokens(row)));
                Value::Object(kept)
            })
            .collect();
        rows.sort_by_key(|row| std::cmp::Reverse(tokens(row)));
        rows
    };
    let categories: Vec<Value> = categories
        .iter()
        .map(|c| {
            let mut kept =
                json!({"name": c.get("name"), "tokens": tokens(c), "kind": c.get("kind")});
            if let Some(id) = c.get("id").filter(|id| id.is_string()) {
                kept.set("id", id.clone());
            }
            kept
        })
        .collect();
    let mut breakdown = json!({
        "categories": categories,
        "memoryFiles": rows(usage.get("memoryFiles"), &["path", "type"]),
        "mcpTools": rows(usage.get("mcpTools"), &["name", "serverName"]),
        "totalTokens": count(usage, "totalTokens"),
        "maxTokens": count(usage, "maxTokens"),
    });
    // What set `maxTokens`, Claude Code's own word: `settings` (an `autoCompactWindow` in a
    // settings file, or `--autocompact`), `env` (`CLAUDE_CODE_AUTO_COMPACT_WINDOW`, which cmux's
    // `agents.claudeAutocompactWindow` also sets), `auto` or `model-default` (Claude Code's own
    // window for the model). Measured on Claude Code 2.1.353 with `opus[1m]`: 1M on its own,
    // 400K with `"source": "settings"` or `"env"` once either names 400000. The pane says where a
    // window under the model's comes from (cmux feedback: "I've set the model to 1M in my
    // Claude settings, but the chat view still caps the context window at 400K").
    if let Some(source) = usage.get("autocompactSource").filter(|s| s.is_string()) {
        breakdown.set("autocompactSource", source.clone());
    }
    // Claude Code names its skills only when they take context.
    if let Some(skills) = usage.pointer("/skills/skillFrontmatter").filter(|s| s.is_array()) {
        breakdown.set("skills", json!(rows(Some(skills), &["name"])));
    }
    Some(breakdown)
}
