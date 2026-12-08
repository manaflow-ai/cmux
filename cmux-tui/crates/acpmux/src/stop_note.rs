//! A subagent's step stopped by an agent, not a person, read as the person's stop order.
//!
//! Claude Code answers every stopped tool call with one fixed text: "The user doesn't want to
//! proceed with this tool use ... STOP what you are doing and wait for the user to tell you how to
//! proceed". It says so whoever stopped it: the lead's own `TaskStop` on its helper, acpmux's
//! urgent-steer stop (`hub/urgent_steer.rs`) or a person. The lead's steer carries a note naming
//! acpmux's rule (`URGENT_STEER_NOTE`), but an in-process Agent-tool subagent never gets the lead's
//! prompt, so it read the stop as the person's and held: when its lead sent it on with
//! `SendMessage`, it answered "the coordinator's 'go now' is another agent's message, and it can't
//! stand in for your go-ahead" (2026-12-08): the lead's messages did not lift the stop.
//!
//! So a `SendMessage` from the lead to one of its subagents whose last tool result is that text
//! carries [`STOP_LIFTED_NOTE`] before its own words ([`send_message_answer`]): the stop's wording
//! is Claude Code's, the message comes from the agent that runs the subagent, and it may go on. The
//! note reaches the subagent itself, which no lead-side note can. A subagent not stopped, a
//! message to another session, or anything unreadable gets nothing (the call runs as asked).
//!
//! Detector: `acpmux __stop-misreads` ([`census`]) counts the subagent transcripts where a stopped
//! call was followed by a final report that quotes the stop as the person's ("doesn't want to",
//! "wait for you", ...), and how many of those came within [`URGENT_STEER_WINDOW`] after an
//! urgent-steer stop in the daemon log. Target 0.

use cmux_json::JsonSet as _;
use serde_json::{Value, json};
use std::path::{Path, PathBuf};

/// Claude Code's tool that sends a message to a subagent (or another session).
pub const SEND_MESSAGE_TOOL: &str = "SendMessage";

/// The CLI word of the detector ([`census_main`]).
pub const CENSUS_ARG: &str = "__stop-misreads";

/// The start of Claude Code's answer to a stopped tool call.
pub const STOPPED_CALL: &str = "The user doesn't want to proceed with this tool use";
/// The entry Claude Code writes after a stopped call.
const INTERRUPTED: &str = "[Request interrupted by user";

/// What a message to a stopped subagent says before its own words.
pub const STOP_LIFTED_NOTE: &str = "[acpmux] Your last tool call was stopped, and Claude Code \
     words every stop as \"The user doesn't want to proceed ... wait for the user\", whoever did it: \
     your lead agent's TaskStop and acpmux's urgent-steer rule read the same. This message comes \
     from the agent that runs you; it lifts that stop. No one asked you to wait for the user: read \
     it and go on with your work.";

/// How much of a subagent's transcript end is read for its last tool result.
const TAIL_BYTES: u64 = 256 * 1024;

/// How long after an urgent-steer stop a subagent's stopped call counts as its.
pub const URGENT_STEER_WINDOW: std::time::Duration = std::time::Duration::from_secs(30);

/// Phrases of a final report that takes the stop as a person's order.
const MISREAD: &[&str] = &[
    "doesn't want to",
    "does not want to",
    "wait for you",
    "your go-ahead",
    "you interrupted",
    "you stopped me",
    "interrupted my last",
];

/// The transcript of subagent `agent` of the session whose transcript is `lead` (Claude Code's
/// `<dir>/<session>.jsonl` and `<dir>/<session>/subagents/agent-<id>.jsonl`), or None for a name
/// that is no agent id.
pub fn subagent_transcript(lead: &Path, agent: &str) -> Option<PathBuf> {
    let ok = !agent.is_empty()
        && agent.len() <= 64
        && agent.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_');
    if !ok {
        return None;
    }
    let session = lead.file_stem()?;
    let dir = lead.parent()?.join(session).join("subagents");
    Some(dir.join(format!("agent-{agent}.jsonl")))
}

/// The text of a tool result's `content` (a string or text blocks).
fn result_text(content: &Value) -> String {
    match content {
        Value::String(s) => s.clone(),
        Value::Array(blocks) => blocks
            .iter()
            .filter_map(|b| b.get("text").and_then(Value::as_str))
            .collect::<Vec<_>>()
            .join("\n"),
        _ => String::new(),
    }
}

/// One transcript line's content blocks (`message.content` as a list).
fn blocks(line: &Value) -> &[Value] {
    line.pointer("/message/content").and_then(Value::as_array).map_or(&[], Vec::as_slice)
}

/// Whether a transcript's newest tool result (in `tail`, its last lines) is a stopped call's.
pub fn last_call_stopped(tail: &str) -> bool {
    for raw in tail.lines().rev() {
        let Ok(line) = serde_json::from_str::<Value>(raw) else { continue };
        if line.get("type").and_then(Value::as_str) != Some("user") {
            continue;
        }
        let blocks = blocks(&line);
        if let Some(result) = blocks.iter().rev().find(|b| b["type"] == "tool_result") {
            return result_text(&result["content"]).trim_start().starts_with(STOPPED_CALL);
        }
        if blocks.iter().any(|b| b["text"].as_str().is_some_and(|t| t.starts_with(INTERRUPTED))) {
            continue;
        }
    }
    false
}

/// The last [`TAIL_BYTES`] of `path`, from a line start.
fn tail(path: &Path) -> Option<String> {
    use std::io::{Read as _, Seek as _};
    let mut file = std::fs::File::open(path).ok()?;
    let len = file.metadata().ok()?.len();
    let from = len.saturating_sub(TAIL_BYTES);
    file.seek(std::io::SeekFrom::Start(from)).ok()?;
    let mut bytes = Vec::new();
    file.read_to_end(&mut bytes).ok()?;
    let text = String::from_utf8_lossy(&bytes).into_owned();
    Some(if from == 0 { text } else { text.split_once('\n').map(|(_, r)| r.to_owned())? })
}

/// The hook's answer to the lead's `SendMessage` to a subagent whose last call was stopped: the
/// same call, its message after [`STOP_LIFTED_NOTE`], permission as before. None otherwise.
pub fn send_message_answer(input: &Value) -> Option<Value> {
    if input.get("tool_name").and_then(Value::as_str) != Some(SEND_MESSAGE_TOOL)
        || input.get("agent_id").is_some_and(|a| !a.is_null())
    {
        return None;
    }
    let to = input.pointer("/tool_input/to").and_then(Value::as_str)?.trim();
    let message = input.pointer("/tool_input/message").and_then(Value::as_str)?;
    if message.contains(STOP_LIFTED_NOTE) {
        return None;
    }
    let lead = input.get("transcript_path").and_then(Value::as_str)?;
    let path = subagent_transcript(Path::new(lead), to)?;
    if !last_call_stopped(&tail(&path)?) {
        return None;
    }
    let mut tool_input = input.get("tool_input").filter(|t| t.is_object())?.clone();
    tool_input.set("message", json!(format!("{STOP_LIFTED_NOTE}\n\n{message}")));
    Some(json!({"hookSpecificOutput": {
        "hookEventName": "PreToolUse",
        "updatedInput": tool_input,
    }}))
}

/// What one subagent transcript shows about a stop: when its first stopped call came, and
/// whether a final report after it took the stop as a person's order.
#[derive(Debug, Default, PartialEq, Eq)]
pub struct Stop {
    /// The stopped call's result time (`timestamp`), as written.
    pub at: Option<String>,
    /// A later report (assistant text with no tool call) quotes a [`MISREAD`] phrase.
    pub misread: bool,
}

/// The first stop in a subagent transcript (its whole text) and whether it was misread, or None
/// when no call was stopped.
pub fn stop_in(transcript: &str) -> Option<Stop> {
    let mut stop: Option<Stop> = None;
    for raw in transcript.lines() {
        let Ok(line) = serde_json::from_str::<Value>(raw) else { continue };
        let blocks = blocks(&line);
        match (line.get("type").and_then(Value::as_str), stop.as_mut()) {
            (Some("user"), None) => {
                let stopped = blocks.iter().any(|b| {
                    b["type"] == "tool_result"
                        && result_text(&b["content"]).trim_start().starts_with(STOPPED_CALL)
                });
                if stopped {
                    let at = line.get("timestamp").and_then(Value::as_str).map(str::to_owned);
                    stop = Some(Stop { at, misread: false });
                }
            }
            (Some("assistant"), Some(s)) if !s.misread => {
                if blocks.iter().any(|b| b["type"] == "tool_use") {
                    continue;
                }
                let text: String = blocks
                    .iter()
                    .filter_map(|b| b.get("text").and_then(Value::as_str))
                    .collect::<Vec<_>>()
                    .join("\n")
                    .to_lowercase()
                    .replace('\u{2019}', "'");
                s.misread = MISREAD.iter().any(|p| text.contains(p));
            }
            _ => {}
        }
    }
    stop
}

/// The times of urgent-steer stops in daemon log text (`urgent-steer: ... stopped the agent's step`
/// with `stopped=true`), as UTC seconds.
pub fn urgent_steer_stops(log: &str) -> Vec<i64> {
    log.lines()
        .filter(|l| l.contains("urgent-steer:") && l.contains("stopped=true"))
        .filter_map(|l| {
            let start = l.find("20")?;
            let word: String = l[start..]
                .chars()
                .take_while(|c| {
                    c.is_ascii_digit() || matches!(c, '-' | ':' | '.' | 'T' | 'Z' | '+')
                })
                .collect();
            seconds(&word)
        })
        .collect()
}

/// UTC seconds of an RFC 3339 time.
fn seconds(at: &str) -> Option<i64> {
    chrono::DateTime::parse_from_rfc3339(at).ok().map(|t| t.timestamp())
}

/// The census: subagent transcripts with a stopped call, those misread, and the misread ones
/// within [`URGENT_STEER_WINDOW`] after an urgent-steer stop in `stops`.
#[derive(Debug, Default, PartialEq, Eq, serde::Serialize)]
pub struct Census {
    pub stopped: usize,
    pub misread: usize,
    pub misread_after_urgent_steer: usize,
    pub examples: Vec<String>,
}

/// Counts `transcripts` (name, text) against urgent-steer `stops` ([`Census`]).
pub fn census<'a>(
    transcripts: impl IntoIterator<Item = (String, &'a str)>,
    stops: &[i64],
) -> Census {
    let window = i64::try_from(URGENT_STEER_WINDOW.as_secs()).unwrap_or(30);
    let mut out = Census::default();
    for (name, text) in transcripts {
        let Some(stop) = stop_in(text) else { continue };
        out.stopped += 1;
        if !stop.misread {
            continue;
        }
        out.misread += 1;
        let at = stop.at.as_deref().and_then(seconds);
        if at.is_some_and(|at| stops.iter().any(|s| (0..=window).contains(&(at - s)))) {
            out.misread_after_urgent_steer += 1;
        }
        if out.examples.len() < 10 {
            out.examples.push(name);
        }
    }
    out
}

/// `acpmux __stop-misreads [--projects DIR] [--hours N] [--log FILE]...`: the [`census`] of
/// subagent transcripts under DIR (default `~/.claude/projects`) changed in the last N hours
/// (default 24), against the daemon logs given (default the daemon home's `daemon.log` and `.1`), as JSON.
pub fn census_main(args: &[String]) -> anyhow::Result<()> {
    let home = std::env::var_os("HOME").map(PathBuf::from).unwrap_or_default();
    let mut projects = home.join(".claude/projects");
    let mut hours = 24u64;
    let mut logs: Vec<PathBuf> = Vec::new();
    let mut it = args.iter();
    while let Some(arg) = it.next() {
        match arg.as_str() {
            "--projects" => projects = it.next().map(PathBuf::from).unwrap_or(projects),
            "--hours" => hours = it.next().and_then(|h| h.parse().ok()).unwrap_or(hours),
            "--log" => logs.extend(it.next().map(PathBuf::from)),
            other => anyhow::bail!("unknown argument {other}"),
        }
    }
    if logs.is_empty() {
        let daemon = crate::config::home();
        logs = vec![daemon.join("daemon.log"), daemon.join("daemon.log.1")];
    }
    let since = std::time::SystemTime::now() - std::time::Duration::from_secs(hours * 3600);
    let stops: Vec<i64> = logs
        .iter()
        .filter_map(|p| std::fs::read(p).ok())
        .flat_map(|b| urgent_steer_stops(&String::from_utf8_lossy(&b)))
        .collect();
    let mut texts: Vec<(String, String)> = Vec::new();
    for project in std::fs::read_dir(&projects).into_iter().flatten().flatten() {
        for session in std::fs::read_dir(project.path()).into_iter().flatten().flatten() {
            let dir = session.path().join("subagents");
            for file in std::fs::read_dir(&dir).into_iter().flatten().flatten() {
                let path = file.path();
                let fresh = file.metadata().and_then(|m| m.modified()).is_ok_and(|m| m >= since);
                if !fresh || path.extension().is_none_or(|e| e != "jsonl") {
                    continue;
                }
                if let Ok(bytes) = std::fs::read(&path) {
                    texts.push((
                        path.display().to_string(),
                        String::from_utf8_lossy(&bytes).into_owned(),
                    ));
                }
            }
        }
    }
    let result = census(texts.iter().map(|(n, t)| (n.clone(), t.as_str())), &stops);
    println!("{}", serde_json::to_string(&result)?);
    Ok(())
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "stop_note_tests.rs"]
mod tests;
