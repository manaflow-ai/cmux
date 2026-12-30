//! `acpmux search QUERY...` with optional targeted multi-session filtering (`--session S1,S2...` /
//! `-s S1 -s S2`, `--role`, `--since`): CLI parity with MCP batch `search(names: [...])`.
//! Without `--session`, delegates directly to cross-session `session_search::all`.

use crate::cli::orchestrate::expand_session_key;
use crate::cli::run::resolve_id;
use crate::cli::session_search;
use crate::client::Client;
use crate::output::{age, print_json};
use crate::rpc::method;
use anyhow::{Result, bail};
use clap::Args;
use futures_util::stream::{self, StreamExt as _};
use serde_json::{Map, Value, json};
use std::sync::Arc;

const BATCH_CONCURRENCY: usize = 8;

/// Arguments for `acpmux search`.
#[derive(Args, Debug, Clone)]
pub struct CliSearchArgs {
    /// Words to find together in one prompt or reply, in any case or order.
    #[arg(required = true)]
    pub query: Vec<String>,
    /// Limit search to one or more sessions (repeatable, comma-separated, or `-` to read from stdin).
    #[arg(
        long = "session",
        short = 's',
        alias = "sessions",
        value_name = "SESSION",
        value_delimiter = ','
    )]
    pub sessions: Vec<String>,
    /// With `--session`: only messages from `user`, `assistant`, or `tool`.
    #[arg(long, value_parser = ["user", "assistant", "tool"], requires = "sessions")]
    pub role: Option<String>,
    /// With `--session`: only messages from this long ago or later (`30m`, `24h`, `7d`).
    #[arg(long, value_name = "DURATION", requires = "sessions")]
    pub since: Option<String>,
    /// At most this many matching messages per search (1..=200).
    #[arg(long, short = 'n', default_value_t = 20, value_parser = clap::value_parser!(u32).range(1..=200))]
    pub limit: u32,
}

/// Normalize `--session` values (trim blanks, deduplicate while preserving order).
pub(crate) fn clean_sessions(raw: &[String]) -> Vec<String> {
    let mut out = Vec::new();
    let mut seen = std::collections::HashSet::new();
    for item in raw {
        let s = item.trim();
        if !s.is_empty() && seen.insert(s.to_owned()) {
            out.push(s.to_owned());
        }
    }
    out
}

/// Build `_acpmux/session_search` params for a single resolved session id.
pub(crate) fn session_search_params(
    session_id: &str,
    query: &str,
    role: Option<&str>,
    since_ms: Option<u64>,
    limit: u32,
) -> Value {
    let mut obj = Map::new();
    obj.insert("sessionId".to_owned(), json!(session_id));
    obj.insert("query".to_owned(), json!(query));
    if let Some(r) = role {
        obj.insert("role".to_owned(), json!(r));
    }
    if let Some(ms) = since_ms {
        obj.insert("sinceMs".to_owned(), json!(ms));
    }
    obj.insert("limit".to_owned(), json!(limit));
    Value::Object(obj)
}

/// Format one session result row for multi-session batch JSON.
pub(crate) fn search_batch_item(query: &str, res: Result<Value, String>) -> Value {
    match res {
        Ok(answer) => {
            let hits = answer.get("hits").cloned().unwrap_or_else(|| json!([]));
            let mut obj = Map::new();
            obj.insert("session".to_owned(), json!(query));
            obj.insert("ok".to_owned(), json!(true));
            if let Some(id) = answer.get("sessionId") {
                obj.insert("sessionId".to_owned(), id.clone());
            }
            obj.insert("hits".to_owned(), hits);
            Value::Object(obj)
        }
        Err(error) => json!({
            "session": query,
            "ok": false,
            "error": error,
        }),
    }
}

pub(crate) fn format_hits(hits: &[Value]) -> String {
    if hits.is_empty() {
        return "no message holds every word".to_owned();
    }
    let mut lines = vec![format!("{:<8} {:<5} {:<9} TEXT", "SEQ", "AGE", "ROLE")];
    for h in hits {
        let snippet =
            h.get("snippet").or_else(|| h.get("text")).and_then(Value::as_str).unwrap_or("");
        lines.push(format!(
            "{:<8} {:<5} {:<9} {}",
            h.get("seq").and_then(Value::as_u64).unwrap_or(0),
            h.get("at").and_then(Value::as_u64).map(age).unwrap_or_else(|| "-".into()),
            h.get("role").and_then(Value::as_str).unwrap_or("-"),
            snippet,
        ));
    }
    lines.join("\n")
}

fn print_hits(hits: &[Value]) {
    println!("{}", format_hits(hits));
}

/// Dispatch `acpmux search`: cross-session when `--session` is omitted, targeted single- or
/// multi-session concurrent search when `--session` is provided.
pub async fn run(client: Arc<Client>, args: CliSearchArgs, json_out: bool) -> Result<()> {
    let query_text = args.query.join(" ");
    let expanded_sessions = crate::cli::run::batch_read::expand_session_targets(&args.sessions)?;
    let sessions = clean_sessions(&expanded_sessions);
    if !args.sessions.is_empty() && sessions.is_empty() {
        bail!("--session requires at least one non-empty session name or id");
    }
    if sessions.is_empty() {
        return session_search::all(client, query_text, args.limit, json_out).await;
    }
    let since_ms = args
        .since
        .as_deref()
        .map(crate::cli::run::ls::parse_duration_ms)
        .transpose()?
        .map(|ago| crate::store::now_ms().saturating_sub(ago));

    if sessions.len() == 1 {
        let key = expand_session_key(&sessions[0])?;
        let id = resolve_id(&client, &key).await?;
        let params =
            session_search_params(&id, &query_text, args.role.as_deref(), since_ms, args.limit);
        let answer = client.request(method::MUX_SESSION_SEARCH, params).await?;
        if json_out {
            print_json(&answer);
        } else {
            let hits =
                answer.get("hits").and_then(Value::as_array).map(Vec::as_slice).unwrap_or(&[]);
            print_hits(hits);
        }
        return Ok(());
    }

    let role = args.role.clone();
    let limit = args.limit;
    let rows: Vec<Value> = stream::iter(sessions)
        .map(|target| {
            let client = Arc::clone(&client);
            let query_text = query_text.clone();
            let role = role.clone();
            async move {
                let res = match expand_session_key(&target) {
                    Ok(expanded) => match resolve_id(&client, &expanded).await {
                        Ok(id) => {
                            let params = session_search_params(
                                &id,
                                &query_text,
                                role.as_deref(),
                                since_ms,
                                limit,
                            );
                            match client.request(method::MUX_SESSION_SEARCH, params).await {
                                Ok(mut v) => {
                                    if let Some(obj) = v.as_object_mut() {
                                        obj.entry("sessionId").or_insert_with(|| json!(id));
                                    }
                                    Ok(v)
                                }
                                Err(e) => Err(e.to_string()),
                            }
                        }
                        Err(e) => Err(e.to_string()),
                    },
                    Err(e) => Err(e.to_string()),
                };
                search_batch_item(&target, res)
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
            let hits = row.get("hits").and_then(Value::as_array).map(Vec::as_slice).unwrap_or(&[]);
            print_hits(hits);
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

#[cfg(all(test, acpmux_tests_cli))]
#[path = "search_batch_tests.rs"]
mod tests;
