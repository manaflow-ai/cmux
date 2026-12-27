//! Batch `names` support for `acpmux` MCP `last` and `info` tools.
//!
//! Orchestrators routinely check 5–20 worker sessions in a single turn. Passing `names: [...]`
//! fetches them concurrently over the same daemon connection with per-session error isolation and
//! a 64 KiB response cap (for both rendered text and `structuredContent`), replacing N sequential
//! tool calls with 1 while keeping single-`name` calls 100% backwards-compatible.

use std::collections::HashSet;
use std::sync::Arc;

use serde_json::{Value, json};
use tokio::task::JoinSet;

use super::{MAX_LAST, arg, ok, refusal};
use crate::client::Client;
use crate::output::last_replies;
use crate::secret_mcp::error_result;

/// Maximum number of sessions accepted in a single batch `names` call.
pub(super) const MAX_BATCH_NAMES: usize = 20;

/// Maximum combined payload size for a batch response (applies to both text and `structuredContent`).
const MAX_BATCH_BYTES: usize = 64 * 1024;

#[derive(Debug, PartialEq, Eq)]
enum Targets {
    One(String),
    Many(Vec<String>),
}

fn parse_targets(args: &Value) -> Result<Targets, String> {
    let has_name = args.get("name").is_some_and(|v| !v.is_null());
    let has_names = args.get("names").is_some_and(|v| !v.is_null());
    if has_name && has_names {
        return Err("pass either name or names, not both".to_owned());
    }
    if has_names {
        let Some(arr) = args.get("names").and_then(Value::as_array) else {
            return Err("names must be an array of session names".to_owned());
        };
        if arr.is_empty() {
            return Err("names must not be empty".to_owned());
        }
        if arr.len() > MAX_BATCH_NAMES {
            return Err(format!(
                "names accepts at most {MAX_BATCH_NAMES} sessions (got {})",
                arr.len()
            ));
        }
        let mut seen = HashSet::with_capacity(arr.len());
        let mut out = Vec::with_capacity(arr.len());
        for (idx, item) in arr.iter().enumerate() {
            let Some(raw) = item.as_str() else {
                return Err(format!("names[{idx}] must be a non-empty string"));
            };
            let trimmed = raw.trim();
            if trimmed.is_empty() {
                return Err(format!("names[{idx}] must be a non-empty string"));
            }
            if seen.insert(trimmed.to_owned()) {
                out.push(trimmed.to_owned());
            }
        }
        return Ok(Targets::Many(out));
    }
    if let Some(name) = arg(args, "name") {
        return Ok(Targets::One(name.to_owned()));
    }
    Err("name or names is required".to_owned())
}

fn truncate_utf8(s: &str, max_bytes: usize) -> &str {
    if s.len() <= max_bytes {
        return s;
    }
    let mut end = max_bytes;
    while end > 0 && !s.is_char_boundary(end) {
        end -= 1;
    }
    &s[..end]
}

fn pack_batch_results(
    names: &[String],
    rows: Vec<Option<(Value, String)>>,
    max_bytes: usize,
) -> (String, Value) {
    let mut sessions = Vec::with_capacity(names.len());
    let mut sections = Vec::with_capacity(names.len());
    let mut remaining_names = Vec::new();
    let mut used_json = 0usize;
    let mut used_text = 0usize;
    let mut truncated = false;

    for (name, slot) in names.iter().zip(rows.into_iter()) {
        let (entry, section) = slot.unwrap_or_else(|| {
            (
                json!({"name": name, "error": "session lookup task did not finish"}),
                format!("## {name}\nerror: session lookup task did not finish"),
            )
        });
        if truncated {
            remaining_names.push(name.clone());
            continue;
        }
        let entry_bytes = entry.to_string().len();
        let section_bytes = section.len() + if sections.is_empty() { 0 } else { 2 };
        let would_exceed = !sessions.is_empty()
            && (used_json.saturating_add(entry_bytes) > max_bytes
                || used_text.saturating_add(section_bytes) > max_bytes);
        if would_exceed {
            truncated = true;
            remaining_names.push(name.clone());
            continue;
        }
        used_json = used_json.saturating_add(entry_bytes);
        used_text = used_text.saturating_add(section_bytes);
        sessions.push(entry);
        sections.push(section);
    }

    let mut text = sections.join("\n\n");
    if text.len() > max_bytes {
        let suffix = "\n… (truncated at 64 KiB; pass fewer names or lower count)";
        let keep = max_bytes.saturating_sub(suffix.len());
        text = format!("{}{suffix}", truncate_utf8(&text, keep));
        truncated = true;
    } else if !remaining_names.is_empty() {
        text.push_str(&format!(
            "\n\n… (truncated at 64 KiB; remaining names: {})",
            remaining_names.join(", ")
        ));
    }

    let mut structured = json!({"sessions": sessions});
    if truncated && let Some(obj) = structured.as_object_mut() {
        obj.insert("truncated".to_owned(), Value::Bool(true));
        if !remaining_names.is_empty() {
            obj.insert("remainingNames".to_owned(), json!(remaining_names));
        }
    }
    (text, structured)
}

pub(super) async fn call_last(daemon: &Arc<Client>, args: &Value) -> Value {
    let targets = match parse_targets(args) {
        Ok(t) => t,
        Err(msg) => return error_result(msg),
    };
    let count = args.get("count").and_then(Value::as_u64).unwrap_or(1).clamp(1, MAX_LAST);
    match targets {
        Targets::One(name) => {
            let id = match crate::cli::run::resolve_id(daemon, &name).await {
                Ok(id) => id,
                Err(e) => return refusal(e),
            };
            match last_replies(daemon, &id, count as usize).await {
                Ok(replies) if replies.is_empty() => ok(
                    format!("{name} has not replied yet."),
                    json!({"sessionId": id, "replies": []}),
                ),
                Ok(replies) => {
                    ok(replies.join("\n\n---\n\n"), json!({"sessionId": id, "replies": replies}))
                }
                Err(e) => refusal(e),
            }
        }
        Targets::Many(names) => {
            let total = names.len();
            let mut set: JoinSet<(usize, Value, String)> = JoinSet::new();
            for (idx, name) in names.iter().cloned().enumerate() {
                let daemon = Arc::clone(daemon);
                set.spawn(async move {
                    match crate::cli::run::resolve_id(&daemon, &name).await {
                        Err(e) => {
                            let err = format!("{e:#}");
                            (
                                idx,
                                json!({"name": name, "error": err}),
                                format!("## {name}\nerror: {err}"),
                            )
                        }
                        Ok(id) => match last_replies(&daemon, &id, count as usize).await {
                            Ok(replies) if replies.is_empty() => (
                                idx,
                                json!({"name": name, "sessionId": id, "replies": []}),
                                format!("## {name}\n(no replies yet)"),
                            ),
                            Ok(replies) => {
                                let body = replies.join("\n\n---\n\n");
                                (
                                    idx,
                                    json!({"name": name, "sessionId": id, "replies": replies}),
                                    format!("## {name}\n{body}"),
                                )
                            }
                            Err(e) => {
                                let err = format!("{e:#}");
                                (
                                    idx,
                                    json!({"name": name, "sessionId": id, "error": err}),
                                    format!("## {name}\nerror: {err}"),
                                )
                            }
                        },
                    }
                });
            }
            let mut rows: Vec<Option<(Value, String)>> = vec![None; total];
            while let Some(joined) = set.join_next().await {
                if let Ok((idx, entry, section)) = joined
                    && let Some(slot) = rows.get_mut(idx)
                {
                    *slot = Some((entry, section));
                }
            }
            let (text, structured) = pack_batch_results(&names, rows, MAX_BATCH_BYTES);
            ok(text, structured)
        }
    }
}

pub(super) async fn call_info(daemon: &Arc<Client>, args: &Value) -> Value {
    let targets = match parse_targets(args) {
        Ok(t) => t,
        Err(msg) => return error_result(msg),
    };
    match targets {
        Targets::One(name) => match crate::cli::run::session_info(daemon, &name, false).await {
            Ok(r) => ok(serde_json::to_string_pretty(&r).unwrap_or_default(), r),
            Err(e) => refusal(e),
        },
        Targets::Many(names) => {
            let total = names.len();
            let mut set: JoinSet<(usize, Value, String)> = JoinSet::new();
            for (idx, name) in names.iter().cloned().enumerate() {
                let daemon = Arc::clone(daemon);
                set.spawn(async move {
                    match crate::cli::run::session_info(&daemon, &name, false).await {
                        Ok(info) => {
                            let pretty = serde_json::to_string_pretty(&info).unwrap_or_default();
                            (
                                idx,
                                json!({"name": name, "info": info}),
                                format!("## {name}\n{pretty}"),
                            )
                        }
                        Err(e) => {
                            let err = format!("{e:#}");
                            (
                                idx,
                                json!({"name": name, "error": err}),
                                format!("## {name}\nerror: {err}"),
                            )
                        }
                    }
                });
            }
            let mut rows: Vec<Option<(Value, String)>> = vec![None; total];
            while let Some(joined) = set.join_next().await {
                if let Ok((idx, entry, section)) = joined
                    && let Some(slot) = rows.get_mut(idx)
                {
                    *slot = Some((entry, section));
                }
            }
            let (text, structured) = pack_batch_results(&names, rows, MAX_BATCH_BYTES);
            ok(text, structured)
        }
    }
}

#[cfg(all(test, acpmux_tests_rest))]
mod tests {
    use super::*;
    use crate::output::PromptId;

    fn tool(name: &str, arguments: Value) -> Value {
        json!({"name": name, "arguments": arguments})
    }

    fn text(r: &Value) -> &str {
        r["content"][0]["text"].as_str().unwrap_or("")
    }

    #[test]
    fn parse_targets_validates_and_deduplicates() {
        assert_eq!(parse_targets(&json!({"name": " lane-a "})), Ok(Targets::One("lane-a".into())));
        assert_eq!(
            parse_targets(&json!({"names": ["a", " b ", "a", "c"]})),
            Ok(Targets::Many(vec!["a".into(), "b".into(), "c".into()]))
        );
        assert!(parse_targets(&json!({})).is_err());
        assert!(parse_targets(&json!({"name": "a", "names": ["b"]})).is_err());
        assert!(parse_targets(&json!({"names": []})).is_err());
        assert!(parse_targets(&json!({"names": ["a", "  "]})).is_err());
        assert!(parse_targets(&json!({"names": [123]})).is_err());
        assert!(parse_targets(&json!({"names": "not-an-array"})).is_err());
        let too_many: Vec<String> = (0..=MAX_BATCH_NAMES).map(|i| format!("s-{i}")).collect();
        assert!(parse_targets(&json!({"names": too_many})).is_err());
    }

    #[test]
    fn pack_batch_results_enforces_byte_budget_and_reports_remaining_names() {
        let names = vec!["a".to_owned(), "b".to_owned(), "c".to_owned()];
        let big = "é".repeat(40);
        let rows = vec![
            Some((json!({"name": "a", "replies": [big]}), format!("## a\n{big}"))),
            Some((json!({"name": "b", "replies": [big]}), format!("## b\n{big}"))),
            None, // simulates a dropped/aborted lookup task
        ];
        let (out_text, structured) = pack_batch_results(&names, rows, 180);
        assert_eq!(structured["truncated"], json!(true));
        assert_eq!(structured["sessions"].as_array().unwrap().len(), 1);
        assert_eq!(structured["remainingNames"], json!(["b", "c"]));
        assert!(out_text.contains("remaining names: b, c"), "{out_text}");

        // Without overflow, a None slot surfaces an explicit per-session error entry.
        let (err_text, err_structured) =
            pack_batch_results(&["lost".to_owned()], vec![None], MAX_BATCH_BYTES);
        assert!(err_text.contains("session lookup task did not finish"));
        assert_eq!(err_structured["sessions"][0]["name"], "lost");
        assert!(err_structured["sessions"][0]["error"].is_string());
    }

    #[tokio::test]
    async fn batch_last_and_info_preserve_order_and_isolate_errors() {
        let (_hub, client, _dir) = super::super::tests::daemon().await;
        let a = super::super::tests::session(&client, "batch-a").await;
        let b = super::super::tests::session(&client, "batch-b").await;
        let prompt = PromptId::new(None);
        crate::output::collect_reply(
            client.clone(),
            &a,
            "ping-a",
            crate::output::CollectOpts {
                deadline: None,
                timeout: Some(20),
                on_permission: crate::output::OnPermission::Fail,
                stall_secs: 30,
                retries: 0,
                steer: false,
            },
            &prompt,
        )
        .await
        .unwrap();

        // Batch `last`: one replied, one not yet replied, one missing, plus duplicate name.
        let r = super::super::call(
            &client,
            &tool("last", json!({"names": ["batch-a", "missing-lane", "batch-b", "batch-a"]})),
        )
        .await;
        assert_eq!(r["isError"], false, "{r}");
        let sessions = r["structuredContent"]["sessions"].as_array().unwrap();
        assert_eq!(sessions.len(), 3, "{r}");
        assert_eq!(sessions[0]["name"], "batch-a");
        assert_eq!(sessions[0]["sessionId"], a);
        assert_eq!(sessions[0]["replies"], json!(["echo: ping-a"]));
        assert_eq!(sessions[1]["name"], "missing-lane");
        assert!(sessions[1]["error"].as_str().is_some_and(|e| !e.is_empty()), "{r}");
        assert_eq!(sessions[2]["name"], "batch-b");
        assert_eq!(sessions[2]["sessionId"], b);
        assert_eq!(sessions[2]["replies"], json!([]));
        assert!(text(&r).contains("## batch-a\necho: ping-a"), "{r}");
        assert!(text(&r).contains("## missing-lane\nerror:"), "{r}");
        assert!(text(&r).contains("## batch-b\n(no replies yet)"), "{r}");

        // Batch `info`: two live sessions + one missing session.
        let r = super::super::call(
            &client,
            &tool("info", json!({"names": ["batch-b", "missing-lane", "batch-a"]})),
        )
        .await;
        assert_eq!(r["isError"], false, "{r}");
        let sessions = r["structuredContent"]["sessions"].as_array().unwrap();
        assert_eq!(sessions.len(), 3, "{r}");
        assert_eq!(sessions[0]["name"], "batch-b");
        assert_eq!(sessions[0]["info"]["sessionId"], b);
        assert_eq!(sessions[1]["name"], "missing-lane");
        assert!(sessions[1]["error"].as_str().is_some_and(|e| !e.is_empty()), "{r}");
        assert_eq!(sessions[2]["name"], "batch-a");
        assert_eq!(sessions[2]["info"]["sessionId"], a);

        // Passing both `name` and `names` is an explicit error.
        let err = super::super::call(
            &client,
            &tool("info", json!({"name": "batch-a", "names": ["batch-b"]})),
        )
        .await;
        assert_eq!(err["isError"], true, "{err}");
    }
}
