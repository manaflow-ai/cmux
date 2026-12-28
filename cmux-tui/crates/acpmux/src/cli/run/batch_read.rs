//! Batch multi-session `acpmux last S1 S2...` and `acpmux info S1 S2...` (CLI parity with MCP
//! batch `last` and `info`). Single-session calls keep their exact existing stdout and JSON format.

use crate::cli::select;
use crate::client::Client;
use crate::output::print_json;
use anyhow::{Result, bail};
use clap::Args;
use futures_util::stream::{self, StreamExt as _};
use serde_json::{Value, json};
use std::collections::HashSet;
use std::io::BufRead;
use std::sync::Arc;

/// Arguments for `acpmux last`.
#[derive(Args, Debug, Clone)]
pub struct LastArgs {
    /// One or more session names, ids, or host/name targets (pass `-` to read from stdin).
    #[arg(required = true, value_name = "SESSION")]
    pub sessions: Vec<String>,
    /// How many replies, newest last.
    #[arg(long, short = 'n', default_value_t = 1)]
    pub count: usize,
}

/// Arguments for `acpmux info` and `acpmux session info`.
#[derive(Args, Debug, Clone)]
pub struct InfoArgs {
    /// One or more session names, ids, or host/name targets (pass `-` to read from stdin).
    #[arg(required = true, value_name = "SESSION")]
    pub sessions: Vec<String>,
    /// Print only these comma-separated fields, one per line as `field<TAB>value` (a single
    /// field prints its bare value); a dotted path reads a nested one (`turn.activity`).
    /// With --json, an object of just those fields.
    #[arg(long, value_name = "FIELD[,FIELD…]")]
    pub fields: Option<String>,
}

const BATCH_CONCURRENCY: usize = 8;

/// Expand any `-` entries in a session list by reading whitespace/newline-separated session keys
/// from `reader` (for example `acpmux ls -q | acpmux last -`). Deduplicates exact repeats while
/// preserving order, and returns an error if `-` yields no session keys at all.
pub(crate) fn expand_session_targets_with<R: BufRead>(
    raw: &[String],
    mut reader: R,
) -> Result<Vec<String>> {
    if !raw.iter().any(|item| item.trim() == "-") {
        return Ok(raw.to_vec());
    }
    let mut stdin_tokens: Vec<String> = Vec::new();
    let mut line = String::new();
    loop {
        line.clear();
        let n = reader.read_line(&mut line)?;
        if n == 0 {
            break;
        }
        for tok in line.split_whitespace() {
            stdin_tokens.push(tok.to_owned());
        }
    }
    let mut out: Vec<String> = Vec::new();
    let mut seen: HashSet<String> = HashSet::new();
    let mut used_stdin = false;
    for item in raw {
        let trimmed = item.trim();
        if trimmed == "-" {
            if !used_stdin {
                used_stdin = true;
                for tok in &stdin_tokens {
                    if seen.insert(tok.clone()) {
                        out.push(tok.clone());
                    }
                }
            }
        } else if !trimmed.is_empty() && seen.insert(trimmed.to_owned()) {
            out.push(trimmed.to_owned());
        }
    }
    if out.is_empty() {
        bail!("no session names or ids read from stdin (pipe `acpmux ls -q` into `-`)");
    }
    Ok(out)
}

/// Expand any `-` entries in `raw` from `std::io::stdin()` (no-op when `-` is absent).
pub(crate) fn expand_session_targets(raw: &[String]) -> Result<Vec<String>> {
    if !raw.iter().any(|item| item.trim() == "-") {
        return Ok(raw.to_vec());
    }
    expand_session_targets_with(raw, std::io::stdin().lock())
}

/// Format one `last` session row for multi-session batch JSON.
pub(super) fn last_batch_item(query: &str, res: Result<(String, Vec<String>), String>) -> Value {
    match res {
        Ok((session_id, replies)) => json!({
            "session": query,
            "ok": true,
            "sessionId": session_id,
            "replies": replies,
        }),
        Err(error) => json!({
            "session": query,
            "ok": false,
            "error": error,
        }),
    }
}

/// Format one `info` session row for multi-session batch JSON.
pub(super) fn info_batch_item(
    query: &str,
    res: Result<Value, String>,
    field_paths: Option<&[String]>,
) -> Value {
    match res {
        Ok(record) => {
            let data = match field_paths {
                Some(paths) => select::project_fields(&record, paths),
                None => record,
            };
            json!({
                "session": query,
                "ok": true,
                "info": data,
            })
        }
        Err(error) => json!({
            "session": query,
            "ok": false,
            "error": error,
        }),
    }
}

/// Run `acpmux last SESSION...`: single-session preserves exact existing stdout/JSON format;
/// multiple sessions fetch concurrently in order with per-session error isolation.
pub(super) async fn run_last(
    client: Arc<Client>,
    sessions: &[String],
    count: usize,
    json_out: bool,
) -> Result<()> {
    let sessions = expand_session_targets(sessions)?;
    if sessions.len() > 1 {
        return run_last_batch(client, &sessions, count, json_out).await;
    }
    let session = sessions.first().map(String::as_str).unwrap_or_default();
    let id = super::resolve_id(&client, session).await?;
    let replies = crate::cli::slow_notice::noted(
        "the last replies",
        crate::last_reply::last_replies(&client, &id, count),
    )
    .await?;
    if json_out {
        print_json(&json!({"sessionId": id, "replies": replies}));
    } else {
        for (i, r) in replies.iter().enumerate() {
            if i > 0 {
                println!("\n---\n");
            }
            println!("{r}");
        }
    }
    Ok(())
}

/// Run batch `acpmux last S1 S2 ...` across multiple sessions concurrently (preserving order).
pub(super) async fn run_last_batch(
    client: Arc<Client>,
    sessions: &[String],
    count: usize,
    json_out: bool,
) -> Result<()> {
    let rows: Vec<Value> = stream::iter(sessions.iter().cloned())
        .map(|query| {
            let client = Arc::clone(&client);
            async move {
                let res = match super::resolve_id(&client, &query).await {
                    Ok(id) => match crate::last_reply::last_replies(&client, &id, count).await {
                        Ok(replies) => Ok((id, replies)),
                        Err(e) => Err(e.to_string()),
                    },
                    Err(e) => Err(e.to_string()),
                };
                last_batch_item(&query, res)
            }
        })
        .buffered(BATCH_CONCURRENCY)
        .collect()
        .await;

    let failed = rows.iter().filter(|r| r.get("ok").and_then(Value::as_bool) != Some(true)).count();
    if json_out {
        print_json(&json!({
            "ok": failed == 0,
            "failedCount": failed,
            "results": rows,
        }));
        if failed > 0 {
            crate::cli::errors::exit_code(1);
        }
        return Ok(());
    }
    for (idx, row) in rows.iter().enumerate() {
        if idx > 0 {
            println!();
        }
        let name = row.get("session").and_then(Value::as_str).unwrap_or("?");
        println!("=== {name} ===");
        if row.get("ok").and_then(Value::as_bool) == Some(true) {
            let replies =
                row.get("replies").and_then(Value::as_array).map(Vec::as_slice).unwrap_or(&[]);
            for (i, r) in replies.iter().enumerate() {
                if i > 0 {
                    println!("\n---\n");
                }
                println!("{}", r.as_str().unwrap_or_default());
            }
        } else {
            let err = row.get("error").and_then(Value::as_str).unwrap_or("unknown error");
            println!("error: {err}");
        }
    }
    if failed > 0 {
        bail!("{failed} of {} session(s) failed", rows.len());
    }
    Ok(())
}

/// Run batch `acpmux info S1 S2 ...` across multiple sessions concurrently (preserving order).
pub(super) async fn run_info_batch(
    client: Arc<Client>,
    sessions: &[String],
    fields: Option<&str>,
    json_out: bool,
) -> Result<()> {
    let parsed_fields = fields.map(select::parse_fields).transpose()?;
    let fields_ref = parsed_fields.as_deref();

    let rows: Vec<Value> = stream::iter(sessions.iter().cloned())
        .map(|query| {
            let client = Arc::clone(&client);
            let paths = parsed_fields.clone();
            async move {
                let res = match paths.as_deref() {
                    Some(p) => super::session_info_fields(&client, &query, p).await,
                    None => super::session_info(&client, &query, false).await,
                };
                let mapped = match res {
                    Ok(record) => Ok(record),
                    Err(e) => match crate::send_relay::relayed_row(&e) {
                        Some(row) => Ok(row.clone()),
                        None => Err(e.to_string()),
                    },
                };
                info_batch_item(&query, mapped, paths.as_deref())
            }
        })
        .buffered(BATCH_CONCURRENCY)
        .collect()
        .await;

    let failed = rows.iter().filter(|r| r.get("ok").and_then(Value::as_bool) != Some(true)).count();
    if json_out {
        print_json(&json!({
            "ok": failed == 0,
            "failedCount": failed,
            "results": rows,
        }));
        if failed > 0 {
            crate::cli::errors::exit_code(1);
        }
        return Ok(());
    }
    for (idx, row) in rows.iter().enumerate() {
        if idx > 0 {
            println!();
        }
        let name = row.get("session").and_then(Value::as_str).unwrap_or("?");
        println!("=== {name} ===");
        if row.get("ok").and_then(Value::as_bool) != Some(true) {
            let err = row.get("error").and_then(Value::as_str).unwrap_or("unknown error");
            println!("error: {err}");
            continue;
        }
        let info = row.get("info").unwrap_or(&Value::Null);
        if let Some(paths) = fields_ref {
            if let [only] = paths {
                println!("{}", select::text_field(select::field(info, only)));
            } else {
                for path in paths {
                    println!("{path}\t{}", select::text_field(select::field(info, path)));
                }
            }
        } else {
            let g = |k: &str| {
                info.get(k)
                    .map(|x| match x {
                        Value::String(s) => s.clone(),
                        Value::Null => "-".into(),
                        o => o.to_string(),
                    })
                    .unwrap_or_default()
            };
            println!("name:      {}", g("name"));
            println!("id:        {}", g("sessionId"));
            println!("agent:     {}  (agent session {})", g("harness"), g("agentSessionId"));
            println!("cwd:       {}", g("cwd"));
            println!("status:    {}", g("status"));
            println!("model:     {}", g("model"));
            println!(
                "turns:     {}   events: {}   last seq: {}",
                g("turnCount"),
                g("eventCount"),
                g("lastSeq")
            );
        }
    }
    if failed > 0 {
        bail!("{failed} of {} session(s) failed", rows.len());
    }
    Ok(())
}

#[cfg(all(test, acpmux_tests_cli))]
#[path = "batch_read_tests.rs"]
mod tests;
