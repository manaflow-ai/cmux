//! `acpmux history SESSION` (and `acpmux session history SESSION`): turn summaries by default
//! (`_acpmux/history`), or packed chat history inspection (`_acpmux/history/read`) when any
//! outline / digest / single-record / batch-filter flag is passed — full CLI parity with the
//! `acpmux` MCP `chat_history` tool.

use crate::cli::orchestrate::{self, expand_session_key};
use crate::cli::run::resolve_id;
use crate::client::Client;
use crate::output::{print_json, short};
use crate::rpc::method;
use anyhow::{Result, bail};
use clap::Args;
use futures_util::stream::{self, StreamExt as _};
use serde_json::{Map, Value, json};
use std::sync::Arc;

const BATCH_CONCURRENCY: usize = 8;

/// Default number of turn summaries when running bare `acpmux history SESSION`.
const DEFAULT_TURN_LIMIT: usize = 20;

/// Arguments for `acpmux history` and `acpmux session history`.
#[derive(Args, Debug, Default, Clone)]
pub struct HistoryArgs {
    /// One or more session names, ids, or host/name targets (pass `-` to read from stdin).
    #[arg(required = true, value_name = "SESSION")]
    pub sessions: Vec<String>,
    /// Maximum turns (default 20) or packed outline/batch records (1..=200; daemon default otherwise).
    #[arg(long, short = 'n')]
    pub limit: Option<usize>,
    /// Read the packed compaction outline (newest first) via `_acpmux/history/read`.
    #[arg(long)]
    pub outline: bool,
    /// Read a packed turn digest for an outline range (`<session>@<first>-<last>`).
    #[arg(long, value_name = "RANGE")]
    pub range: Option<String>,
    /// Read one raw packed record by seq.
    #[arg(long, value_name = "SEQ")]
    pub seq: Option<u64>,
    /// Byte offset into a large record (with `--seq`).
    #[arg(long, value_name = "BYTES")]
    pub offset: Option<u64>,
    /// Batch-read packed records starting at this seq (inclusive).
    #[arg(long = "from-seq", value_name = "SEQ")]
    pub from_seq: Option<u64>,
    /// Batch-read packed records ending at this seq (inclusive).
    #[arg(long = "to-seq", value_name = "SEQ")]
    pub to_seq: Option<u64>,
    /// Batch-read packed records centered on this seq (±`--window`).
    #[arg(long = "around-seq", value_name = "SEQ")]
    pub around_seq: Option<u64>,
    /// Half-window size for `--around-seq` (default 10).
    #[arg(long, value_name = "N")]
    pub window: Option<u64>,
    /// Explicit seqs to batch-read (comma-separated and/or repeatable, e.g. `--seqs 10,12,15`).
    #[arg(long = "seqs", value_name = "SEQ", value_delimiter = ',')]
    pub seqs: Vec<u64>,
    /// Filter batch records by kind (comma-separated and/or repeatable, e.g. `--kind user_message,turn_end`).
    #[arg(long = "kind", alias = "kinds", value_name = "KIND", value_delimiter = ',')]
    pub kinds: Vec<String>,
    /// Case-insensitive substring filter for batch records.
    #[arg(long, value_name = "TEXT")]
    pub contains: Option<String>,
    /// Outline pagination: entries before this outline line (with `--outline`).
    #[arg(long, value_name = "LINE")]
    pub before: Option<u64>,
    /// Outline: show only turns covered by the newest compaction (with `--outline`).
    #[arg(long)]
    pub compacted: bool,
    /// Pack newest live records before reading packed history.
    #[arg(long)]
    pub fresh: bool,
}

impl HistoryArgs {
    /// True when any packed-history flag is present (dispatches to `_acpmux/history/read`).
    pub fn wants_packed_read(&self) -> bool {
        self.outline
            || self.range.is_some()
            || self.seq.is_some()
            || self.offset.is_some()
            || self.has_batch_filter()
            || self.before.is_some()
            || self.compacted
            || self.fresh
    }

    fn has_batch_filter(&self) -> bool {
        self.from_seq.is_some()
            || self.to_seq.is_some()
            || self.around_seq.is_some()
            || self.window.is_some()
            || !self.seqs.is_empty()
            || !self.kinds.is_empty()
            || self.contains.is_some()
    }
}

/// Build and validate `_acpmux/history/read` RPC params from CLI flags.
pub fn build_request(session_id: &str, args: &HistoryArgs) -> Result<Value> {
    let has_range = args.range.is_some();
    let has_seq = args.seq.is_some();
    let has_batch = args.has_batch_filter();
    let has_outline_opts = args.outline || args.before.is_some() || args.compacted;

    if has_range && has_seq {
        bail!("pass --range or --seq, not both");
    }
    if has_batch && (has_range || has_seq) {
        bail!(
            "batch/filter flags (--from-seq/--to-seq/--around-seq/--seqs/--kind/--contains) cannot be combined with --range or --seq"
        );
    }
    if has_outline_opts && (has_range || has_seq || has_batch) {
        bail!(
            "outline flags (--outline/--before/--compacted) cannot be combined with --range, --seq, or batch/filter flags"
        );
    }
    if args.offset.is_some() && !has_seq {
        bail!("--offset requires --seq");
    }
    if args.around_seq.is_some()
        && (args.from_seq.is_some() || args.to_seq.is_some() || !args.seqs.is_empty())
    {
        bail!("--around-seq cannot be combined with --from-seq, --to-seq, or --seqs");
    }
    if !args.seqs.is_empty() && (args.from_seq.is_some() || args.to_seq.is_some()) {
        bail!("--seqs cannot be combined with --from-seq or --to-seq");
    }
    if args.window.is_some() && args.around_seq.is_none() {
        bail!("--window requires --around-seq");
    }
    if let (Some(lo), Some(hi)) = (args.from_seq, args.to_seq)
        && lo > hi
    {
        bail!("--from-seq ({lo}) must be <= --to-seq ({hi})");
    }
    if let Some(seq) = args.seq
        && seq == 0
    {
        bail!("--seq must be >= 1");
    }
    if let Some(s) = args.from_seq
        && s == 0
    {
        bail!("--from-seq must be >= 1");
    }
    if let Some(s) = args.to_seq
        && s == 0
    {
        bail!("--to-seq must be >= 1");
    }
    if let Some(s) = args.around_seq
        && s == 0
    {
        bail!("--around-seq must be >= 1");
    }
    if args.seqs.contains(&0) {
        bail!("--seqs entries must be >= 1");
    }
    if let Some(limit) = args.limit
        && !(1..=200).contains(&limit)
    {
        bail!("--limit for packed history must be between 1 and 200");
    }

    let mut obj = Map::new();
    obj.insert("sessionId".to_owned(), json!(session_id));
    if let Some(range) = &args.range {
        obj.insert("range".to_owned(), json!(range));
    }
    if let Some(seq) = args.seq {
        obj.insert("seq".to_owned(), json!(seq));
    }
    if let Some(offset) = args.offset {
        obj.insert("offset".to_owned(), json!(offset));
    }
    if let Some(from_seq) = args.from_seq {
        obj.insert("fromSeq".to_owned(), json!(from_seq));
    }
    if let Some(to_seq) = args.to_seq {
        obj.insert("toSeq".to_owned(), json!(to_seq));
    }
    if let Some(around_seq) = args.around_seq {
        obj.insert("aroundSeq".to_owned(), json!(around_seq));
    }
    if let Some(window) = args.window {
        obj.insert("window".to_owned(), json!(window));
    }
    if !args.seqs.is_empty() {
        obj.insert("seqs".to_owned(), json!(args.seqs));
    }
    let cleaned_kinds: Vec<String> = args
        .kinds
        .iter()
        .map(|k| k.trim())
        .filter(|k| !k.is_empty())
        .map(ToOwned::to_owned)
        .collect();
    if !cleaned_kinds.is_empty() {
        obj.insert("kinds".to_owned(), json!(cleaned_kinds));
    } else if !args.kinds.is_empty() {
        bail!("--kind requires at least one non-empty kind name");
    }
    if let Some(contains) = &args.contains {
        obj.insert("contains".to_owned(), json!(contains));
    }
    if let Some(limit) = args.limit {
        obj.insert("limit".to_owned(), json!(limit));
    }
    if let Some(before) = args.before {
        obj.insert("before".to_owned(), json!(before));
    }
    if args.compacted {
        obj.insert("compacted".to_owned(), json!(true));
    }
    if args.fresh {
        obj.insert("fresh".to_owned(), json!(true));
    }
    Ok(Value::Object(obj))
}

/// Quote a CLI argument safely for POSIX shells without expanding `$`, backticks, spaces,
/// quotes, or newlines.
fn shell_quote(s: &str) -> String {
    if !s.is_empty()
        && s.bytes().all(|b| {
            b.is_ascii_alphanumeric()
                || matches!(b, b'_' | b'-' | b'.' | b'/' | b':' | b'@' | b',' | b'+' | b'=')
        })
    {
        return s.to_owned();
    }
    let mut out = String::with_capacity(s.len() + 2);
    out.push('\'');
    for ch in s.chars() {
        if ch == '\'' {
            out.push_str("'\\''");
        } else {
            out.push(ch);
        }
    }
    out.push('\'');
    out
}

/// Extract the next `before` outline line number when an outline response has older turns.
fn outline_next_before(answer: &Value, text: &str) -> Option<u64> {
    if let Some(older) = answer.get("olderTurns").and_then(Value::as_u64) {
        if older == 0 {
            return None;
        }
        if let Some(first_range) = answer
            .get("turns")
            .and_then(Value::as_array)
            .and_then(|turns| turns.first())
            .and_then(|t| t.get("range"))
            .and_then(Value::as_str)
            && let Some((_, span)) = first_range.rsplit_once('@')
            && let Some((first, _)) = span.split_once('-')
            && let Ok(n) = first.parse::<u64>()
        {
            return Some(n);
        }
        return None;
    }
    for line in text.lines().rev() {
        if let Some((_, rest)) = line.rsplit_once("before=") {
            let digits: String = rest.chars().take_while(|c| c.is_ascii_digit()).collect();
            if let Ok(n) = digits.parse::<u64>() {
                return Some(n);
            }
        }
    }
    None
}

/// Format CLI continuation flags for `_acpmux/history/read` pagination fields for a named session.
pub fn format_text_for(session_label: &str, args: &HistoryArgs, answer: &Value) -> String {
    let mut out = answer.get("text").and_then(Value::as_str).unwrap_or_default().to_owned();
    let session = shell_quote(session_label);
    if let Some(next) = answer.get("nextOffset").and_then(Value::as_u64) {
        let seq = answer.get("seq").and_then(Value::as_u64).unwrap_or(0);
        let bytes = answer.get("bytes").and_then(Value::as_u64).unwrap_or(0);
        out.push_str(&format!(
            "\n[record {seq} is {bytes} bytes; continue: acpmux history {session} --seq {seq} --offset {next}]"
        ));
    }
    if answer.get("mode").and_then(Value::as_str) == Some("outline")
        && let Some(before) = outline_next_before(answer, &out)
    {
        let mut flags = vec!["--outline".to_owned(), format!("--before {before}")];
        if args.compacted {
            flags.push("--compacted".to_owned());
        }
        if let Some(limit) = args.limit {
            flags.push(format!("--limit {limit}"));
        }
        out.push_str(&format!(
            "\n[older turns remain; continue: acpmux history {session} {}]",
            flags.join(" ")
        ));
    }
    if let Some(np) = answer.get("nextParams").and_then(Value::as_object) {
        let mut flags = Vec::new();
        if let Some(v) = np.get("fromSeq").and_then(Value::as_u64) {
            flags.push(format!("--from-seq {v}"));
        }
        if let Some(v) = np.get("toSeq").and_then(Value::as_u64) {
            flags.push(format!("--to-seq {v}"));
        }
        if let Some(arr) = np.get("seqs").and_then(Value::as_array) {
            let joined: Vec<String> =
                arr.iter().filter_map(Value::as_u64).map(|n| n.to_string()).collect();
            if !joined.is_empty() {
                flags.push(format!("--seqs {}", joined.join(",")));
            }
        }
        if let Some(arr) = np.get("kinds").and_then(Value::as_array) {
            let joined: Vec<&str> = arr.iter().filter_map(Value::as_str).collect();
            if !joined.is_empty() {
                flags.push(format!("--kind {}", shell_quote(&joined.join(","))));
            }
        }
        if let Some(s) = np.get("contains").and_then(Value::as_str) {
            flags.push(format!("--contains {}", shell_quote(s)));
        }
        if let Some(v) = np.get("limit").and_then(Value::as_u64) {
            flags.push(format!("--limit {v}"));
        }
        if !flags.is_empty() {
            out.push_str(&format!(
                "\n[more matching records remain; continue: acpmux history {session} {}]",
                flags.join(" ")
            ));
        }
    } else if let Some(next) = answer.get("nextFromSeq").and_then(Value::as_u64) {
        let mut flags = vec![format!("--from-seq {next}")];
        if let Some(to) = answer.get("toSeq").and_then(Value::as_u64) {
            flags.push(format!("--to-seq {to}"));
        }
        if !args.kinds.is_empty() {
            let cleaned: Vec<&str> =
                args.kinds.iter().map(|k| k.trim()).filter(|k| !k.is_empty()).collect();
            if !cleaned.is_empty() {
                flags.push(format!("--kind {}", shell_quote(&cleaned.join(","))));
            }
        }
        if let Some(s) = &args.contains {
            flags.push(format!("--contains {}", shell_quote(s)));
        }
        if let Some(limit) = args.limit {
            flags.push(format!("--limit {limit}"));
        }
        out.push_str(&format!(
            "\n[more matching records remain; continue: acpmux history {session} {}]",
            flags.join(" ")
        ));
    }
    out
}

/// Format CLI continuation flags using the first session in `args`.
pub fn format_text(args: &HistoryArgs, answer: &Value) -> String {
    let first = args.sessions.first().map(String::as_str).unwrap_or_default();
    format_text_for(first, args, answer)
}

/// Validate multi-session `acpmux history` constraints before contacting the daemon.
pub(crate) fn validate_batch_history_flags(session_count: usize, args: &HistoryArgs) -> Result<()> {
    if session_count <= 1 {
        return Ok(());
    }
    if args.range.is_some() || args.offset.is_some() || args.before.is_some() {
        bail!("--range, --offset, and --before are session-specific and require a single session");
    }
    if args.wants_packed_read() {
        let _ = build_request("validate", args)?;
    }
    Ok(())
}

/// Format bare turn-summary response (`_acpmux/history`) for one session in multi-session text mode.
pub(crate) fn format_turn_summary_text(v: &Value) -> String {
    let turns = v.get("turns").and_then(Value::as_array).map(Vec::as_slice).unwrap_or(&[]);
    if turns.is_empty() {
        return "no turns yet".to_owned();
    }
    let secs = |t: &Value, k: &str| {
        t.get(k)
            .and_then(Value::as_u64)
            .map(|ms| format!("{:.1}s", ms as f64 / 1000.0))
            .unwrap_or_else(|| "-".into())
    };
    let mut lines = Vec::new();
    if v.get("stale").and_then(Value::as_bool) == Some(true) {
        lines.push(format!(
            "peer {} did not answer: turns from this machine's copy of the chat",
            v.get("peer").and_then(Value::as_str).unwrap_or("?")
        ));
    }
    lines.push(format!(
        "{:<5} {:<10} {:>7} {:>7} {:>9} {:>7} {:>5} {:>8} PROMPT",
        "SEQ", "STATUS", "WALL", "START", "QUEUED", "MODEL", "TOOLS", "TOKENS"
    ));
    for t in turns {
        let g = |k: &str| t.get(k).and_then(Value::as_str).unwrap_or("");
        let tokens = t
            .get("tokens")
            .and_then(Value::as_u64)
            .map(|n| n.to_string())
            .unwrap_or_else(|| "-".into());
        let queued = match t.get("queuedOn").and_then(Value::as_str).and_then(|s| s.chars().next())
        {
            Some(ch) => format!("{} {ch}", secs(t, "queuedMs")),
            None => secs(t, "queuedMs"),
        };
        lines.push(format!(
            "{:<5} {:<10} {:>7} {:>7} {:>9} {:>7} {:>5} {:>8} {}",
            t.get("seq").and_then(Value::as_u64).unwrap_or(0),
            g("status"),
            secs(t, "wallMs"),
            secs(t, "toAgentMs"),
            queued,
            secs(t, "firstModelMs"),
            t.get("toolCalls").and_then(Value::as_u64).unwrap_or(0),
            tokens,
            short(g("prompt"), 60),
        ));
    }
    lines.join("\n")
}

/// Format one session row for multi-session batch `acpmux history --json`.
pub(crate) fn history_batch_item(query: &str, res: Result<(String, Value), String>) -> Value {
    let mut obj = Map::new();
    obj.insert("session".to_owned(), json!(query));
    match res {
        Ok((session_id, history)) => {
            obj.insert("ok".to_owned(), json!(true));
            obj.insert("sessionId".to_owned(), json!(session_id));
            obj.insert("history".to_owned(), history);
        }
        Err(error) => {
            obj.insert("ok".to_owned(), json!(false));
            obj.insert("error".to_owned(), json!(error));
        }
    }
    Value::Object(obj)
}

/// Build the batch JSON envelope returned by multi-session `acpmux history --json`.
pub(crate) fn batch_json_envelope(rows: Vec<Value>, failed: usize) -> Value {
    let mut envelope = Map::new();
    envelope.insert("ok".to_owned(), json!(failed == 0));
    envelope.insert("failedCount".to_owned(), json!(failed));
    envelope.insert("results".to_owned(), Value::Array(rows));
    Value::Object(envelope)
}

/// Fetch history across multiple sessions concurrently in order with per-session error isolation.
pub(crate) async fn run_batch_rows(
    client: Arc<Client>,
    sessions: Vec<String>,
    args: &HistoryArgs,
) -> Result<(Vec<Value>, usize)> {
    validate_batch_history_flags(sessions.len(), args)?;
    let packed = args.wants_packed_read();
    let turn_limit = args.limit.unwrap_or(DEFAULT_TURN_LIMIT);
    let args_arc = Arc::new(args.clone());

    let rows: Vec<Value> = stream::iter(sessions)
        .map(|query| {
            let client = Arc::clone(&client);
            let args = Arc::clone(&args_arc);
            async move {
                let res = match expand_session_key(&query) {
                    Ok(expanded) => match resolve_id(&client, &expanded).await {
                        Ok(id) => {
                            let req_res = if packed {
                                match build_request(&id, &args) {
                                    Ok(params) => {
                                        client.request(method::MUX_HISTORY_READ, params).await
                                    }
                                    Err(e) => Err(e),
                                }
                            } else {
                                client
                                    .request(
                                        method::MUX_HISTORY,
                                        json!({"sessionId": id, "limit": turn_limit}),
                                    )
                                    .await
                            };
                            req_res.map(|v| (id, v)).map_err(|e| e.to_string())
                        }
                        Err(e) => Err(e.to_string()),
                    },
                    Err(e) => Err(e.to_string()),
                };
                history_batch_item(&query, res)
            }
        })
        .buffered(BATCH_CONCURRENCY)
        .collect()
        .await;

    let failed = rows.iter().filter(|r| r.get("ok").and_then(Value::as_bool) != Some(true)).count();
    Ok((rows, failed))
}

/// Dispatch `acpmux history` / `acpmux session history`: single-session preserves exact existing
/// output; multiple sessions (or stdin `-`) fetch concurrently in order with per-session error
/// isolation.
pub async fn run(client: Arc<Client>, args: HistoryArgs, json_out: bool) -> Result<()> {
    let sessions = crate::cli::run::batch_read::expand_session_targets(&args.sessions)?;
    if sessions.len() == 1 {
        let single = sessions.first().map(String::as_str).unwrap_or_default();
        if !args.wants_packed_read() {
            let limit = args.limit.unwrap_or(DEFAULT_TURN_LIMIT);
            return orchestrate::history(client, single, limit, json_out).await;
        }
        let id = resolve_id(&client, &expand_session_key(single)?).await?;
        let params = build_request(&id, &args)?;
        let answer = client.request(method::MUX_HISTORY_READ, params).await?;
        if json_out {
            print_json(&answer);
        } else {
            println!("{}", format_text_for(single, &args, &answer));
        }
        return Ok(());
    }

    let packed = args.wants_packed_read();
    let (rows, failed) = run_batch_rows(client, sessions, &args).await?;
    if json_out {
        let envelope = batch_json_envelope(rows, failed);
        print_json(&envelope);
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
            if let Some(history) = row.get("history") {
                if packed {
                    println!("{}", format_text_for(name, &args, history));
                } else {
                    println!("{}", format_turn_summary_text(history));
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
#[path = "history_read_tests.rs"]
mod tests;
