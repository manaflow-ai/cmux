//! Tool call field mapping, edit diffs, context breakdowns, and session rules.

use cmux_json::JsonSet as JsonExt;
use serde_json::{Value, json};
use std::path::Path;

/// A Claude Code `tool_use` as the fields of the ACP `tool_call` a turn sends for it (without
/// its id and status): kind, title, input, and an edit's diffs and file. A live turn
/// (`inbound.rs`) and an adopted chat's past turns (`adopt_tools.rs`) both draw calls from it.
pub fn tool_call_fields(name: &str, input: &Value) -> Value {
    // The transcript can describe a command in prose; permission requests still identify
    // the command itself. Other tools keep the title identifying them (e.g. an MCP name)
    // and carry any authored description alongside it in rawInput.
    let title = match name {
        "Bash" => input
            .get("description")
            .and_then(Value::as_str)
            .map(str::trim)
            .filter(|description| !description.is_empty())
            .map(str::to_owned),
        "Grep" => input
            .get("pattern")
            .and_then(Value::as_str)
            .filter(|pattern| !pattern.is_empty())
            .map(|pattern| format!("Search for {pattern}")),
        _ => None,
    };
    let mut call = json!({
        "title": title.unwrap_or_else(|| tool_title(name, input)),
        "kind": tool_kind(name),
        "rawInput": input,
        "_meta": {"claude": {"tool": name}}
    });
    with_edit(&mut call, name, input);
    call
}

/// Adds a file edit's diff and location to its ACP tool call.
pub(crate) fn with_edit(call: &mut Value, name: &str, input: &Value) {
    if let Some(diffs) = edit_diffs(name, input) {
        call.set("content", diffs);
        if let Some(locations) = tool_locations(input) {
            call.set("locations", locations);
        }
    }
}

pub(crate) fn tool_kind(name: &str) -> &'static str {
    match name {
        "Read" | "Glob" | "Grep" | "NotebookRead" => "read",
        "Write" | "Edit" | "MultiEdit" | "NotebookEdit" => "edit",
        "Bash" | "BashOutput" | "KillShell" => "execute",
        "WebFetch" | "WebSearch" => "fetch",
        "Task" | "Agent" => "think",
        "AskUserQuestion" | "ExitPlanMode" => "other",
        _ => "other",
    }
}

/// A file edit's ACP `diff` content: one diff per Edit or MultiEdit
/// replacement, and Write as the whole file (no old text). None for any other
/// tool, or input without a path. A Write is marked a fragment until its result
/// says what it did (`settle_write`): a diff with no old text reads as a file the
/// turn created, which Undo moves to the Trash, and a Write over a file that was
/// there, or one whose result never arrives, must not read that way.
fn edit_diffs(name: &str, input: &Value) -> Option<Value> {
    let path = input.get("file_path").and_then(Value::as_str)?;
    let diff = |old: Option<&Value>, new: Option<&Value>| json!({"type": "diff", "path": path, "oldText": old.cloned().unwrap_or(Value::Null), "newText": new.cloned().unwrap_or_else(|| json!(""))});
    let diffs: Vec<Value> = match name {
        "Edit" => vec![diff(input.get("old_string"), input.get("new_string"))],
        "MultiEdit" => input
            .get("edits")
            .and_then(Value::as_array)?
            .iter()
            .map(|e| diff(e.get("old_string"), e.get("new_string")))
            .collect(),
        "Write" => {
            let mut write = diff(None, input.get("content"));
            write.set("_meta", json!({"acpmux": {"fragment": true}}));
            vec![write]
        }
        _ => return None,
    };
    Some(Value::Array(diffs))
}

/// The most of a Write's old text a settled diff carries: a bigger file stays a
/// fragment rather than doubling a multi-megabyte update (as adopt's limit).
const MAX_WRITE_OLD_TEXT: usize = 64_000;

/// A finished Write's diff, sent as a fragment with no old text (`edit_diffs`)
/// before Claude Code said whether the file was there. `result` is Claude Code's
/// structured result (`tool_use_result` live, `toolUseResult` in a transcript),
/// `text` the tool_result's text. A Write that created its file loses the
/// fragment mark: it reads as new, and Undo may trash it. An overwrite whose
/// result names this file and holds its old text (`originalFile`, within the
/// limit) takes that text and loses the mark. Anything else stays a fragment, so
/// nothing is written back from it.
pub fn settle_write(mut diffs: Value, text: &str, result: Option<&Value>) -> Value {
    let field = |key: &str| result.and_then(|r| r.get(key)).and_then(Value::as_str);
    let Some(items) = diffs.as_array_mut() else { return diffs };
    let held = |d: &Value| {
        d.get("oldText").is_some_and(Value::is_null)
            && d.pointer("/_meta/acpmux/fragment") == Some(&json!(true))
    };
    for diff in items.iter_mut().filter(|d| held(d)) {
        let ours = field("filePath").is_some()
            && field("filePath") == diff.get("path").and_then(Value::as_str);
        let created = if ours && field("type").is_some() {
            field("type") == Some("create")
        } else {
            text.trim_start().starts_with("File created successfully")
        };
        let original = field("originalFile").filter(|o| ours && o.len() <= MAX_WRITE_OLD_TEXT);
        if !created && original.is_none() {
            continue;
        }
        if let Some(original) = original.filter(|_| !created) {
            diff.set("oldText", json!(original));
        }
        if let Some(fields) = diff.as_object_mut() {
            fields.remove("_meta");
        }
    }
    diffs
}

/// The file a tool reads or writes, as ACP `locations`.
fn tool_locations(input: &Value) -> Option<Value> {
    let path = input.get("file_path").and_then(Value::as_str)?;
    Some(json!([{"path": path}]))
}

pub(crate) fn tool_title(name: &str, input: &Value) -> String {
    let s = |k: &str| input.get(k).and_then(Value::as_str).map(str::to_owned);
    match name {
        "Bash" => s("command")
            .map(|c| {
                // A subagent's command shows as it was written, without the hook's mark line.
                let c = crate::runtime::runtime().without_subagent_mark(&c);
                c.lines().next().unwrap_or("").chars().take(120).collect()
            })
            .unwrap_or_else(|| "Bash".into()),
        "Read" | "Write" | "Edit" | "MultiEdit" => format!(
            "{name} {}",
            s("file_path")
                .map(|p| Path::new(&p)
                    .file_name()
                    .map(|f| f.to_string_lossy().into_owned())
                    .unwrap_or(p))
                .unwrap_or_default()
        ),
        "Glob" | "Grep" => format!("{name} {}", s("pattern").unwrap_or_default()),
        "WebFetch" => format!("Fetch {}", s("url").unwrap_or_default()),
        "WebSearch" => format!("Search {}", s("query").unwrap_or_default()),
        "Task" | "Agent" => format!("Agent: {}", s("description").unwrap_or_default()),
        "AskUserQuestion" => input
            .pointer("/questions/0/question")
            .and_then(Value::as_str)
            .map(|q| format!("Question: {q}"))
            .unwrap_or_else(|| "Question".into()),
        "ExitPlanMode" => "Approve plan".into(),
        _ => name.to_owned(),
    }
}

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
pub fn context_breakdown(usage: &Value) -> Option<Value> {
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
    // Claude Code names its skills only when they take context.
    if let Some(skills) = usage.pointer("/skills/skillFrontmatter").filter(|s| s.is_array()) {
        breakdown.set("skills", json!(rows(Some(skills), &["name"])));
    }
    Some(breakdown)
}

/// Claude's permission suggestions as session-only permission updates: each
/// allow rule kept, its destination `session`. None when none is an allow.
pub(crate) fn session_rules(suggestions: &Value) -> Option<Value> {
    let rules: Vec<Value> = suggestions
        .as_array()?
        .iter()
        .filter(|s| {
            s.get("type").and_then(Value::as_str) == Some("addRules")
                && s.get("behavior").and_then(Value::as_str) == Some("allow")
        })
        .map(|s| {
            let mut s = s.clone();
            s.set("destination", json!("session"));
            s
        })
        .collect();
    (!rules.is_empty()).then_some(Value::Array(rules))
}
