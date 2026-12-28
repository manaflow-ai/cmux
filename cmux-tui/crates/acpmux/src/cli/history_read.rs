//! `acpmux history SESSION` (and `acpmux session history SESSION`): turn summaries by default
//! (`_acpmux/history`), or packed chat history inspection (`_acpmux/history/read`) when any
//! outline / digest / single-record / batch-filter flag is passed — full CLI parity with the
//! `acpmux` MCP `chat_history` tool.

use crate::cli::orchestrate::{self, expand_session_key};
use crate::cli::run::resolve_id;
use crate::client::Client;
use crate::output::print_json;
use crate::rpc::method;
use anyhow::{Result, bail};
use clap::Args;
use serde_json::{Map, Value, json};
use std::sync::Arc;

/// Default number of turn summaries when running bare `acpmux history SESSION`.
const DEFAULT_TURN_LIMIT: usize = 20;

/// Arguments for `acpmux history` and `acpmux session history`.
#[derive(Args, Debug, Default, Clone)]
pub struct HistoryArgs {
    /// Session name, id, or host/name.
    pub session: String,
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
    let older = answer.get("olderTurns").and_then(Value::as_u64).unwrap_or(0);
    if older > 0
        && let Some(first_range) = answer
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

/// Format CLI continuation flags for `_acpmux/history/read` pagination fields.
pub fn format_text(args: &HistoryArgs, answer: &Value) -> String {
    let mut out = answer.get("text").and_then(Value::as_str).unwrap_or_default().to_owned();
    let session = shell_quote(&args.session);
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

/// Dispatch `acpmux history` / `acpmux session history`: bare invocations run turn summaries
/// (`_acpmux/history`); any packed-history flag runs `_acpmux/history/read`.
pub async fn run(client: Arc<Client>, args: HistoryArgs, json_out: bool) -> Result<()> {
    if !args.wants_packed_read() {
        let limit = args.limit.unwrap_or(DEFAULT_TURN_LIMIT);
        return orchestrate::history(client, &args.session, limit, json_out).await;
    }
    let id = resolve_id(&client, &expand_session_key(&args.session)?).await?;
    let params = build_request(&id, &args)?;
    let answer = client.request(method::MUX_HISTORY_READ, params).await?;
    if json_out {
        print_json(&answer);
    } else {
        println!("{}", format_text(&args, &answer));
    }
    Ok(())
}

#[cfg(all(test, acpmux_tests_cli))]
mod tests {
    use super::*;
    use crate::cli::command::{Cli, Command};
    use clap::Parser;

    #[test]
    fn bare_history_keeps_turn_summary_mode() {
        let cli = Cli::try_parse_from(["acpmux", "history", "chat-1"]).unwrap();
        let Some(Command::History(args)) = cli.command else { panic!("expected History") };
        assert_eq!(args.session, "chat-1");
        assert_eq!(args.limit, None);
        assert!(!args.wants_packed_read());
    }

    #[test]
    fn session_history_accepts_packed_batch_flags() {
        let cli = Cli::try_parse_from([
            "acpmux",
            "session",
            "history",
            "chat-1",
            "--from-seq",
            "10",
            "--to-seq",
            "50",
            "--kind",
            "user_message,turn_end",
            "--contains",
            "greptile",
            "-n",
            "25",
            "--fresh",
        ])
        .unwrap();
        let Some(Command::Session(crate::cli::command_session::SessionCmd::History(args))) =
            cli.command
        else {
            panic!("expected Session(History)")
        };
        assert!(args.wants_packed_read());
        let req = build_request("sid-1", &args).unwrap();
        assert_eq!(
            req,
            json!({
                "sessionId": "sid-1",
                "fromSeq": 10,
                "toSeq": 50,
                "kinds": ["user_message", "turn_end"],
                "contains": "greptile",
                "limit": 25,
                "fresh": true,
            })
        );
    }

    #[test]
    fn around_seq_seqs_outline_and_single_record_requests() {
        let around = HistoryArgs {
            session: "s".into(),
            around_seq: Some(100),
            window: Some(5),
            ..Default::default()
        };
        assert_eq!(
            build_request("s", &around).unwrap(),
            json!({"sessionId": "s", "aroundSeq": 100, "window": 5})
        );

        let seqs =
            HistoryArgs { session: "s".into(), seqs: vec![10, 12, 15], ..Default::default() };
        assert_eq!(
            build_request("s", &seqs).unwrap(),
            json!({"sessionId": "s", "seqs": [10, 12, 15]})
        );

        let outline = HistoryArgs {
            session: "s".into(),
            outline: true,
            before: Some(40),
            compacted: true,
            ..Default::default()
        };
        assert_eq!(
            build_request("s", &outline).unwrap(),
            json!({"sessionId": "s", "before": 40, "compacted": true})
        );

        let single = HistoryArgs {
            session: "s".into(),
            seq: Some(42),
            offset: Some(1024),
            ..Default::default()
        };
        assert_eq!(
            build_request("s", &single).unwrap(),
            json!({"sessionId": "s", "seq": 42, "offset": 1024})
        );
    }

    #[test]
    fn rejects_invalid_flag_combinations() {
        let cases = [
            HistoryArgs { range: Some("s@1-2".into()), seq: Some(1), ..Default::default() },
            HistoryArgs { range: Some("s@1-2".into()), from_seq: Some(1), ..Default::default() },
            HistoryArgs { seq: Some(7), kinds: vec!["user_message".into()], ..Default::default() },
            HistoryArgs { outline: true, from_seq: Some(1), ..Default::default() },
            HistoryArgs { offset: Some(10), ..Default::default() },
            HistoryArgs { around_seq: Some(10), from_seq: Some(1), ..Default::default() },
            HistoryArgs { seqs: vec![1], to_seq: Some(5), ..Default::default() },
            HistoryArgs { window: Some(5), ..Default::default() },
            HistoryArgs { from_seq: Some(20), to_seq: Some(10), ..Default::default() },
            HistoryArgs { seq: Some(0), ..Default::default() },
            HistoryArgs { seqs: vec![0, 2], ..Default::default() },
            HistoryArgs { from_seq: Some(1), limit: Some(0), ..Default::default() },
            HistoryArgs { from_seq: Some(1), limit: Some(201), ..Default::default() },
            HistoryArgs { kinds: vec!["  ".into()], ..Default::default() },
        ];
        for bad in cases {
            assert!(build_request("s", &bad).is_err(), "expected error for {bad:?}");
        }
    }

    #[test]
    fn formats_cli_continuation_hints_with_shell_safe_quoting() {
        let args = HistoryArgs { session: "chat-1".into(), ..Default::default() };
        let paged = format_text(
            &args,
            &json!({
                "text": "rec 1",
                "nextParams": {
                    "fromSeq": 42,
                    "toSeq": 90,
                    "kinds": ["user_message"],
                    "contains": "$HOME `id` two words\nline2",
                    "limit": 20
                }
            }),
        );
        assert!(
            paged.contains(
                "acpmux history chat-1 --from-seq 42 --to-seq 90 --kind user_message --contains '$HOME `id` two words\nline2' --limit 20"
            ),
            "{paged}"
        );

        let spaced = HistoryArgs {
            session: "my chat '1'".into(),
            contains: Some("$VAR".into()),
            limit: Some(15),
            ..Default::default()
        };
        let simple = format_text(&spaced, &json!({"text": "rec 1", "nextFromSeq": 55}));
        assert!(
            simple.contains(
                "acpmux history 'my chat '\\''1'\\''' --from-seq 55 --contains '$VAR' --limit 15"
            ),
            "{simple}"
        );

        let chunked = format_text(
            &args,
            &json!({"text": "part1", "seq": 7, "bytes": 90000, "nextOffset": 65536}),
        );
        assert!(chunked.contains("acpmux history chat-1 --seq 7 --offset 65536"), "{chunked}");
    }

    #[test]
    fn formats_outline_continuation_preserving_compacted_and_limit() {
        let args = HistoryArgs {
            session: "my chat".into(),
            outline: true,
            compacted: true,
            limit: Some(30),
            ..Default::default()
        };
        let answer = json!({
            "mode": "outline",
            "turns": [{"range": "s@120-140", "at": 1, "records": 5, "ask": "hello"}],
            "totalTurns": 50,
            "olderTurns": 20,
            "text": "# 1 of 50 turns\ns@120-140\t1\t5\thello\n# 20 older turns: ask again with before=120\n"
        });
        let rendered = format_text(&args, &answer);
        assert!(
            rendered
                .contains("acpmux history 'my chat' --outline --before 120 --compacted --limit 30"),
            "{rendered}"
        );
    }
}
