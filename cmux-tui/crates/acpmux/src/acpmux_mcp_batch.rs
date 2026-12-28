//! Batch `names` support for `acpmux` MCP `last` and `info` tools.
//!
//! Orchestrators routinely check 5–20 worker sessions in a single turn. Passing `names: [...]`
//! fetches them concurrently over the same daemon connection with per-session error isolation and
//! a strict 64 KiB cap on the complete serialized MCP tool result (including outer JSON envelope,
//! JSON-escaped `content[0].text`, `structuredContent`, and continuation metadata), replacing N
//! sequential tool calls with 1 while keeping single-`name` calls 100% backwards-compatible.

use std::collections::HashSet;
use std::sync::Arc;

use serde_json::{Map, Value, json};
use tokio::task::JoinSet;

use super::{MAX_LAST, arg, ok, refusal};
use crate::client::Client;
use crate::output::last_replies;
use crate::rpc::method;
use crate::secret_mcp::error_result;

/// Maximum number of sessions accepted in a single batch `names` call.
pub(super) const MAX_BATCH_NAMES: usize = 20;

/// Maximum serialized bytes of the entire MCP tool result (`ok(text, structured).to_string()`).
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

fn build_structured(
    sessions: &[Value],
    truncated: bool,
    remaining: &[String],
    remaining_omitted: usize,
) -> Value {
    let mut obj = Map::new();
    obj.insert("sessions".to_owned(), Value::Array(sessions.to_vec()));
    if truncated {
        obj.insert("truncated".to_owned(), Value::Bool(true));
        if !remaining.is_empty() {
            obj.insert("remainingNames".to_owned(), json!(remaining));
        }
        if remaining_omitted > 0 {
            obj.insert("remainingOmitted".to_owned(), json!(remaining_omitted));
        }
    }
    Value::Object(obj)
}

fn build_text(
    sections: &[String],
    truncated: bool,
    remaining: &[String],
    remaining_omitted: usize,
) -> String {
    let mut text = sections.join("\n\n");
    if truncated {
        let notice = if remaining.is_empty() && remaining_omitted == 0 {
            "\n\n… (truncated to fit 64 KiB batch cap)".to_owned()
        } else if remaining_omitted > 0 && remaining.is_empty() {
            format!("\n\n… (truncated; {remaining_omitted} remaining session(s) omitted)")
        } else if remaining_omitted > 0 {
            format!(
                "\n\n… (truncated; remaining names: {} +{remaining_omitted} more)",
                remaining.join(", ")
            )
        } else {
            format!("\n\n… (truncated; remaining names: {})", remaining.join(", "))
        };
        text.push_str(&notice);
    }
    text
}

/// Exact byte length of the complete serialized MCP tool result, including the outer
/// `{"content":[{"type":"text","text":...}],"structuredContent":...,"isError":false}`
/// envelope, JSON escaping of `text`, and all continuation fields.
fn serialized_result_len(
    sessions: &[Value],
    sections: &[String],
    truncated: bool,
    remaining: &[String],
) -> usize {
    let text = build_text(sections, truncated, remaining, 0);
    let structured = build_structured(sessions, truncated, remaining, 0);
    ok(text, structured).to_string().len()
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
    if let Some(hits) = entry.get("hits").and_then(Value::as_array) {
        if hits.is_empty() {
            return format!("## {name}\n(no matches)");
        }
        return format!("## {name}\n{}", format_search_hits(hits));
    }
    format!("## {name}\n{entry}")
}

/// Compact a single oversized entry (`info` or `replies`) so that the complete serialized MCP
/// result (outer envelope, JSON-escaped text, `structuredContent`, and continuation metadata)
/// fits within `max_bytes`.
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
            let mut kept_fields = Map::new();
            for key in field_set {
                if let Some(val) = info_obj.get(*key) {
                    kept_fields.insert((*key).to_owned(), val.clone());
                }
            }
            let candidate =
                json!({"name": name, "info": Value::Object(kept_fields), "infoTruncated": true});
            let section = format_entry_section(name, &candidate);
            if serialized_result_len(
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

    // 2. For `last` entries with replies, binary-search a UTF-8 reply byte limit that fits the
    //    complete serialized MCP result.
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
            if serialized_result_len(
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

    // 2b. For `search` entries with hits, drop trailing hits or shorten snippets to fit `max_bytes`.
    if let Some(hits) = entry.get("hits").and_then(Value::as_array)
        && !hits.is_empty()
    {
        let session_id = entry.get("sessionId").cloned();
        let make_hits_candidate = |keep_hits: usize, snippet_bytes: usize| -> (Value, String) {
            let trimmed: Vec<Value> = hits
                .iter()
                .take(keep_hits)
                .map(|h| {
                    let mut hobj = h.as_object().cloned().unwrap_or_default();
                    if let Some(snip) = hobj.get("snippet").and_then(Value::as_str)
                        && snip.len() > snippet_bytes
                    {
                        let cut = truncate_utf8(snip, snippet_bytes.saturating_sub(3));
                        hobj.insert("snippet".to_owned(), Value::String(format!("{cut}…")));
                    }
                    Value::Object(hobj)
                })
                .collect();
            let mut obj = Map::new();
            obj.insert("name".to_owned(), Value::String(name.to_owned()));
            if let Some(id) = session_id.clone() {
                obj.insert("sessionId".to_owned(), id);
            }
            obj.insert("hits".to_owned(), Value::Array(trimmed));
            obj.insert("hitsTruncated".to_owned(), Value::Bool(true));
            let val = Value::Object(obj);
            let sec = format_entry_section(name, &val);
            (val, sec)
        };
        for keep_hits in (1..=hits.len()).rev() {
            let max_snip = hits
                .iter()
                .take(keep_hits)
                .filter_map(|h| h.get("snippet").and_then(Value::as_str))
                .map(str::len)
                .max()
                .unwrap_or(0);
            let mut lo = 0usize;
            let mut hi = max_snip.min(max_bytes);
            let mut best: Option<(Value, String)> = None;
            while lo <= hi {
                let mid = lo + (hi - lo) / 2;
                let (cand, sec) = make_hits_candidate(keep_hits, mid);
                if serialized_result_len(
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
    }

    // 3. Fallback: minimal bounded marker telling caller to query this session individually.
    let fallback = json!({
        "name": name,
        "truncated": true,
        "error": "session payload exceeded batch size cap; call with single `name`"
    });
    let section = format_entry_section(name, &fallback);
    if serialized_result_len(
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

/// Binary-search the longest UTF-8 prefix of `text` (with `"…"` suffix when shortened) such that
/// `ok(prefix, structured).to_string().len() <= max_bytes`.
fn trim_text_to_fit(text: &str, structured: &Value, max_bytes: usize) -> String {
    if ok(text.to_owned(), structured.clone()).to_string().len() <= max_bytes {
        return text.to_owned();
    }
    if ok(String::new(), structured.clone()).to_string().len() > max_bytes {
        return String::new();
    }
    let suffix = "…";
    let mut lo = 0usize;
    let mut hi = text.len();
    let mut best = String::new();
    while lo <= hi {
        let mid = lo + (hi - lo) / 2;
        let cut = truncate_utf8(text, mid);
        let cand = if cut.is_empty() { String::new() } else { format!("{cut}{suffix}") };
        if ok(cand.clone(), structured.clone()).to_string().len() <= max_bytes {
            best = cand;
            lo = mid.saturating_add(1);
        } else if mid == 0 {
            break;
        } else {
            hi = mid - 1;
        }
    }
    best
}

fn pack_batch_results(
    names: &[String],
    rows: Vec<Option<(Value, String)>>,
    max_bytes: usize,
) -> Value {
    let mut sessions: Vec<Value> = Vec::with_capacity(names.len());
    let mut sections: Vec<String> = Vec::with_capacity(names.len());
    let mut remaining_names: Vec<String> = Vec::new();
    let mut truncated = false;

    for (idx, (name, slot)) in names.iter().zip(rows).enumerate() {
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

        // Check exact complete serialized MCP result size (`ok(text, structured).to_string()`).
        // When more sessions follow, also reserve room for `truncated: true` + `remainingNames: rest`.
        let exact_fit =
            serialized_result_len(&cand_sessions, &cand_sections, truncated, &[]) <= max_bytes;
        let fit_with_rest = rest.is_empty()
            || serialized_result_len(&cand_sessions, &cand_sections, true, rest) <= max_bytes;

        if exact_fit && fit_with_rest {
            sessions = cand_sessions;
            sections = cand_sections;
            continue;
        }

        if sessions.is_empty() {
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

    // Final unconditional cap enforcement: even with pathologically long session names in
    // `remainingNames` or `sessions[0]`, guarantee `result.to_string().len() <= max_bytes`.
    let mut remaining_omitted = 0usize;
    let mut structured =
        build_structured(&sessions, truncated, &remaining_names, remaining_omitted);
    while ok(String::new(), structured.clone()).to_string().len() > max_bytes {
        if remaining_names.pop().is_some() {
            remaining_omitted += 1;
            truncated = true;
        } else if sessions.len() > 1 {
            sessions.pop();
            sections.pop();
            remaining_omitted += 1;
            truncated = true;
        } else if let Some(first) = sessions.first_mut()
            && first.get("name").is_some()
        {
            *first = json!({"truncated": true});
            sections = vec!["(truncated)".to_owned()];
            truncated = true;
        } else {
            break;
        }
        structured = build_structured(&sessions, truncated, &remaining_names, remaining_omitted);
    }

    let raw_text = build_text(&sections, truncated, &remaining_names, remaining_omitted);
    let text = trim_text_to_fit(&raw_text, &structured, max_bytes);
    ok(text, structured)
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
            pack_batch_results(&names, rows, MAX_BATCH_BYTES)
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
            pack_batch_results(&names, rows, MAX_BATCH_BYTES)
        }
    }
}

fn format_search_hits(hits: &[Value]) -> String {
    hits.iter()
        .map(|h| {
            format!(
                "seq {} ({}): {}",
                h.get("seq").and_then(Value::as_u64).unwrap_or(0),
                h.get("role").and_then(Value::as_str).unwrap_or(""),
                h.get("snippet").and_then(Value::as_str).unwrap_or(""),
            )
        })
        .collect::<Vec<_>>()
        .join("\n")
}

pub(super) async fn call_search(daemon: &Arc<Client>, session: &str, args: &Value) -> Value {
    let Some(query) = arg(args, "query") else {
        return error_result("query is required".to_owned());
    };
    let has_names = args.get("names").is_some_and(|v| !v.is_null());
    if has_names {
        let names = match parse_targets(args) {
            Ok(Targets::Many(names)) => names,
            Ok(Targets::One(name)) => vec![name],
            Err(msg) => return error_result(msg),
        };
        let total = names.len();
        let role = args.get("role").cloned();
        let limit = args.get("limit").cloned();
        let query_owned = query.to_owned();
        let mut set: JoinSet<(usize, Value, String)> = JoinSet::new();
        for (idx, name) in names.iter().cloned().enumerate() {
            let daemon = Arc::clone(daemon);
            let query = query_owned.clone();
            let role = role.clone();
            let limit = limit.clone();
            set.spawn(async move {
                let entry = match crate::cli::run::resolve_id(&daemon, &name).await {
                    Err(e) => json!({"name": name, "error": format!("{e:#}")}),
                    Ok(id) => {
                        let params = json!({
                            "sessionId": id,
                            "query": query,
                            "role": role,
                            "limit": limit,
                        });
                        match daemon.request(method::MUX_SESSION_SEARCH, params).await {
                            Ok(r) => {
                                let hits = r
                                    .get("hits")
                                    .and_then(Value::as_array)
                                    .cloned()
                                    .unwrap_or_default();
                                json!({"name": name, "sessionId": id, "hits": hits})
                            }
                            Err(e) => {
                                json!({"name": name, "sessionId": id, "error": format!("{e:#}")})
                            }
                        }
                    }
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
        return pack_batch_results(&names, rows, MAX_BATCH_BYTES);
    }
    let id = match arg(args, "name") {
        Some(name) => match crate::cli::run::resolve_id(daemon, name).await {
            Ok(id) => id,
            Err(e) => return refusal(e),
        },
        None if session.is_empty() => {
            return error_result("this server runs in no acpmux chat: name a session".to_owned());
        }
        None => session.to_owned(),
    };
    let params = json!({
        "sessionId": id,
        "query": query,
        "role": args.get("role"),
        "limit": args.get("limit"),
    });
    match daemon.request(method::MUX_SESSION_SEARCH, params).await {
        Ok(r) => {
            let hits = r.get("hits").and_then(Value::as_array).cloned().unwrap_or_default();
            let text = if hits.is_empty() {
                "No message holds every word.".to_owned()
            } else {
                format_search_hits(&hits)
            };
            ok(text, r)
        }
        Err(e) => refusal(e),
    }
}

/// Parse `ls`'s `status` filter into one or more lowercase states (accepts comma-separated values
/// like `"running,waiting"`). Empty when no status filter was given.
pub(super) fn parse_status_filter(args: &Value) -> Vec<String> {
    let Some(raw) = arg(args, "status") else {
        return Vec::new();
    };
    raw.split(',').map(|s| s.trim().to_ascii_lowercase()).filter(|s| !s.is_empty()).collect()
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "acpmux_mcp_batch_tests.rs"]
mod tests;
