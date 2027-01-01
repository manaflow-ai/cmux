//! `acpmux chats list|search|open|roots` (also `cmux chats …`): the device-wide
//! chat index (ALL-CHATS-ON-DEVICE C7) from the command line.
//!
//! - `list`: one page of `_acpmux/chats`, newest first. Titles and folders
//!   are user data: they go to stdout only, never to a log.
//! - `search WORDS…`: `_acpmux/chats_search`, the chats whose prompts or
//!   answers hold every word, each with the newest such message's snippet.
//! - `roots`: `_acpmux/chat_roots`, with the refused roots and their reasons.
//! - `import-preview FOLDER`: `_acpmux/chat_import_preview`, what importing the
//!   folder's recent chats would bring: how each resumes, what it leaves out,
//!   and which are already imported. Nothing is imported or changed.
//! - `warm [--chat ID]`: `_acpmux/chats_warm`, every log segment Compress Long Chats
//!   (`agents.chats.coldSegments`) compressed, back to a plain file, checked byte for byte.
//!   Exit 1 when one stays compressed (each is named with why; nothing is removed).
//! - `open KEY [--cwd DIR]`: `_acpmux/chat_open`. An `adopt` plan creates the
//!   daemon session (`session/new` with the plan's params) and attaches to
//!   it. A `terminal` or `readOnly` plan is printed: `cmux chats open`
//!   (the cmux binary) opens it in a new tab through [`resolve_blocking`].
//!   A plan that needs a folder fails with exit 2 and the reason; the home
//!   folder is never a fallback.

use crate::block_on::BlockOnErased as _;
use std::collections::BTreeMap;
use std::path::{Path, PathBuf};

use anyhow::Result;
use clap::Subcommand;
use serde_json::{Value, json};

use crate::client::Client;
use crate::errors::{AppError, Code};
use crate::output::print_json;
use crate::rpc::method;
use cmux_json::JsonSet as _;

#[derive(Subcommand, Debug, PartialEq, Eq)]
pub enum ChatsCmd {
    /// Chats on this device from every harness, newest first.
    #[command(alias = "ls")]
    List {
        /// Only this harness: claude-code, codex, opencode, pi, gemini, cursor-agent, amp.
        #[arg(long)]
        harness: Option<String>,
        /// Only chats in this folder or a folder inside it.
        #[arg(long)]
        folder: Option<String>,
        /// Only chats of this account (a subrouter account home, for example).
        #[arg(long)]
        account: Option<String>,
        /// Text in the title or the folder.
        #[arg(long, short)]
        query: Option<String>,
        /// The most chats to print.
        #[arg(long, short = 'n', default_value_t = 50)]
        limit: usize,
    },
    /// Chats whose prompts or answers hold every word, newest first, each with a snippet.
    Search {
        /// The words, in any case and order, within one prompt or one answer.
        #[arg(required = true)]
        words: Vec<String>,
        /// Only this harness: claude-code, codex, opencode, pi, gemini, cursor-agent, amp.
        #[arg(long)]
        harness: Option<String>,
        /// Only chats in this folder or a folder inside it.
        #[arg(long)]
        folder: Option<String>,
        /// The most chats to print.
        #[arg(long, short = 'n', default_value_t = 20)]
        limit: usize,
    },
    /// Open a chat again: KEY is `<harness>:<session id>` from `chats list`.
    Open {
        key: String,
        /// The folder to open in when the chat's own folder is gone or unknown.
        #[arg(long)]
        cwd: Option<PathBuf>,
        /// FROM=TO: where another machine's folder is here, for a chat moved
        /// from it (`--cwd-map /home/leo=/Users/leoli`). Repeatable.
        #[arg(long = "cwd-map", value_name = "FROM=TO")]
        cwd_map: Vec<String>,
    },
    /// Export one or more chats, or every chat on this device, as one portable JSON bundle.
    Export {
        /// `<harness>:<session id>` keys from `chats list`; repeat for a selection.
        #[arg(value_name = "KEY")]
        keys: Vec<String>,
        /// Export every chat on this device, including live acpmux sessions.
        #[arg(long)]
        all: bool,
        /// Write the result to this file instead of stdout.
        #[arg(short, long)]
        output: Option<PathBuf>,
    },
    /// The folders the index reads, and the folders it refuses with the reason.
    Roots,
    /// What importing FOLDER's recent chats would bring; imports nothing.
    ImportPreview {
        /// The project folder (absolute) the chats were recorded in.
        folder: PathBuf,
        /// The most chats to preview.
        #[arg(long, short = 'n', default_value_t = 50)]
        limit: usize,
    },
    /// Bring back every part of a chat that Compress Long Chats compressed, as plain files.
    /// Turn the setting off first.
    Warm {
        /// Only this chat (its acpmux session id); every chat when left out.
        #[arg(long)]
        chat: Option<String>,
    },
}

/// What opening a chat comes to, after the daemon planned it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum OpenOutcome {
    /// The chat runs in this daemon session now (an adopted Claude/Codex chat).
    Session { session_id: String },
    /// Run `argv` with `env` added, in `cwd`.
    Terminal { argv: Vec<String>, env: BTreeMap<String, String>, cwd: PathBuf },
    /// No resume path: show this transcript file.
    ReadOnly { path: PathBuf },
}

/// A `_acpmux/chat_open` plan before any daemon call: an adopt plan still
/// needs its `session/new`.
#[derive(Debug, Clone, PartialEq)]
pub enum Planned {
    Adopt { session_new: Value },
    Ready(OpenOutcome),
}

/// The `_acpmux/chats` params of `list`.
pub fn list_params(
    harness: Option<&str>,
    folder: Option<&str>,
    account: Option<&str>,
    query: Option<&str>,
    limit: usize,
) -> Value {
    let mut params = json!({ "limit": limit.max(1) });
    for (key, value) in
        [("harness", harness), ("folder", folder), ("account", account), ("query", query)]
    {
        if let Some(value) = value.filter(|value| !value.is_empty()) {
            params[key] = json!(value);
        }
    }
    params
}

/// The `_acpmux/chat_open` params; `cwd` must be an absolute folder.
pub fn open_params(key: &str, cwd: Option<&Path>) -> Result<Value, AppError> {
    if crate::chats::parse_key(key).is_none() {
        return Err(AppError::usage(format!(
            "{key:?} is not a chat key; use `<harness>:<session id>` from `chats list`"
        )));
    }
    let mut params = json!({ "key": key });
    if let Some(cwd) = cwd {
        if !cwd.is_absolute() {
            return Err(AppError::usage(format!("--cwd {} must be absolute", cwd.display())));
        }
        params.set("cwd", json!(cwd));
    }
    Ok(params)
}

/// Reads a `_acpmux/chat_open` plan. A plan without a folder is a usage
/// error with the daemon's reason: the person passes `--cwd`.
pub fn read_plan(plan: &Value) -> Result<Planned, AppError> {
    let text = |value: &Value| value.as_str().map(str::to_owned);
    if let Some(reason) = plan.pointer("/needsFolder/reason").and_then(text) {
        return Err(AppError::new(
            Code::Usage,
            "needs_folder",
            format!("{reason}; pass --cwd DIR to open it in another folder"),
        ));
    }
    let cwd = plan.get("cwd").and_then(text).map(PathBuf::from);
    let bad = |what: &str| AppError::new(Code::Runtime, "bad_plan", format!("open plan: {what}"));
    match plan.get("kind").and_then(Value::as_str) {
        Some("adopt") => {
            let session_new = plan.get("sessionNew").filter(|v| v.is_object());
            Ok(Planned::Adopt {
                session_new: session_new.ok_or_else(|| bad("no sessionNew"))?.clone(),
            })
        }
        Some("terminal") => {
            let argv: Vec<String> = plan
                .pointer("/terminal/argv")
                .and_then(Value::as_array)
                .map(|argv| argv.iter().filter_map(text).collect())
                .unwrap_or_default();
            if argv.is_empty() {
                return Err(bad("empty argv"));
            }
            let env: BTreeMap<String, String> = plan
                .pointer("/terminal/env")
                .and_then(Value::as_object)
                .map(|env| env.iter().filter_map(|(k, v)| Some((k.clone(), text(v)?))).collect())
                .unwrap_or_default();
            let cwd = cwd.filter(|cwd| cwd.is_absolute()).ok_or_else(|| bad("no folder"))?;
            Ok(Planned::Ready(OpenOutcome::Terminal { argv, env, cwd }))
        }
        Some("readOnly") => {
            let path = plan.pointer("/readOnly/path").and_then(text).map(PathBuf::from);
            Ok(Planned::Ready(OpenOutcome::ReadOnly { path: path.ok_or_else(|| bad("no path"))? }))
        }
        other => Err(bad(&format!("unknown kind {other:?}"))),
    }
}

/// Plans `key` and, for an adopt plan, creates its daemon session.
/// `cwd_map` (`FROM=TO`) goes with the adopt as `cwdMap`.
pub async fn resolve(
    client: &Client,
    key: &str,
    cwd: Option<&Path>,
    cwd_map: &[String],
) -> Result<OpenOutcome> {
    let plan = client.request("_acpmux/chat_open", open_params(key, cwd)?).await?;
    match read_plan(&plan)? {
        Planned::Ready(outcome) => Ok(outcome),
        Planned::Adopt { mut session_new } => {
            if !cwd_map.is_empty()
                && let Some(adopt) = session_new.pointer_mut("/_meta/acpmux/adopt")
            {
                adopt["cwdMap"] = json!(cwd_map);
            }
            let created = client.request(method::SESSION_NEW, session_new).await?;
            let session_id = created
                .get("sessionId")
                .and_then(Value::as_str)
                .filter(|id| !id.is_empty())
                .ok_or_else(|| anyhow::anyhow!("session/new returned no sessionId"))?;
            Ok(OpenOutcome::Session { session_id: session_id.to_owned() })
        }
    }
}

/// [`resolve`] for a caller without a runtime (the cmux binary's
/// `cmux chats open`). `home` is the acpmux home of a tagged build.
pub fn resolve_blocking(
    key: &str,
    cwd: Option<&Path>,
    home: Option<PathBuf>,
) -> Result<OpenOutcome> {
    if let Some(home) = home {
        crate::config::set_home_override(home);
    }
    tokio::runtime::Builder::new_current_thread().enable_all().build()?.block_on_erased(async {
        let client = crate::daemon::connect(true).await?;
        resolve(&client, key, cwd, &[]).await
    })
}

pub(crate) async fn run(cmd: ChatsCmd, json_out: bool) -> Result<()> {
    let client = crate::daemon::connect(true).await?;
    match cmd {
        ChatsCmd::List { harness, folder, account, query, limit } => {
            let params = list_params(
                harness.as_deref(),
                folder.as_deref(),
                account.as_deref(),
                query.as_deref(),
                limit,
            );
            let page = ready_page(&client, "_acpmux/chats", params).await?;
            if json_out {
                print_json(&page);
            } else {
                print!("{}", list_text(&page, now_ms()));
            }
            Ok(())
        }
        ChatsCmd::Search { words, harness, folder, limit } => {
            let mut params = list_params(harness.as_deref(), folder.as_deref(), None, None, limit);
            params.set("query", json!(words.join(" ")));
            let found = search_all(&client, params, limit).await?;
            if json_out {
                print_json(&found);
            } else {
                print!("{}", search_text(&found));
            }
            Ok(())
        }
        ChatsCmd::Roots => {
            let view = client.request("_acpmux/chat_roots", json!({})).await?;
            if json_out {
                print_json(&view);
            } else {
                print!("{}", roots_text(&view));
            }
            Ok(())
        }
        ChatsCmd::ImportPreview { folder, limit } => {
            let folder = std::path::absolute(&folder).unwrap_or(folder);
            let params = json!({"project": folder, "limit": limit});
            let preview = client.request("_acpmux/chat_import_preview", params).await?;
            if json_out {
                print_json(&preview);
            } else {
                print!("{}", import_preview_text(&preview));
            }
            Ok(())
        }
        ChatsCmd::Warm { chat } => {
            let params = match chat {
                Some(chat) => json!({ "chat": chat }),
                None => json!({}),
            };
            let warmed = client.request("_acpmux/chats_warm", params).await?;
            if json_out {
                print_json(&warmed);
            } else {
                print!("{}", warm_text(&warmed));
            }
            // A chat skipped (busy, or compressed whole) stays compressed too (#43562 review F3).
            let stays = |key: &str| {
                warmed.get(key).and_then(Value::as_array).is_some_and(|l| !l.is_empty())
            };
            if stays("left") || stays("skipped") {
                return Err(AppError::new(
                    Code::Runtime,
                    "warm_left_compressed",
                    "some chat history stays compressed (listed above); nothing was removed",
                )
                .into());
            }
            Ok(())
        }
        ChatsCmd::Open { key, cwd, cwd_map } => {
            let outcome = resolve(&client, &key, cwd.as_deref(), &cwd_map).await?;
            match outcome {
                OpenOutcome::Session { session_id } if !json_out => {
                    crate::tui_entry::run(client, Some(session_id)).await
                }
                outcome => {
                    if json_out {
                        print_json(&outcome_value(&outcome));
                    } else {
                        print!("{}", outcome_text(&outcome));
                    }
                    Ok(())
                }
            }
        }
        ChatsCmd::Export { keys, all, output } => {
            if !all && keys.is_empty() {
                return Err(AppError::usage("provide at least one KEY or --all").into());
            }
            let params = json!({"keys": keys, "all": all});
            let result = client.request("_acpmux/chat_export", params).await?;
            let text = result.get("content").and_then(Value::as_str).unwrap_or("{}").to_owned();
            if let Some(path) = output {
                std::fs::write(&path, text)?;
                if json_out {
                    print_json(&json!({"path": path, "chatCount": result.get("chatCount")}));
                } else {
                    println!("{}", path.display());
                }
            } else if json_out {
                print_json(&result);
            } else {
                print!("{text}");
            }
            Ok(())
        }
    }
}

/// `chats warm`'s reply as lines: what came back, then each part left compressed and each chat
/// skipped, with why.
pub fn warm_text(warmed: &Value) -> String {
    let n = |key: &str| warmed.get(key).and_then(Value::as_u64).unwrap_or(0);
    let mut out = if n("segments") == 0 {
        "No compressed chat history to bring back.\n".to_owned()
    } else {
        format!(
            "Brought back {} compressed parts of {} chats ({:.1} MB on disk now, {:.1} MB before).\n",
            n("segments"),
            n("chats"),
            n("rawBytes") as f64 / 1_048_576.0,
            n("compressedBytes") as f64 / 1_048_576.0,
        )
    };
    let text = |v: &Value, key: &str| v.get(key).and_then(Value::as_str).unwrap_or("").to_owned();
    for left in warmed.get("left").and_then(Value::as_array).into_iter().flatten() {
        let segment = left.get("segment").and_then(Value::as_u64);
        let at = segment.map(|s| format!(" part {s:06}")).unwrap_or_default();
        out.push_str(&format!(
            "Stays compressed: chat {}{at}: {}\n",
            text(left, "chat"),
            text(left, "error")
        ));
    }
    for skipped in warmed.get("skipped").and_then(Value::as_array).into_iter().flatten() {
        out.push_str(&format!(
            "Skipped chat {}: {}\n",
            text(skipped, "chat"),
            text(skipped, "reason")
        ));
    }
    out
}

fn now_ms() -> i64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map_or(0, |d| i64::try_from(d.as_millis()).unwrap_or(i64::MAX))
}

/// How long `chats list` and `chats search` wait for the chat index to finish its scan.
const INDEX_WAIT: std::time::Duration = std::time::Duration::from_secs(30);

/// The answer to `m` once the chat index finished scanning (`ready`), asked again while it
/// scans, up to [`INDEX_WAIT`]; past it, the last (partial) answer. A person never runs the
/// command again just because the daemon had only now started.
async fn ready_page(client: &Client, m: &str, params: Value) -> Result<Value> {
    use cmux_tui_util::retry::{Attempt, Patience};
    let answer = Patience::new("the chat index to finish scanning", INDEX_WAIT)
        .spaced(std::time::Duration::from_millis(200), std::time::Duration::from_secs(2))
        .run_async(
            || Err(anyhow::anyhow!("{m}: the chat index did not answer in time")),
            move || {
                let params = params.clone();
                async move {
                    let page =
                        client.request(m, params).await.map_err(|e| Attempt::Fail(Err(e)))?;
                    if scanning(&page) { Err(Attempt::Retry(Ok(page))) } else { Ok(page) }
                }
            },
        )
        .await;
    match answer {
        Ok(page) | Err(Ok(page)) => Ok(page),
        Err(Err(e)) => Err(e),
    }
}

/// Whether `page` came from a chat index still scanning (and chats are on).
fn scanning(page: &Value) -> bool {
    page.get("ready").and_then(Value::as_bool) == Some(false)
        && page.get("enabled").and_then(Value::as_bool) != Some(false)
}

/// The `list` table: key, harness, age, title, folder; one chat per line.
pub fn list_text(page: &Value, now_ms: i64) -> String {
    let chats = page.get("chats").and_then(Value::as_array).cloned().unwrap_or_default();
    let mut out = String::new();
    if page.get("enabled").and_then(Value::as_bool) == Some(false) {
        out.push_str("chats are turned off (agents.chats.enabled)\n");
        return out;
    }
    if page.get("ready").and_then(Value::as_bool) == Some(false) {
        out.push_str("the chat index is still scanning: chats it has not reached are not listed\n");
    }
    if chats.is_empty() {
        out.push_str("no chats\n");
        return out;
    }
    let field = |chat: &Value, key: &str| {
        chat.get(key).and_then(Value::as_str).map(one_line).unwrap_or_default()
    };
    let rows: Vec<[String; 5]> = chats
        .iter()
        .map(|chat| {
            let updated = chat.get("updatedMs").and_then(Value::as_i64).unwrap_or(0);
            let title = field(chat, "title");
            [
                field(chat, "key"),
                field(chat, "harness"),
                age(now_ms.saturating_sub(updated)),
                if title.is_empty() { "(untitled)".to_owned() } else { title },
                field(chat, "cwd"),
            ]
        })
        .collect();
    let width = |i: usize| rows.iter().map(|row| row[i].chars().count()).max().unwrap_or(0);
    let (w0, w1, w2) = (width(0), width(1), width(2));
    for [key, harness, age, title, cwd] in rows {
        let line = format!("{key:<w0$}  {harness:<w1$}  {age:>w2$}  {title}  {cwd}");
        out.push_str(line.trim_end());
        out.push('\n');
    }
    if page.get("nextCursor").and_then(Value::as_str).is_some() {
        out.push_str(&format!("(more: {} shown; raise --limit)\n", chats.len()));
    }
    out
}

/// `_acpmux/chats_search` page after page (each answer is bounded in time), until `limit` chats
/// are found or every chat was searched: one answer with every page's hits.
async fn search_all(client: &Client, mut params: Value, limit: usize) -> Result<Value> {
    let limit = limit.max(1);
    let mut hits: Vec<Value> = Vec::new();
    let (mut unreadable, mut scanned) = (0_u64, 0_u64);
    loop {
        params.set("limit", json!(limit.saturating_sub(hits.len())));
        let mut page = ready_page(client, "_acpmux/chats_search", params.clone()).await?;
        let next = page.get("nextCursor").and_then(Value::as_str).map(str::to_owned);
        if let Some(Value::Array(found)) = page.get_mut("hits").map(Value::take) {
            hits.extend(found);
        }
        unreadable =
            unreadable.saturating_add(page.get("unreadable").and_then(Value::as_u64).unwrap_or(0));
        scanned = scanned.saturating_add(page.get("scanned").and_then(Value::as_u64).unwrap_or(0));
        let done = page.get("ready").and_then(Value::as_bool) != Some(true)
            || page.get("enabled").and_then(Value::as_bool) == Some(false);
        match next {
            Some(cursor) if !done && hits.len() < limit => {
                params.set("cursor", json!(cursor));
            }
            next => {
                page.set("hits", Value::Array(hits));
                page.set("unreadable", json!(unreadable));
                page.set("scanned", json!(scanned));
                page.set("nextCursor", json!(next));
                page.set("partial", json!(false));
                return Ok(page);
            }
        }
    }
}

/// The `search` text: each chat's key and title, then its newest matching message's snippet.
pub fn search_text(found: &Value) -> String {
    let mut out = String::new();
    if found.get("enabled").and_then(Value::as_bool) == Some(false) {
        out.push_str("chats are turned off (agents.chats.enabled)\n");
        return out;
    }
    if found.get("ready").and_then(Value::as_bool) == Some(false) {
        out.push_str("the chat index is still scanning: no chat was searched yet\n");
        return out;
    }
    let hits = found.get("hits").and_then(Value::as_array).cloned().unwrap_or_default();
    let text = |v: &Value, ptr: &str| v.pointer(ptr).and_then(Value::as_str).map(one_line);
    for hit in &hits {
        let title = text(hit, "/chat/title").filter(|t| !t.is_empty());
        out.push_str(&format!(
            "{}  {}\n    {}: {}\n",
            text(hit, "/chat/key").unwrap_or_default(),
            title.unwrap_or_else(|| "(untitled)".to_owned()),
            text(hit, "/role").unwrap_or_default(),
            text(hit, "/snippet").unwrap_or_default(),
        ));
    }
    if hits.is_empty() {
        out.push_str("no chat says that\n");
    }
    let unreadable = found.get("unreadable").and_then(Value::as_u64).unwrap_or(0);
    if unreadable > 0 {
        out.push_str(&format!("({unreadable} chats could not be read)\n"));
    }
    if found.get("nextCursor").and_then(Value::as_str).is_some() {
        out.push_str(&format!("(the first {} found; raise --limit for more)\n", hits.len()));
    }
    out
}

/// Control characters (a title with a newline or an escape) become spaces,
/// so a title never moves the cursor or breaks the table.
fn one_line(text: &str) -> String {
    text.chars().map(|c| if c.is_control() { ' ' } else { c }).collect()
}

fn age(ms: i64) -> String {
    let s = ms.max(0) / 1000;
    match s {
        0..60 => format!("{s}s"),
        60..3600 => format!("{}m", s / 60),
        3600..86_400 => format!("{}h", s / 3600),
        _ => format!("{}d", s / 86_400),
    }
}

/// The `roots` text: each root with its harness and source, then the refused ones.
pub fn roots_text(view: &Value) -> String {
    let mut out = String::new();
    let list = |key: &str| view.get(key).and_then(Value::as_array).cloned().unwrap_or_default();
    let field = |v: &Value, key: &str| v.get(key).and_then(Value::as_str).unwrap_or("").to_owned();
    if view.pointer("/settings/enabled").and_then(Value::as_bool) == Some(false) {
        out.push_str("chats are turned off (agents.chats.enabled)\n");
    }
    for root in list("roots") {
        let accounts: Vec<String> = root
            .get("accounts")
            .and_then(Value::as_array)
            .map(|a| a.iter().filter_map(Value::as_str).map(str::to_owned).collect())
            .unwrap_or_default();
        let accounts = if accounts.is_empty() {
            String::new()
        } else {
            format!("  ({})", accounts.join(", "))
        };
        out.push_str(&format!(
            "{}  {}  [{}]{accounts}\n",
            field(&root, "harness"),
            field(&root, "path"),
            field(&root, "source")
        ));
    }
    let refused: Vec<Value> = list("refused").into_iter().chain(list("settingsRefused")).collect();
    if !refused.is_empty() {
        out.push_str("refused:\n");
        for root in refused {
            out.push_str(&format!("  {}: {}\n", field(&root, "path"), field(&root, "reason")));
        }
    }
    for error in list("watchErrors") {
        out.push_str(&format!("watch error: {}\n", error.as_str().unwrap_or("")));
    }
    out
}

fn outcome_value(outcome: &OpenOutcome) -> Value {
    match outcome {
        OpenOutcome::Session { session_id } => json!({"kind": "session", "sessionId": session_id}),
        OpenOutcome::Terminal { argv, env, cwd } => {
            json!({"kind": "terminal", "argv": argv, "env": env, "cwd": cwd})
        }
        OpenOutcome::ReadOnly { path } => json!({"kind": "readOnly", "path": path}),
    }
}

fn outcome_text(outcome: &OpenOutcome) -> String {
    match outcome {
        OpenOutcome::Session { session_id } => format!("session {session_id}\n"),
        OpenOutcome::Terminal { argv, env, cwd } => {
            let mut out = format!("folder: {}\n", cwd.display());
            for (key, value) in env {
                out.push_str(&format!("env: {key}={value}\n"));
            }
            out.push_str(&format!("run: {}\n", argv.join(" ")));
            out.push_str("(`cmux chats open` opens it in a new tab)\n");
            out
        }
        OpenOutcome::ReadOnly { path } => {
            format!("read-only transcript: {}\n(no harness can resume this chat)\n", path.display())
        }
    }
}

/// `chats import-preview`'s text: a summary line, then a row per chat with how it resumes,
/// its state and each omission's reason on its own indented line.
pub(crate) fn import_preview_text(preview: &Value) -> String {
    let text = |v: &Value, k: &str| v.get(k).and_then(Value::as_str).unwrap_or("").to_owned();
    let n =
        |k: &str| preview.pointer(&format!("/summary/{k}")).and_then(Value::as_u64).unwrap_or(0);
    let mut out = String::new();
    if preview.get("enabled").and_then(Value::as_bool) == Some(false) {
        return "the chat index is off\n".to_owned();
    }
    out.push_str(&format!(
        "{} chats on {}: {} ready, {} already imported, {} need attention ({} resume natively, {} in a terminal, {} read only)\n",
        n("chats"),
        text(preview, "host"),
        n("ready"),
        n("alreadyImported"),
        n("needsAttention"),
        n("native"),
        n("terminal"),
        n("readOnly"),
    ));
    for row in preview.get("rows").and_then(Value::as_array).into_iter().flatten() {
        let source = row.get("source").cloned().unwrap_or(Value::Null);
        let title = row.get("title").and_then(Value::as_str).unwrap_or("(untitled)");
        out.push_str(&format!(
            "{}  {}  {}  {}  {}\n",
            text(row, "state"),
            text(row, "resume"),
            text(&source, "harness"),
            text(row, "key"),
            title,
        ));
        for omission in row.get("omissions").and_then(Value::as_array).into_iter().flatten() {
            out.push_str(&format!(
                "    {}: {}\n",
                text(omission, "code"),
                text(omission, "detail")
            ));
        }
    }
    out
}

#[cfg(all(test, acpmux_tests_cli))]
#[path = "chats_tests.rs"]
mod tests;
