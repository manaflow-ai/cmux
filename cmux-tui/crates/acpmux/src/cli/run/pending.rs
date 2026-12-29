//! `acpmux pending [SESSION...] [--compact | -q | --count]`: list pending permission requests
//! across sessions and held inter-session messages, with optional session filtering (including
//! stdin `-` piping) and script-friendly compact/quiet/count views.

use crate::cli::errors;
use crate::client::Client;
use crate::rpc::method;
use anyhow::Result;
use clap::Args;
use cmux_json::JsonSet as _;
use serde_json::{Value, json};
use std::sync::Arc;

/// Arguments for `acpmux pending`.
#[derive(Args, Debug, Clone, Default)]
pub struct PendingArgs {
    /// Limit to these session names, ids, or `host/name` targets (pass `-` to read from stdin).
    #[arg(value_name = "SESSION")]
    pub sessions: Vec<String>,
    /// Filter pending items by kind (repeatable or comma-separated, case-insensitive; e.g.
    /// `execute`, `edit`, `question`, `held`).
    #[arg(long = "kind", value_name = "KIND")]
    pub kinds: Vec<String>,
    /// Exclude pending items matching these kinds (repeatable or comma-separated,
    /// case-insensitive; e.g. `execute`, `edit`, `question`, `held`).
    #[arg(long = "exclude-kind", value_name = "KIND")]
    pub exclude_kinds: Vec<String>,
    /// Concise single-line output per pending item (`session [kind] title id=PERMISSION_ID`),
    /// omitting verbose answer instructions.
    #[arg(long, conflicts_with_all = ["quiet", "count", "summary"])]
    pub compact: bool,
    /// Print only one `permissionId` per line for scripting/piping (empty output when none).
    #[arg(long, short = 'q', conflicts_with_all = ["compact", "count", "summary"])]
    pub quiet: bool,
    /// Print only the count of matching pending items (`<N>` in text mode,
    /// `{"pending": N, "heldMessages": M, "total": N+M}` with `--json`).
    #[arg(long, conflicts_with_all = ["compact", "quiet", "summary"])]
    pub count: bool,
    /// Print one-line aggregate counts by kind and session (`--json` emits a structured summary).
    #[arg(long, conflicts_with_all = ["compact", "quiet", "count"])]
    pub summary: bool,
}

/// Normalize repeatable / comma-separated `--kind` flags into lowercase tokens.
pub(crate) fn parse_kind_filters(raw: &[String]) -> Vec<String> {
    raw.iter()
        .flat_map(|item| item.split(','))
        .map(|part| part.trim().to_ascii_lowercase())
        .filter(|part| !part.is_empty())
        .collect()
}

/// True when a pending permission item matches any requested kind in `kinds` (empty matches all).
pub(crate) fn matches_pending_kind(item: &Value, kinds: &[String]) -> bool {
    if kinds.is_empty() {
        return true;
    }
    let kind = item.get("kind").and_then(Value::as_str).unwrap_or("").trim();
    let is_question = item.get("question").and_then(Value::as_bool).unwrap_or(false);
    kinds.iter().any(|want| {
        if want == "question" && is_question {
            true
        } else {
            !kind.is_empty() && kind.eq_ignore_ascii_case(want)
        }
    })
}

/// True when a pending permission item matches `include` (if non-empty) and is not excluded by `exclude`.
pub(crate) fn matches_pending_kind_filters(
    item: &Value,
    include: &[String],
    exclude: &[String],
) -> bool {
    matches_pending_kind(item, include)
        && (exclude.is_empty() || !matches_pending_kind(item, exclude))
}

/// Strip a leading `<peer>/` prefix from `value` when `peer` is present (case-insensitive on the
/// host prefix, as `remote_summary` stores peer names as `host/name`).
fn strip_peer_prefix<'a>(value: &'a str, peer: Option<&str>) -> &'a str {
    let Some(p) = peer else {
        return value;
    };
    if let Some((head, rest)) = value.split_once('/')
        && head.eq_ignore_ascii_case(p)
    {
        return rest;
    }
    value
}

/// Whether `session` matches any target in `filters` (exact `sessionId`, case-insensitive `name`
/// or `handle`, or `peer/<id|name|handle>`). Handles both bare peer names and `remote_summary`'s
/// `host/name` peer format. Empty `filters` matches every session.
pub(crate) fn matches_session_filter(session: &Value, filters: &[String]) -> bool {
    if filters.is_empty() {
        return true;
    }
    let id = session.get("sessionId").and_then(Value::as_str).unwrap_or("");
    let name = session.get("name").and_then(Value::as_str).unwrap_or("");
    let handle = session.get("handle").and_then(Value::as_str).unwrap_or("");
    let peer = session.get("peer").and_then(Value::as_str).map(str::trim).filter(|p| !p.is_empty());

    let bare_id = strip_peer_prefix(id, peer);
    let bare_name = strip_peer_prefix(name, peer);
    let bare_handle = strip_peer_prefix(handle, peer);

    let matches_key = |needle: &str| -> bool {
        (!id.is_empty() && (id == needle || bare_id == needle))
            || (!name.is_empty()
                && (name.eq_ignore_ascii_case(needle) || bare_name.eq_ignore_ascii_case(needle)))
            || (!handle.is_empty()
                && (handle.eq_ignore_ascii_case(needle)
                    || bare_handle.eq_ignore_ascii_case(needle)))
    };

    filters.iter().any(|raw| {
        let f = raw.trim();
        if f.is_empty() {
            return false;
        }
        if let Some((f_host, f_target)) = f.split_once('/') {
            peer.is_some_and(|p| p.eq_ignore_ascii_case(f_host.trim()))
                && matches_key(f_target.trim())
        } else {
            matches_key(f)
        }
    })
}

/// Collapse embedded line breaks and whitespace runs into single spaces so `--compact` stays
/// strictly one line per item even for multiline titles (e.g. `AskUserQuestion`).
fn compact_one_line(text: &str) -> String {
    text.split_whitespace().collect::<Vec<_>>().join(" ")
}

/// What `acpmux pending` prints: each pending permission of a listed session (read with one
/// `_acpmux/info` a session that has one) and the messages a listed session's Claude Code holds.
/// `via` the v2 list it reads every live row, fetched as the list writes it; else the v1 list.
pub(crate) async fn pending_output_with(
    client: &Arc<Client>,
    via: crate::cli::list_read::Via,
    args: &PendingArgs,
    json_out: bool,
) -> Result<String> {
    if args.quiet && json_out {
        return Err(errors::AppError::usage("--quiet cannot be combined with --json").into());
    }
    if args.compact && json_out {
        return Err(errors::AppError::usage("--compact cannot be combined with --json").into());
    }
    let filters = if args.sessions.is_empty() {
        Vec::new()
    } else {
        super::batch_read::expand_session_targets(&args.sessions)?
    };
    let source = via.open(client).await?;
    let sessions = match source {
        Some(mut source) => {
            // Only the rows that wait on a permission or hold a message are fetched: the
            // whole live view's rows cost the daemon as much as every chat on each call.
            let may_keep =
                |s: &_| crate::cli::list_read::pending(s) || crate::cli::list_read::held(s);
            source.rows(acpmux_client::wire::ListView::Live, &may_keep).await?
        }
        None => {
            let v = client.whole_list(method::MUX_SESSIONS, json!({})).await?;
            v.get("sessions").and_then(Value::as_array).cloned().unwrap_or_default()
        }
    };
    let sessions: Vec<Value> =
        sessions.into_iter().filter(|s| matches_session_filter(s, &filters)).collect();

    let kind_filters = parse_kind_filters(&args.kinds);
    let exclude_kind_filters = parse_kind_filters(&args.exclude_kinds);
    let held_excluded = exclude_kind_filters.iter().any(|k| k == "held");
    let want_held =
        !held_excluded && (kind_filters.is_empty() || kind_filters.iter().any(|k| k == "held"));
    let only_held = !kind_filters.is_empty() && kind_filters.iter().all(|k| k == "held");

    let mut out = Vec::new();
    // Other sessions' messages a chat's Claude Code holds (`hub/native_messaging.rs`).
    let held = if want_held { held_messages(&sessions) } else { Vec::new() };
    for s in sessions {
        if only_held || s.get("pendingPermissions").and_then(Value::as_u64).unwrap_or(0) == 0 {
            continue;
        }
        let id = s.get("sessionId").and_then(Value::as_str).unwrap_or("").to_owned();
        let name = s.get("name").and_then(Value::as_str).unwrap_or("").to_owned();
        let d = client.request(method::MUX_INFO, json!({"sessionId": id})).await?;
        for p in d.get("pending").and_then(Value::as_array).cloned().unwrap_or_default() {
            let req = p.get("request").cloned().unwrap_or(Value::Null);
            let title = req
                .pointer("/toolCall/title")
                .and_then(Value::as_str)
                .unwrap_or("permission")
                .to_owned();
            let kind =
                req.pointer("/toolCall/kind").and_then(Value::as_str).unwrap_or("").to_owned();
            let options: Vec<Value> =
                req.get("options").and_then(Value::as_array).cloned().unwrap_or_default();
            let hint = crate::question_answer::pending_hint(&req, &name);
            let is_question = crate::question_answer::question(&req).is_some();
            // The ask's Needs you link: an agent writes it in a reply instead of restating
            // the ask, and the pane draws it as a chip that opens the list on this ask.
            let needs_you = p
                .get("permissionId")
                .and_then(Value::as_str)
                .map(|pid| format!("cmux://needs-you/{pid}"));
            let item = json!({"session": name, "sessionId": id, "permissionId": p.get("permissionId"), "title": title, "kind": kind, "options": options, "question": is_question, "answer": hint, "needsYou": needs_you});
            if matches_pending_kind_filters(&item, &kind_filters, &exclude_kind_filters) {
                out.push(item);
            }
        }
    }
    Ok(render_pending(&out, &held, args, json_out))
}

/// Format collected pending permissions and held messages according to `args` and `json_out`.
pub(crate) fn render_pending(
    out: &[Value],
    held: &[Value],
    args: &PendingArgs,
    json_out: bool,
) -> String {
    let mut text = String::new();
    if args.count {
        if json_out {
            let v = json!({
                "pending": out.len(),
                "heldMessages": held.len(),
                "total": out.len() + held.len(),
            });
            text.push_str(&serde_json::to_string_pretty(&v).unwrap_or_default());
            text.push('\n');
        } else {
            text.push_str(&format!("{}\n", out.len() + held.len()));
        }
        return text;
    }
    if args.summary {
        return render_pending_summary(out, held, json_out);
    }
    if json_out {
        let v = json!({"pending": out, "heldMessages": held});
        text.push_str(&serde_json::to_string_pretty(&v).unwrap_or_default());
        text.push('\n');
        return text;
    }
    if args.quiet {
        for p in out {
            if let Some(pid) =
                p.get("permissionId").and_then(Value::as_str).filter(|s| !s.is_empty())
            {
                text.push_str(pid);
                text.push('\n');
            }
        }
        return text;
    }
    if out.is_empty() && held.is_empty() {
        text.push_str("no pending permissions\n");
        return text;
    }
    if args.compact {
        for p in out {
            let g = |k: &str| p.get(k).and_then(Value::as_str).unwrap_or("");
            let session = compact_one_line(
                Some(g("session")).filter(|s| !s.is_empty()).unwrap_or_else(|| g("sessionId")),
            );
            let kind = compact_one_line(g("kind"));
            let title = compact_one_line(g("title"));
            let pid = compact_one_line(g("permissionId"));
            let id_part = if pid.is_empty() { String::new() } else { format!(" id={pid}") };
            text.push_str(&format!("{session} [{kind}] {title}{id_part}\n"));
        }
        for h in held {
            let g = |k: &str| h.get(k).and_then(Value::as_str).unwrap_or("");
            let session = compact_one_line(
                Some(g("session")).filter(|s| !s.is_empty()).unwrap_or_else(|| g("sessionId")),
            );
            let from_raw =
                Some(g("fromName")).filter(|n| !n.is_empty()).unwrap_or_else(|| g("from"));
            let from =
                compact_one_line(if from_raw.is_empty() { "another-session" } else { from_raw });
            let cause = compact_one_line(g("cause"));
            let cause_part = if cause.is_empty() { String::new() } else { format!(" ({cause})") };
            text.push_str(&format!("{session} [held] from={from}{cause_part}\n"));
        }
        return text;
    }
    for p in out {
        let g = |k: &str| p.get(k).and_then(Value::as_str).unwrap_or("").to_owned();
        text.push_str(&format!(
            "{:<24} {} [{}]  answer: {}\n",
            g("session"),
            g("title"),
            g("kind"),
            g("answer")
        ));
    }
    for h in held {
        text.push_str(&held_message_line(h));
        text.push('\n');
    }
    text
}

/// Render one-line aggregate counts for `acpmux pending --summary` (or structured JSON).
fn render_pending_summary(out: &[Value], held: &[Value], json_out: bool) -> String {
    let mut by_kind: std::collections::BTreeMap<String, usize> = std::collections::BTreeMap::new();
    let mut by_session: std::collections::BTreeMap<String, usize> =
        std::collections::BTreeMap::new();

    for p in out {
        let kind = p
            .get("kind")
            .and_then(Value::as_str)
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .unwrap_or("other")
            .to_ascii_lowercase();
        *by_kind.entry(kind).or_default() += 1;
        let sess = p
            .get("session")
            .and_then(Value::as_str)
            .filter(|s| !s.is_empty())
            .or_else(|| p.get("sessionId").and_then(Value::as_str))
            .unwrap_or("unknown")
            .to_owned();
        *by_session.entry(sess).or_default() += 1;
    }
    for h in held {
        *by_kind.entry("held".to_owned()).or_default() += 1;
        let sess = h
            .get("session")
            .and_then(Value::as_str)
            .filter(|s| !s.is_empty())
            .or_else(|| h.get("sessionId").and_then(Value::as_str))
            .unwrap_or("unknown")
            .to_owned();
        *by_session.entry(sess).or_default() += 1;
    }

    let total = out.len() + held.len();
    if json_out {
        let v = json!({
            "total": total,
            "pending": out.len(),
            "heldMessages": held.len(),
            "byKind": by_kind,
            "bySession": by_session,
        });
        let mut s = serde_json::to_string_pretty(&v).unwrap_or_default();
        s.push('\n');
        return s;
    }

    let fmt_map = |map: &std::collections::BTreeMap<String, usize>| -> Option<String> {
        if map.is_empty() {
            return None;
        }
        let mut pairs: Vec<(&String, usize)> =
            map.iter().filter(|(_, v)| **v > 0).map(|(k, v)| (k, *v)).collect();
        if pairs.is_empty() {
            return None;
        }
        pairs.sort_by(|a, b| b.1.cmp(&a.1).then_with(|| a.0.cmp(b.0)));
        Some(pairs.into_iter().map(|(k, n)| format!("{k}={n}")).collect::<Vec<_>>().join(" "))
    };

    let mut sections = vec![format!("total={total} pending={} held={}", out.len(), held.len())];
    if let Some(s) = fmt_map(&by_kind) {
        sections.push(format!("kind: {s}"));
    }
    if let Some(s) = fmt_map(&by_session) {
        sections.push(format!("sessions: {s}"));
    }
    format!("{}\n", sections.join(" | "))
}

/// The messages each listed session's Claude Code holds (`heldMessages` of its row), as
/// `pending` lists them: each with its session's name and id, and what the person can do.
pub(crate) fn held_messages(sessions: &[Value]) -> Vec<Value> {
    let mut out = Vec::new();
    for s in sessions {
        let name = s.get("name").cloned().unwrap_or(Value::Null);
        let id = s.get("sessionId").cloned().unwrap_or(Value::Null);
        for h in s.get("heldMessages").and_then(Value::as_array).into_iter().flatten() {
            let mut row = h.clone();
            row.set("session", name.clone());
            row.set("sessionId", id.clone());
            row.set("answer", json!(format!(
                "Claude Code holds it for approval (it expires); acpmux cannot release it. Have the sender send it again with {} send",
                crate::program_name::program()
            )));
            out.push(row);
        }
    }
    out
}

/// One `pending` line for a held message.
fn held_message_line(h: &Value) -> String {
    let g = |k: &str| h.get(k).and_then(Value::as_str).unwrap_or("").to_owned();
    let from = Some(g("fromName")).filter(|n| !n.is_empty()).unwrap_or_else(|| g("from"));
    let from = if from.is_empty() { "another session".to_owned() } else { from };
    let cause = g("cause");
    let cause = if cause.is_empty() { String::new() } else { format!(" ({cause})") };
    format!(
        "{:<24} message from {from} held by Claude Code{cause}  answer: {}",
        g("session"),
        g("answer")
    )
}

#[cfg(all(test, acpmux_tests_cli))]
#[path = "pending_tests.rs"]
mod tests;
