//! `cmux link project sync-status`: per chat, how much of its projected folders the machine could
//! serve with this Mac gone (`projection.sync_status`, `cmux_projection::sync_status`). Leo,
//! 2026-11-29: "we have like... currently no indication of how flushly sync'd at least your
//! selected files and folders per chat are in our thing."
//!
//!     cmux link project sync-status --socket S [--chat ID]... [--name N]... [--json]
//!     cmux link project sync-status --socket S [--chat ID]... [--name N]... --follow [--every-ms N]
//!
//! With no `--chat` or `--name`, every projection this Mac recorded. `--json` is the contract:
//! `{"ok": true, "schema", "chats": [{"chat", "status", "unknown"}]}`, `status` the chat's
//! `cmux.sync-status.v1` over the trees the machine answered (null when none did) and `unknown`
//! the projections it could not say (`{"name", "error_code", "error"}`: a daemon older than
//! `projection.sync_status`, or a folder not mounted there). Without `--json`, one line per chat.
//!
//! `--follow` is the move's bridging steps (Leo, 2026-12-01: "we ought to do that as the bridging
//! steps"): it asks every `--every-ms` (1000) and prints one line per chat whenever its answer
//! changed, `{"chat", "status", "unknown"}` as above, with `"unreachable": true` (and the last
//! status it read) while this Mac cannot reach the machine. It ends, exit 0, once every chat's
//! sync is done or the machine cannot say (the folder was brought back, or the daemon is older),
//! and after [`FOLLOW_FOR`] at the latest, so nothing waits on it forever. A machine it cannot
//! reach is asked again on the same beat, each ask bounded by [`FOLLOW_WAIT`].

use std::collections::BTreeMap;
use std::path::PathBuf;
use std::time::Duration;

use anyhow::{Context as _, bail};
use cmux_projection::sync_status::{Paused, SCHEMA, State, SyncStatus, TreeStatus};
use serde_json::{Value, json};

use super::bytes_text;
use super::project::chat_name;
use super::project_back::{all_records, dial_answer_within, field};

/// How long one folder's walk may take to answer (a metadata walk of a large tree).
const STATUS_WAIT: Duration = Duration::from_secs(120);
/// How long one ask of `--follow` may take: past it the machine counts as unreachable this beat.
const FOLLOW_WAIT: Duration = Duration::from_secs(10);
/// How long `--follow` goes on at most.
const FOLLOW_FOR: Duration = Duration::from_secs(6 * 60 * 60);
/// `--follow`'s beat unless `--every-ms` says another.
const FOLLOW_EVERY: Duration = Duration::from_millis(1000);

#[derive(Debug, Default, PartialEq, Eq)]
pub(crate) struct SyncArgs {
    pub socket: Option<PathBuf>,
    pub chats: Vec<String>,
    pub names: Vec<String>,
    pub json: bool,
    pub follow: bool,
    /// `--follow`'s beat (`--every-ms`); none is [`FOLLOW_EVERY`].
    pub every: Option<Duration>,
}

pub(crate) fn parse(args: &[String]) -> anyhow::Result<SyncArgs> {
    let mut parsed = SyncArgs::default();
    let mut words = args.iter();
    while let Some(word) = words.next() {
        match word.as_str() {
            "--socket" => parsed.socket = words.next().map(PathBuf::from),
            "--chat" => parsed.chats.push(words.next().cloned().context("--chat needs a chat id")?),
            "--name" => parsed.names.push(words.next().cloned().context("--name needs a name")?),
            "--json" => parsed.json = true,
            "--follow" => parsed.follow = true,
            "--every-ms" => {
                let beat = words.next().and_then(|beat| beat.parse::<u64>().ok());
                let beat =
                    beat.filter(|beat| *beat > 0).context("--every-ms needs milliseconds")?;
                parsed.every = Some(Duration::from_millis(beat));
            }
            other => bail!("{other}: {}", usage()),
        }
    }
    Ok(parsed)
}

pub(crate) fn usage() -> &'static str {
    "usage: cmux link project sync-status --socket S [--chat ID]... [--name N]... [--json | --follow [--every-ms N]]"
}

/// The chat a projection is for: its key when named [`chat_name`], else the name itself.
pub(crate) fn chat_of(name: &str) -> &str {
    name.strip_prefix("chat-").unwrap_or(name)
}

/// The projections to ask: those named, those of the chats named, or every one recorded.
pub(crate) fn names_to_ask(args: &SyncArgs, recorded: &[String]) -> Vec<String> {
    let mut names: Vec<String> = args.names.clone();
    names.extend(args.chats.iter().map(|chat| chat_name(chat)));
    if names.is_empty() {
        names = recorded.to_vec();
    }
    names.sort();
    names.dedup();
    names
}

/// One chat's trees and the projections it could not say.
#[derive(Default)]
pub(crate) struct Chat {
    pub trees: Vec<TreeStatus>,
    pub unknown: Vec<Value>,
    /// What each of its projections left on this Mac ([`super::project_left`]), by projection.
    pub left_behind: Vec<Value>,
}

/// A projection's answer: its tree, or why it has none.
pub(crate) fn tree_of(name: &str, answer: Result<Value, Value>) -> Result<Vec<TreeStatus>, Value> {
    match answer {
        Ok(answer) => serde_json::from_value::<SyncStatus>(field(&answer, "/data").clone())
            .map(|status| status.trees)
            .map_err(|error| {
                json!({"name": name, "error_code": "sync_status.unreadable", "error": error.to_string()})
            }),
        Err(answer) => {
            let code = field(&answer, "/error_code").clone();
            let unserved = code.is_null() || code.as_str() == Some("projection.unknown_op");
            let error = if unserved {
                Value::from("the machine does not serve projection.sync_status yet")
            } else {
                field(&answer, "/error").clone()
            };
            Err(json!({"name": name, "error_code": code, "error": error}))
        }
    }
}

/// The `--json` answer for `chats`.
pub(crate) fn chats_json(chats: &BTreeMap<String, Chat>) -> Value {
    let chats: Vec<Value> = chats
        .iter()
        .map(|(chat, found)| {
            let status = if found.trees.is_empty() {
                Value::Null
            } else {
                serde_json::to_value(SyncStatus::of(found.trees.clone())).unwrap_or(Value::Null)
            };
            json!({"chat": chat, "status": status, "unknown": found.unknown,
                   "left_behind": found.left_behind})
        })
        .collect();
    json!({"ok": true, "schema": SCHEMA, "chats": chats})
}

/// One line for a chat: its state, the working set, the full sync.
pub(crate) fn chat_line(chat: &str, found: &Chat) -> String {
    if found.trees.is_empty() {
        let why = found
            .unknown
            .first()
            .and_then(|unknown| unknown.get("error").and_then(Value::as_str))
            .unwrap_or("no projected folders");
        return format!("{chat}  unknown  ({why})");
    }
    let status = SyncStatus::of(found.trees.clone());
    let state = match status.state {
        State::Ready => "ready",
        State::Syncing => "syncing",
    };
    let ws = status.working_set;
    let full = &status.full;
    let mut line = format!(
        "{chat}  {state}  working set {}/{} files {}/{}  full {:.1}% {}/{}",
        ws.held_files,
        ws.files,
        bytes_text(ws.held_bytes),
        bytes_text(ws.bytes),
        full.percent_bytes,
        bytes_text(full.held_bytes),
        bytes_text(full.bytes),
    );
    if full.done {
        line.push_str(" done");
    } else if let Some(budget) = full.online_only_past_bytes {
        line.push_str(&format!(" online-only past {}", bytes_text(budget)));
    } else {
        if full.rate_bytes_per_s > 0 {
            line.push_str(&format!(" {}/s", bytes_text(full.rate_bytes_per_s)));
        }
        if let Some(eta) = full.eta_s {
            line.push_str(&format!(" eta {}", eta_text(eta)));
        }
        match full.paused {
            Some(Paused::Away) => line.push_str(" paused (Mac away)"),
            Some(Paused::Stopped) => line.push_str(" paused"),
            None => {}
        }
    }
    if status.rebuildable_bytes > 0 {
        line.push_str(&format!("  rebuildable {} skipped", bytes_text(status.rebuildable_bytes)));
    }
    if !found.unknown.is_empty() {
        line.push_str(&format!("  ({} folder(s) unknown)", found.unknown.len()));
    }
    let left = super::project_left::total(&found.left_behind);
    if left > 0 {
        line.push_str(&format!("  {left} left on this Mac (--json names them)"));
    }
    line
}

/// `seconds` as "45s", "12m", "3h 5m".
pub(crate) fn eta_text(seconds: u64) -> String {
    match seconds {
        0..60 => format!("{seconds}s"),
        60..3600 => format!("{}m", seconds.div_ceil(60)),
        _ => format!("{}h {}m", seconds / 3600, (seconds % 3600) / 60),
    }
}

/// Asks the machine at `socket` for each of `names`, each ask waiting at most `wait`: the chats
/// it answered for, or the first dial that failed (the machine is unreachable).
fn ask_all(
    socket: &std::path::Path,
    names: &[String],
    wait: Duration,
) -> anyhow::Result<BTreeMap<String, Chat>> {
    let mut chats: BTreeMap<String, Chat> = BTreeMap::new();
    for name in names {
        let line = json!({"cmd": cmux_tui_core::projection::SYNC_STATUS, "name": name});
        let answer = dial_answer_within(socket, &line, wait)?;
        let chat = chats.entry(chat_of(name).to_owned()).or_default();
        let left = super::project_left::kept(name);
        if !left.is_null() {
            chat.left_behind.push(json!({"name": name, "left": left}));
        }
        match tree_of(name, answer) {
            Ok(trees) => chat.trees.extend(trees),
            Err(unknown) => chat.unknown.push(unknown),
        }
    }
    Ok(chats)
}

/// One chat's `--follow` line: its status and what it could not say, as `--json` has them.
pub(crate) fn follow_line(chat: &str, found: &Chat) -> Value {
    let status = if found.trees.is_empty() {
        Value::Null
    } else {
        serde_json::to_value(SyncStatus::of(found.trees.clone())).unwrap_or(Value::Null)
    };
    json!({"chat": chat, "status": status, "unknown": found.unknown})
}

/// Whether a `--follow` line is a chat's last: its sync is done, or the machine cannot say.
pub(crate) fn follow_ended(line: &Value) -> bool {
    line.get("status").is_none_or(Value::is_null)
        || line.pointer("/status/full/done").and_then(Value::as_bool) == Some(true)
}

/// What `--follow` remembers between beats: each chat's last line, and what it printed last.
#[derive(Default)]
pub(crate) struct Followed {
    last: BTreeMap<String, Value>,
    printed: BTreeMap<String, String>,
}

impl Followed {
    /// The lines to print after one beat (`asked`: the machine's answers, or none when it could
    /// not be reached), and whether the follow is over. A chat's line is printed when it differs
    /// from the last one printed for it; an unreachable beat repeats each chat's last status with
    /// `"unreachable": true`, once per episode.
    pub(crate) fn beat(
        &mut self,
        chats: &[String],
        asked: Option<&BTreeMap<String, Chat>>,
    ) -> (Vec<String>, bool) {
        let mut lines = Vec::new();
        let mut ended = asked.is_some();
        for chat in chats {
            let line = match asked {
                Some(answered) => follow_line(chat, answered.get(chat).unwrap_or(&Chat::default())),
                None => {
                    let mut line = self.last.get(chat).cloned().unwrap_or_else(
                        || json!({"chat": chat, "status": Value::Null, "unknown": []}),
                    );
                    if let Some(fields) = line.as_object_mut() {
                        fields.insert("unreachable".into(), Value::Bool(true));
                    }
                    line
                }
            };
            if asked.is_some() {
                ended &= follow_ended(&line);
                self.last.insert(chat.clone(), line.clone());
            }
            let text = line.to_string();
            if self.printed.get(chat) != Some(&text) {
                self.printed.insert(chat.clone(), text.clone());
                lines.push(text);
            }
        }
        (lines, ended)
    }
}

/// `--follow` (module docs).
fn follow(socket: &std::path::Path, names: &[String], every: Duration) -> anyhow::Result<Value> {
    use std::io::Write as _;
    let mut chats: Vec<String> = names.iter().map(|name| chat_of(name).to_owned()).collect();
    chats.sort();
    chats.dedup();
    let started = std::time::Instant::now();
    let mut followed = Followed::default();
    loop {
        let asked = ask_all(socket, names, FOLLOW_WAIT).ok();
        let (lines, ended) = followed.beat(&chats, asked.as_ref());
        let mut out = std::io::stdout().lock();
        for line in lines {
            // A reader that went away ends the follow: nobody is left to tell.
            if writeln!(out, "{line}").is_err() {
                return Ok(Value::Null);
            }
        }
        if out.flush().is_err() || ended || started.elapsed() >= FOLLOW_FOR {
            return Ok(Value::Null);
        }
        drop(out);
        std::thread::sleep(every);
    }
}

/// `sync-status` (module docs). Prints its plain lines itself (answering null); `--json` answers
/// the contract for the caller to print.
pub(crate) fn command(args: &[String]) -> anyhow::Result<Value> {
    let args = parse(args)?;
    let socket = args.socket.as_deref().context("--socket is required")?;
    let recorded: Vec<String> = all_records().into_iter().map(|record| record.name).collect();
    let names = names_to_ask(&args, &recorded);
    if args.follow {
        if args.json {
            bail!("--follow prints its own lines: leave --json out");
        }
        return follow(socket, &names, args.every.unwrap_or(FOLLOW_EVERY));
    }
    let chats = ask_all(socket, &names, STATUS_WAIT)?;
    if args.json {
        return Ok(chats_json(&chats));
    }
    if chats.is_empty() {
        println!("no projected folders");
    }
    for (chat, found) in &chats {
        println!("{}", chat_line(chat, found));
    }
    Ok(Value::Null)
}

#[cfg(test)]
#[path = "project_sync_tests.rs"]
mod tests;
