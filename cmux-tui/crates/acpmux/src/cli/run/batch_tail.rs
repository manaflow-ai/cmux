//! Multi-session and stdin `-` batch `acpmux tail S1 S2...` (and `acpmux session tail`).
//! Single-session calls preserve exact existing streaming/`--follow` behavior via `session_tail::tail`.

use crate::client::Client;
use crate::output::print_json;
use anyhow::{Result, bail};
use clap::Args;
use futures_util::stream::{self, StreamExt as _};
use serde_json::{Map, Value, json};
use std::sync::Arc;

const BATCH_CONCURRENCY: usize = 8;

/// Arguments for `acpmux tail` and `acpmux session tail`.
#[derive(Args, Debug, Clone)]
pub struct TailArgs {
    /// One or more session names, ids, or host/name targets (pass `-` to read from stdin).
    #[arg(required = true, value_name = "SESSION")]
    pub sessions: Vec<String>,
    /// Number of recent events to show per session.
    #[arg(long, short = 'n', visible_alias = "tail", default_value_t = 50)]
    pub last: u64,
    /// Stream new events live (single session only).
    #[arg(long, short)]
    pub follow: bool,
    /// Start after a cursor (`<sessionId>:<seq>` or a seq, single session only), or `seen` for the
    /// reader's cutover.
    #[arg(long)]
    pub since: Option<String>,
}

/// Format one session row for multi-session batch `tail --json`.
pub(super) fn tail_batch_item(query: &str, res: Result<(String, Vec<Value>), String>) -> Value {
    let mut obj = Map::new();
    obj.insert("session".to_owned(), json!(query));
    match res {
        Ok((session_id, events)) => {
            obj.insert("ok".to_owned(), json!(true));
            obj.insert("sessionId".to_owned(), json!(session_id));
            obj.insert("events".to_owned(), Value::Array(events));
        }
        Err(error) => {
            obj.insert("ok".to_owned(), json!(false));
            obj.insert("error".to_owned(), json!(error));
        }
    }
    Value::Object(obj)
}

/// Validate multi-session `tail` flag constraints before contacting the daemon.
pub(super) fn validate_batch_tail_flags(
    session_count: usize,
    follow: bool,
    since: Option<&str>,
) -> Result<()> {
    if session_count <= 1 {
        return Ok(());
    }
    if follow {
        bail!("--follow requires a single session (got {session_count} sessions)");
    }
    if since.is_some_and(|s| s != "seen") {
        bail!(
            "--since <cursor> requires a single session (use --since seen for multi-session tail)"
        );
    }
    Ok(())
}

/// Dispatch `acpmux tail`: single-session delegates directly to `session_tail::tail`; multiple
/// sessions fetch concurrently in order with per-session error isolation.
pub(super) async fn run_tail(
    client: Arc<Client>,
    args: TailArgs,
    json_out: bool,
    suppress_reads: bool,
) -> Result<()> {
    let sessions = super::batch_read::expand_session_targets(&args.sessions)?;
    if sessions.len() == 1 {
        let single = sessions.first().map(String::as_str).unwrap_or_default();
        return crate::session_tail::tail(
            client,
            single,
            args.last,
            args.since,
            args.follow,
            suppress_reads,
        )
        .await;
    }
    validate_batch_tail_flags(sessions.len(), args.follow, args.since.as_deref())?;

    let last = args.last;
    let since = args.since;
    let rows: Vec<Value> = stream::iter(sessions)
        .map(|query| {
            let client = Arc::clone(&client);
            let since = since.clone();
            async move {
                let res =
                    crate::session_tail::collect_tail(&client, &query, last, since, suppress_reads)
                        .await
                        .map_err(|e| e.to_string());
                tail_batch_item(&query, res)
            }
        })
        .buffered(BATCH_CONCURRENCY)
        .collect()
        .await;

    let failed = rows.iter().filter(|r| r.get("ok").and_then(Value::as_bool) != Some(true)).count();
    if json_out {
        let mut envelope = Map::new();
        envelope.insert("ok".to_owned(), json!(failed == 0));
        envelope.insert("failedCount".to_owned(), json!(failed));
        envelope.insert("results".to_owned(), Value::Array(rows));
        print_json(&Value::Object(envelope));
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
            let events =
                row.get("events").and_then(Value::as_array).map(Vec::as_slice).unwrap_or(&[]);
            for ev in events {
                if let Ok(line) = serde_json::to_string(ev) {
                    println!("{line}");
                }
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

#[cfg(all(test, acpmux_tests_cli))]
#[path = "batch_tail_tests.rs"]
mod tests;
