//! Multi-session and stdin `-` batch `acpmux tail S1 S2...` (and `acpmux session tail`).
//! Single-session calls preserve exact existing streaming/`--follow` behavior via `session_tail::tail`.
//! Multi-session text mode streams one page at a time directly to stdout (O(1) memory), JSON mode
//! enforces strict per-session and total byte budgets, and both race against `session_tail::unread()`.

use crate::client::Client;
use crate::output::print_json;
use crate::session_tail::{Flow, TailFilter};
use anyhow::{Result, bail};
use clap::Args;
use serde_json::{Map, Value, json};
use std::io::{self, Write as _};
use std::sync::Arc;

/// Max serialized event bytes retained per session in multi-session `--json` mode (2 MiB).
pub(super) const BATCH_JSON_SESSION_MAX_BYTES: usize = 2 * 1024 * 1024;
/// Max serialized event bytes retained across all sessions in multi-session `--json` mode (16 MiB).
pub(super) const BATCH_JSON_TOTAL_MAX_BYTES: usize = 16 * 1024 * 1024;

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
    /// Only show events of these kinds (comma-separated and/or repeatable, e.g. `--kind user_message,turn_end`).
    #[arg(long = "kind", alias = "kinds", value_name = "KIND", value_delimiter = ',')]
    pub kinds: Vec<String>,
    /// Only show events whose text/payload contains this substring (case-insensitive).
    #[arg(long, value_name = "TEXT")]
    pub contains: Option<String>,
    /// Print one concise human-readable line per event instead of raw JSON lines.
    #[arg(long)]
    pub compact: bool,
}

/// Format one session row for multi-session batch `tail --json`.
pub(super) fn tail_batch_item(
    query: &str,
    res: Result<(String, Vec<Value>, bool), String>,
) -> Value {
    let mut obj = Map::new();
    obj.insert("session".to_owned(), json!(query));
    match res {
        Ok((session_id, events, truncated)) => {
            obj.insert("ok".to_owned(), json!(true));
            obj.insert("sessionId".to_owned(), json!(session_id));
            if truncated {
                obj.insert("truncated".to_owned(), json!(true));
            }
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

/// Write a line to stdout, returning `Flow::Stop` on broken pipe instead of failing.
fn write_stdout_line(text: &str) -> io::Result<Flow> {
    let mut out = io::stdout();
    match writeln!(out, "{text}").and_then(|()| out.flush()) {
        Ok(()) => Ok(Flow::Go),
        Err(e)
            if matches!(
                e.kind(),
                io::ErrorKind::BrokenPipe
                    | io::ErrorKind::ConnectionReset
                    | io::ErrorKind::NotConnected
            ) =>
        {
            Ok(Flow::Stop)
        }
        Err(e) => Err(e),
    }
}

/// Dispatch `acpmux tail`: single-session delegates directly to `session_tail::tail`; multiple
/// sessions stream directly in text mode or enforce bounded memory in JSON mode, raced with `unread()`.
pub(super) async fn run_tail(
    client: Arc<Client>,
    args: TailArgs,
    json_out: bool,
    suppress_reads: bool,
) -> Result<()> {
    if args.compact && json_out {
        return Err(crate::cli::errors::AppError::usage(
            "--compact cannot be combined with --json",
        )
        .into());
    }
    let tail_filter = TailFilter::new(&args.kinds, args.contains.as_deref(), args.compact)?;
    let sessions = super::batch_read::expand_session_targets(&args.sessions)?;
    if sessions.len() == 1 {
        let single = sessions.first().map(String::as_str).unwrap_or_default();
        return crate::session_tail::tail_filtered(
            client,
            single,
            args.last,
            args.since,
            args.follow,
            suppress_reads,
            tail_filter,
        )
        .await;
    }
    validate_batch_tail_flags(sessions.len(), args.follow, args.since.as_deref())?;

    // Race batch execution against `unread()` so abandoned pipelines stop reading immediately.
    tokio::select! {
        r = run_tail_batch(client, sessions, args.last, args.since, json_out, suppress_reads, tail_filter) => r,
        () = crate::session_tail::unread() => Ok(()),
    }
}

async fn run_tail_batch(
    client: Arc<Client>,
    sessions: Vec<String>,
    last: u64,
    since: Option<String>,
    json_out: bool,
    suppress_reads: bool,
    tail_filter: TailFilter,
) -> Result<()> {
    if !json_out {
        // Stream each session one page at a time directly to stdout (O(1) memory).
        let mut failed = 0usize;
        for (idx, query) in sessions.iter().enumerate() {
            if idx > 0 && write_stdout_line("")? == Flow::Stop {
                return Ok(());
            }
            if write_stdout_line(&format!("=== {query} ==="))? == Flow::Stop {
                return Ok(());
            }
            match crate::session_tail::stream_snapshot(
                &client,
                query,
                last,
                since.clone(),
                suppress_reads,
                tail_filter.clone(),
            )
            .await
            {
                Ok(Flow::Stop) => return Ok(()),
                Ok(Flow::Go) => {}
                Err(err) => {
                    failed += 1;
                    if write_stdout_line(&format!("error: {err}"))? == Flow::Stop {
                        return Ok(());
                    }
                }
            }
        }
        if failed > 0 {
            bail!("{failed} of {} session(s) failed", sessions.len());
        }
        return Ok(());
    }

    let mut remaining = BATCH_JSON_TOTAL_MAX_BYTES;
    let mut rows: Vec<Value> = Vec::with_capacity(sessions.len());
    for query in &sessions {
        let budget = remaining.min(BATCH_JSON_SESSION_MAX_BYTES);
        let res = if budget == 0 {
            match crate::cli::run::resolve_id(&client, query).await {
                Ok(id) => Ok((id, Vec::new(), true)),
                Err(e) => Err(e.to_string()),
            }
        } else {
            match crate::session_tail::collect_tail_bounded(
                &client,
                query,
                last,
                since.clone(),
                suppress_reads,
                tail_filter.clone(),
                budget,
            )
            .await
            {
                Ok((id, events, used, truncated)) => {
                    remaining = remaining.saturating_sub(used);
                    Ok((id, events, truncated))
                }
                Err(e) => Err(e.to_string()),
            }
        };
        rows.push(tail_batch_item(query, res));
    }

    let failed = rows.iter().filter(|r| r.get("ok").and_then(Value::as_bool) != Some(true)).count();
    let mut envelope = Map::new();
    envelope.insert("ok".to_owned(), json!(failed == 0));
    envelope.insert("failedCount".to_owned(), json!(failed));
    envelope.insert("results".to_owned(), Value::Array(rows));
    print_json(&Value::Object(envelope));
    if failed > 0 {
        crate::cli::errors::exit_code(1);
    }
    Ok(())
}

#[cfg(all(test, acpmux_tests_cli))]
#[path = "batch_tail_tests.rs"]
mod tests;
