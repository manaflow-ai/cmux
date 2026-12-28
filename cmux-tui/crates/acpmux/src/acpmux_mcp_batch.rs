//! Batch `names` support for `acpmux` MCP `last` and `info` tools.
//!
//! Orchestrators routinely check 5–20 worker sessions in a single turn. Passing `names: [...]`
//! fetches them concurrently over the same daemon connection with per-session error isolation and
//! a strict 64 KiB combined cap across both rendered text and `structuredContent` (including
//! envelope and continuation metadata), replacing N sequential tool calls with 1 while keeping
//! single-`name` calls 100% backwards-compatible.

use std::collections::HashSet;
use std::sync::Arc;

use serde_json::{Map, Value, json};
use tokio::task::JoinSet;

use super::{MAX_LAST, arg, ok, refusal};
use crate::client::Client;
use crate::output::last_replies;
use crate::secret_mcp::error_result;

/// Maximum number of sessions accepted in a single batch `names` call.
pub(super) const MAX_BATCH_NAMES: usize = 20;

/// Maximum combined serialized bytes across `content[0].text` and `structuredContent`.
const MAX_BATCH_BYTES: usize = 64 * 1024;

/// Core high-signal `MUX_INFO` fields kept when an oversized `info` payload is compacted
/// (drops bulky metadata such as `availableCommands` while preserving turn/queue/permission state).
const COMPACT_INFO_FIELDS: &[&str] = &[
    "sessionId",
    "name",
    "status",
    "title",
    "peer",
    "harness",
    "agent",
    "cwd",
    "branch",
    "turn",
    "queued",
    "queuePaused",
    "queue",
    "waitingOn",
    "waitingPrompt",
    "pendingPermissions",
    "lastTurn",
];

/// Strictly bounded scalar `MUX_INFO` fields kept if `turn`, `queue`, or `lastTurn` itself overflows.
const SCALAR_INFO_FIELDS: &[&str] = &[
    "sessionId",
    "name",
    "status",
    "peer",
    "harness",
    "agent",
    "cwd",
    "branch",
    "queued",
    "queuePaused",
    "waitingOn",
    "pendingPermissions",
];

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

fn build_structured(sessions: &[Value], truncated: bool, remaining: &[String]) -> Value {
    let mut obj = Map::new();
    obj.insert("sessions".to_owned(), Value::Array(sessions.to_vec()));
    if truncated {
        obj.insert("truncated".to_owned(), Value::Bool(true));
        if !remaining.is_empty() {
            obj.insert("remainingNames".to_owned(), json!(remaining));
        }
    }
    Value::Object(obj)
}

fn build_text(sections: &[String], truncated: bool, remaining: &[String]) -> String {
    let mut text = sections.join("\n\n");
    if truncated {
        let notice = if remaining.is_empty() {
            "\n\n… (truncated to fit 64 KiB batch cap)".to_owned()
        } else {
            format!("\n\n… (truncated; remaining names: {})", remaining.join(", "))
        };
        text.push_str(&notice);
    }
    text
}

fn combined_size(
    sessions: &[Value],
    sections: &[String],
    truncated: bool,
    remaining: &[String],
) -> usize {
    let structured_len = build_structured(sessions, truncated, remaining).to_string().len();
    let text_len = build_text(sections, truncated, remaining).len();
    structured_len.saturating_add(text_len)
}

fn format_entry_section(name: &str, entry: &Value) -> String {
    if let Some(err) = entry.get("error").and_then(Value::as_str) {
        return format!("## {name}\nerror: {err}");
    }
    if let Some(info) = entry.get("info") {
        let pretty = serde_json::to_string_pretty(info).unwrap_or_default();
        return format!("## {name}\n{pretty}");
    }
    if let Some(replies) = entry.get("replies").and_then(Value::as_array) {
        if replies.is_empty() {
            return format!("## {name}\n(no replies yet)");
        }
        let body: Vec<&str> = replies.iter().filter_map(Value::as_str).collect();
        return format!("## {name}\n{}", body.join("\n\n---\n\n"));
    }
    format!("## {name}\n{entry}")
}

/// Compact a single oversized entry (`info` or `replies`) so that the complete batch result
/// (including envelope JSON, continuation metadata, and rendered text) fits within `max_bytes`.
fn shrink_oversized_entry(
    name: &str,
    entry: Value,
    remaining: &[String],
    max_bytes: usize,
) -> (Value, String) {
    // 1. For `info` entries, first strip bulky fields (e.g. slash-command lists) keeping full
    //    turn/queue/permission state; if `turn`/`queue`/`lastTurn` itself is oversized, fall back
    //    to strictly bounded scalar state fields (`queued`, `queuePaused`, `pendingPermissions`, etc.).
    if let Some(info_obj) = entry.get("info").and_then(Value::as_object) {
        for field_set in [COMPACT_INFO_FIELDS, SCALAR_INFO_FIELDS] {
            let mut compact = Map::new();
            for key in field_set {
                if let Some(val) = info_obj.get(*key) {
                    compact.insert((*key).to_owned(), val.clone());
                }
            }
            let candidate =
                json!({"name": name, "info": Value::Object(compact), "infoTruncated": true});
            let section = format_entry_section(name, &candidate);
            if combined_size(
                std::slice::from_ref(&candidate),
                std::slice::from_ref(&section),
                true,
                remaining,
            ) <= max_bytes
            {
                return (candidate, section);
            }
        }
    }

    // 2. For `last` entries with replies, binary-search a UTF-8 reply byte limit that fits both outputs.
    if let Some(replies) = entry.get("replies").and_then(Value::as_array)
        && !replies.is_empty()
    {
        let session_id = entry.get("sessionId").cloned();
        let make_reply_candidate = |per_reply_bytes: usize| -> (Value, String) {
            let trimmed: Vec<Value> = replies
                .iter()
                .map(|r| {
                    let s = r.as_str().unwrap_or("");
                    if s.len() <= per_reply_bytes {
                        Value::String(s.to_owned())
                    } else {
                        let cut = truncate_utf8(s, per_reply_bytes.saturating_sub(3));
                        Value::String(format!("{cut}…"))
                    }
                })
                .collect();
            let mut obj = Map::new();
            obj.insert("name".to_owned(), Value::String(name.to_owned()));
            if let Some(id) = session_id.clone() {
                obj.insert("sessionId".to_owned(), id);
            }
            obj.insert("replies".to_owned(), Value::Array(trimmed));
            obj.insert("repliesTruncated".to_owned(), Value::Bool(true));
            let val = Value::Object(obj);
            let sec = format_entry_section(name, &val);
            (val, sec)
        };
        let max_reply_len =
            replies.iter().filter_map(Value::as_str).map(str::len).max().unwrap_or(0);
        let mut lo = 0usize;
        let mut hi = max_reply_len.min(max_bytes);
        let mut best: Option<(Value, String)> = None;
        while lo <= hi {
            let mid = lo + (hi - lo) / 2;
            let (cand, sec) = make_reply_candidate(mid);
            if combined_size(
                std::slice::from_ref(&cand),
                std::slice::from_ref(&sec),
                true,
                remaining,
            ) <= max_bytes
            {
                best = Some((cand, sec));
                lo = mid.saturating_add(1);
            } else if mid == 0 {
                break;
            } else {
                hi = mid - 1;
            }
        }
        if let Some(fitted) = best {
            return fitted;
        }
    }

    // 3. Fallback: minimal bounded marker telling caller to query this session individually.
    let fallback = json!({
        "name": name,
        "truncated": true,
        "error": "session payload exceeded batch size cap; call with single `name`"
    });
    let section = format_entry_section(name, &fallback);
    if combined_size(
        std::slice::from_ref(&fallback),
        std::slice::from_ref(&section),
        true,
        remaining,
    ) <= max_bytes
    {
        return (fallback, section);
    }
    let minimal = json!({"name": name, "truncated": true});
    let min_section = format!("## {name}\n(truncated)");
    (minimal, min_section)
}

fn pack_batch_results(
    names: &[String],
    rows: Vec<Option<(Value, String)>>,
    max_bytes: usize,
) -> (String, Value) {
    let mut sessions: Vec<Value> = Vec::with_capacity(names.len());
    let mut sections: Vec<String> = Vec::with_capacity(names.len());
    let mut remaining_names: Vec<String> = Vec::new();
    let mut truncated = false;

    for (idx, (name, slot)) in names.iter().zip(rows.into_iter()).enumerate() {
        let (entry, section) = slot.unwrap_or_else(|| {
            let err = json!({"name": name, "error": "session lookup task did not finish"});
            let sec = format_entry_section(name, &err);
            (err, sec)
        });
        let rest = &names[idx + 1..];

        let mut cand_sessions = sessions.clone();
        let mut cand_sections = sections.clone();
        cand_sessions.push(entry.clone());
        cand_sections.push(section.clone());

        // Check whether including this entry fits within `max_bytes`. When more sessions follow,
        // reserve space for `truncated: true` + `remainingNames: rest` so we never accept an entry
        // that leaves no room for its own continuation metadata if the next entry overflows.
        let exact_fit = combined_size(&cand_sessions, &cand_sections, truncated, &[]) <= max_bytes;
        let fit_with_rest = rest.is_empty()
            || combined_size(&cand_sessions, &cand_sections, true, rest) <= max_bytes;

        if exact_fit && fit_with_rest {
            sessions = cand_sessions;
            sections = cand_sections;
            continue;
        }

        if sessions.is_empty() {
            // Even the first session alone exceeded the cap: shrink it so neither `text` nor
            // `structuredContent` can bypass `max_bytes`, and report any remaining names.
            let (fitted_entry, fitted_section) =
                shrink_oversized_entry(name, entry, rest, max_bytes);
            sessions.push(fitted_entry);
            sections.push(fitted_section);
            truncated = true;
            remaining_names.extend(rest.iter().cloned());
            break;
        }

        truncated = true;
        remaining_names.extend(names[idx..].iter().cloned());
        break;
    }

    let structured = build_structured(&sessions, truncated, &remaining_names);
    let mut text = build_text(&sections, truncated, &remaining_names);
    let structured_len = structured.to_string().len();
    if text.len().saturating_add(structured_len) > max_bytes {
        let text_budget = max_bytes.saturating_sub(structured_len);
        let suffix = "…";
        if text_budget >= suffix.len() {
            let cut = truncate_utf8(&text, text_budget - suffix.len());
            text = format!("{cut}{suffix}");
        } else {
            text = truncate_utf8(&text, text_budget).to_owned();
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
                    let entry = match crate::cli::run::resolve_id(&daemon, &name).await {
                        Err(e) => json!({"name": name, "error": format!("{e:#}")}),
                        Ok(id) => match last_replies(&daemon, &id, count as usize).await {
                            Ok(replies) => {
                                json!({"name": name, "sessionId": id, "replies": replies})
                            }
                            Err(e) => {
                                json!({"name": name, "sessionId": id, "error": format!("{e:#}")})
                            }
                        },
                    };
                    let section = format_entry_section(&name, &entry);
                    (idx, entry, section)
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
                    let entry = match crate::cli::run::session_info(&daemon, &name, false).await {
                        Ok(info) => json!({"name": name, "info": info}),
                        Err(e) => json!({"name": name, "error": format!("{e:#}")}),
                    };
                    let section = format_entry_section(&name, &entry);
                    (idx, entry, section)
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
    fn pack_batch_results_enforces_complete_serialized_budget_and_continuation() {
        let names = vec!["a".to_owned(), "b".to_owned(), "c".to_owned()];
        let big = "é".repeat(40);
        let rows = vec![
            Some((json!({"name": "a", "replies": [big]}), format!("## a\n{big}"))),
            Some((json!({"name": "b", "replies": [big]}), format!("## b\n{big}"))),
            None, // simulates a dropped/aborted lookup task
        ];
        let budget = 420;
        let (out_text, structured) = pack_batch_results(&names, rows, budget);
        let total_serialized = out_text.len() + structured.to_string().len();
        assert!(
            total_serialized <= budget,
            "combined output {total_serialized} exceeded budget {budget}: text={} json={}",
            out_text.len(),
            structured.to_string().len()
        );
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

    #[test]
    fn pack_batch_results_fits_oversized_first_info_and_last_entries() {
        // Oversized first `info` entry (e.g. >64 KiB of slash-command descriptions) must not bypass cap.
        let giant_commands: Vec<Value> = (0..400)
            .map(|i| json!({"name": format!("cmd-{i}"), "description": "x".repeat(200)}))
            .collect();
        let huge_info = json!({
            "name": "lane-huge",
            "info": {
                "sessionId": "sid-1",
                "status": "running",
                "cwd": "/repo",
                "turn": {"turnId": "t-1"},
                "queued": 2,
                "queuePaused": true,
                "queue": [{"id": "q-1", "text": "run tests"}, {"id": "q-2", "text": "land"}],
                "pendingPermissions": 1,
                "availableCommands": giant_commands,
            }
        });
        let huge_section = format_entry_section("lane-huge", &huge_info);
        assert!(huge_info.to_string().len() > MAX_BATCH_BYTES);

        let names = vec!["lane-huge".to_owned(), "lane-next".to_owned()];
        let rows = vec![
            Some((huge_info, huge_section)),
            Some((
                json!({"name": "lane-next", "info": {"sessionId": "sid-2", "status": "idle"}}),
                "## lane-next\n{}".to_owned(),
            )),
        ];
        let (out_text, structured) = pack_batch_results(&names, rows, MAX_BATCH_BYTES);
        let total = out_text.len() + structured.to_string().len();
        assert!(total <= MAX_BATCH_BYTES, "oversized first info exceeded cap: {total}");
        assert_eq!(structured["truncated"], json!(true));
        assert_eq!(structured["sessions"][0]["name"], "lane-huge");
        assert_eq!(structured["sessions"][0]["info"]["sessionId"], "sid-1");
        assert_eq!(structured["sessions"][0]["info"]["queued"], json!(2));
        assert_eq!(structured["sessions"][0]["info"]["queuePaused"], json!(true));
        assert_eq!(structured["sessions"][0]["info"]["turn"]["turnId"], "t-1");
        assert_eq!(structured["sessions"][0]["info"]["queue"].as_array().unwrap().len(), 2);
        assert_eq!(structured["sessions"][0]["info"]["pendingPermissions"], json!(1));
        assert_eq!(structured["sessions"][0]["infoTruncated"], json!(true));
        assert!(structured["sessions"][0]["info"].get("availableCommands").is_none());
        assert_eq!(structured["remainingNames"], json!(["lane-next"]));

        // Even when `queue` itself exceeds 64 KiB, scalar `queued`/`queuePaused` state survives.
        let huge_queue_info = json!({
            "name": "lane-bigq",
            "info": {
                "sessionId": "sid-bigq",
                "status": "running",
                "queued": 3,
                "queuePaused": false,
                "queue": [{"id": "q-1", "text": "z".repeat(MAX_BATCH_BYTES + 1024)}],
            }
        });
        let huge_q_sec = format_entry_section("lane-bigq", &huge_queue_info);
        let (q_text, q_structured) = pack_batch_results(
            &["lane-bigq".to_owned()],
            vec![Some((huge_queue_info, huge_q_sec))],
            MAX_BATCH_BYTES,
        );
        let q_total = q_text.len() + q_structured.to_string().len();
        assert!(q_total <= MAX_BATCH_BYTES, "oversized queue info exceeded cap: {q_total}");
        assert_eq!(q_structured["sessions"][0]["info"]["queued"], json!(3));
        assert_eq!(q_structured["sessions"][0]["info"]["queuePaused"], json!(false));
        assert!(q_structured["sessions"][0]["info"].get("queue").is_none());
        assert_eq!(q_structured["sessions"][0]["infoTruncated"], json!(true));

        // Oversized first `last` entry (>64 KiB reply) is truncated cleanly in both outputs.
        let giant_reply = "é".repeat(50_000);
        let huge_last =
            json!({"name": "lane-chatty", "sessionId": "sid-3", "replies": [giant_reply]});
        let huge_last_sec = format_entry_section("lane-chatty", &huge_last);
        let (last_text, last_structured) = pack_batch_results(
            &["lane-chatty".to_owned(), "lane-2".to_owned()],
            vec![Some((huge_last, huge_last_sec)), None],
            MAX_BATCH_BYTES,
        );
        let last_total = last_text.len() + last_structured.to_string().len();
        assert!(last_total <= MAX_BATCH_BYTES, "oversized first last exceeded cap: {last_total}");
        assert_eq!(last_structured["truncated"], json!(true));
        assert_eq!(last_structured["sessions"][0]["repliesTruncated"], json!(true));
        assert_eq!(last_structured["remainingNames"], json!(["lane-2"]));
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
