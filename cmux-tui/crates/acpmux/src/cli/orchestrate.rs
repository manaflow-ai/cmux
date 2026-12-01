//! Orchestration commands: wait, ensure, exec, tag, rules, history,
//! compare, skill, schema, tail cursors. Everything here is meant to be
//! called by another agent or a script, so output is stable and errors
//! carry exit codes (see errors.rs).

use crate::cli::errors::{AppError, Code};
use crate::cli::output::*;
use crate::cli::run::resolve_id;
use crate::client::Client;
use crate::rpc::{Message, method};
use crate::transcript::Transcript;
use anyhow::{Result, anyhow};
use cmux_json::JsonSet as _;
use serde_json::{Value, json};
use std::io::Write;
use std::sync::Arc;

pub(crate) const SKILL: &str = include_str!("../../skills/agents/SKILL.md");
mod presets;
#[cfg(all(test, acpmux_tests_cli))]
mod wait_tests;
pub(crate) use presets::{defaults, preset};

/// The guide text: the skill file without its frontmatter.
pub(crate) fn guide() -> &'static str {
    SKILL
        .strip_prefix("---\n")
        .and_then(|rest| rest.find("\n---\n").map(|i| &rest[i + 5..]))
        .unwrap_or(SKILL)
        .trim_start()
}

/// `@` or `current` names the caller's own session (ACPMUX_SESSION_ID).
pub(crate) fn expand_session_key(key: &str) -> Result<String> {
    if key == "@" || key == "current" || key == "--current" {
        return std::env::var("ACPMUX_SESSION_ID").map_err(|_| AppError::new(Code::NoSession, "no_current_session", "no current session: ACPMUX_SESSION_ID is not set (are you running inside an acpmux session?)").into());
    }
    Ok(key.to_owned())
}

/// Send an OSC 9 (Ghostty, iTerm2, WezTerm) or OSC 99 (kitty) desktop
/// notification through the terminal, tmux passthrough included.
pub(crate) fn terminal_notify(title: &str, body: &str) {
    let clean = |s: &str| s.chars().filter(|c| !c.is_control()).collect::<String>();
    let (title, body) = (clean(title), clean(body));
    let kitty = std::env::var("KITTY_WINDOW_ID").is_ok()
        || std::env::var("TERM").map(|t| t.contains("kitty")).unwrap_or(false);
    let seq = if kitty {
        format!("\x1b]99;i=1:d=0;{title}\x1b\\\x1b]99;i=1:p=body;{body}\x1b\\")
    } else {
        format!("\x1b]9;{title}: {body}\x1b\\")
    };
    let seq = if std::env::var("TMUX").is_ok() {
        format!("\x1bPtmux;{}\x1b\\", seq.replace('\x1b', "\x1b\x1b"))
    } else {
        seq
    };
    let mut out = std::io::stderr();
    let _ = out.write_all(seq.as_bytes());
    let _ = out.flush();
}

/// `acpmux wait`'s default bound (Leo, 2026-11-25 ~04:15Z: "can't ci sometimes go indefinitely? or is
/// there a timeout where it can always check again at some point"): an hour, as `pr-wait`'s.
pub(crate) const WAIT_BOUND_S: u64 = 3600;

pub(crate) struct WaitOpts {
    pub sessions: Vec<String>,
    pub until: Vec<String>,
    pub all: bool,
    pub timeout: Option<u64>,
    pub print: bool,
    pub notify: bool,
    pub matcher: Option<Matcher>,
}

pub(crate) enum Matcher {
    Text(String),
    Regex(regex::Regex),
}

fn remaining_timeout(started: tokio::time::Instant, timeout: Option<u64>) -> Option<u64> {
    timeout.map(|seconds| seconds.saturating_sub(started.elapsed().as_secs()))
}

async fn resolve_id_after_update(
    client: &mut Arc<Client>,
    key: &str,
    budget: Option<std::time::Duration>,
) -> Result<String> {
    match resolve_id(client, key).await {
        Ok(id) => Ok(id),
        Err(error) if daemon_closed_error(&error) => {
            *client = match budget {
                Some(budget) => reconnect_after_update_with_budget(budget).await?,
                None => reconnect_after_update().await?,
            };
            resolve_id(client, key).await
        }
        Err(error) => Err(error),
    }
}

impl Matcher {
    fn hit(&self, text: &str) -> Option<String> {
        match self {
            Matcher::Text(t) => text.lines().find(|l| l.contains(t.as_str())).map(str::to_owned),
            Matcher::Regex(r) => text.lines().find(|l| r.is_match(l)).map(str::to_owned),
        }
    }
}

/// What the agent produced (replies, tool output, thoughts), for --match.
/// Your own prompts are left out so a wait cannot match its own words.
fn transcript_text(t: &Transcript) -> String {
    t.items
        .iter()
        .filter(|i| !matches!(i, crate::transcript::Item::User { .. }))
        .map(crate::transcript::item_text)
        .collect::<Vec<_>>()
        .join("\n")
}

/// `acpmux wait`: server-side state wait, or a client-side text match.
pub(crate) async fn wait(client: Arc<Client>, opts: WaitOpts, json_out: bool) -> Result<()> {
    // One deadline includes name resolution, every reconnect and reply reads.
    // A phase must never reset the caller's timeout after spending it upstream.
    let mut timeout_context = "deadline exceeded while resolving session names";
    match opts.timeout {
        Some(seconds) => tokio::time::timeout(
            std::time::Duration::from_secs(seconds),
            wait_inner(client, opts, json_out, &mut timeout_context),
        )
        .await
        .map_err(|_| AppError::timeout(timeout_context))?,
        None => wait_inner(client, opts, json_out, &mut timeout_context).await,
    }
}

async fn wait_inner(
    client: Arc<Client>,
    opts: WaitOpts,
    json_out: bool,
    timeout_context: &mut &'static str,
) -> Result<()> {
    let mut client = client;
    let started = tokio::time::Instant::now();
    // Resolve names first so a typo is exit 4, not a silent no-op.
    let mut ids: Vec<(String, String)> = Vec::new();
    for key in &opts.sessions {
        let key = expand_session_key(key)?;
        let id = resolve_id_after_update(
            &mut client,
            &key,
            opts.timeout.map(std::time::Duration::from_secs),
        )
        .await?;
        ids.push((key, id));
    }
    if let Some(matcher) = &opts.matcher {
        if ids.is_empty() {
            return Err(
                AppError::usage("--match and --regex need at least one session name").into()
            );
        }
        *timeout_context = "deadline exceeded while waiting for matching text";
        return wait_match_after_update(
            client,
            &ids,
            matcher,
            opts.timeout,
            opts.all,
            opts.notify,
            json_out,
        )
        .await;
    }
    *timeout_context = "deadline exceeded while waiting for the requested session state";
    let params = json!({
        "sessions": ids.iter().map(|(_, id)| id.clone()).collect::<Vec<_>>(),
        "until": opts.until,
        "all": opts.all,
        "timeoutMs": remaining_timeout(started, opts.timeout).map(|s| s * 1000),
    });
    let v = match client.request(method::MUX_WAIT, params.clone()).await {
        Ok(value) => value,
        Err(error) if crate::cli::output::daemon_closed_error(&error) => {
            let budget = opts.timeout.map(|s| {
                std::time::Duration::from_secs(s.saturating_sub(started.elapsed().as_secs()))
            });
            client = match budget {
                Some(budget) => reconnect_after_update_with_budget(budget).await?,
                None => reconnect_after_update().await?,
            };
            let params = json!({
                "sessions": ids.iter().map(|(_, id)| id.clone()).collect::<Vec<_>>(),
                "until": opts.until,
                "all": opts.all,
                "timeoutMs": remaining_timeout(started, opts.timeout).map(|s| s * 1000),
            });
            client.request(method::MUX_WAIT, params).await?
        }
        Err(error) => return Err(error),
    };
    let sessions = v.get("sessions").and_then(Value::as_array).cloned().unwrap_or_default();
    let resolved = v.get("resolved").and_then(Value::as_array).cloned().unwrap_or_default();
    let timed_out = v.get("timedOut").and_then(Value::as_bool).unwrap_or(false);
    if sessions.is_empty() {
        if json_out {
            print_json(&json!({"sessions": [], "resolved": []}));
        } else {
            println!("nothing is running");
        }
        return Ok(());
    }
    *timeout_context = "deadline exceeded while reading session replies";
    let shown: Vec<Value> = if opts.all || timed_out { sessions.clone() } else { resolved.clone() };
    let mut rows = Vec::new();
    let mut code = 0;
    for s in &shown {
        let id = s.get("sessionId").and_then(Value::as_str).unwrap_or("").to_owned();
        let name = s.get("name").and_then(Value::as_str).unwrap_or(&id).to_owned();
        let status = s.get("status").and_then(Value::as_str).unwrap_or("").to_owned();
        let pending = s.get("pendingPermissions").and_then(Value::as_u64).unwrap_or(0);
        let failed = failed_turn(s);
        // The last turn's own reply, empty when it said nothing, never the reply of the turn
        // before it. Only when its start is out of reach (no `lastTurn`, an older daemon, a
        // trimmed log) does an ended turn fall back to the chat's last reply; a failed one
        // then prints none.
        let own = match s.pointer("/lastTurn/turnId").and_then(Value::as_str) {
            Some(turn) if opts.print || json_out => {
                turn_reply(&client, &id, turn).await.ok().flatten()
            }
            _ => None,
        };
        let reply = match (opts.print || json_out, own, failed.is_some()) {
            (false, _, _) => String::new(),
            (true, Some(own), _) => own,
            (true, None, true) => String::new(),
            (true, None, false) => {
                last_replies(&client, &id, 1).await.unwrap_or_default().pop().unwrap_or_default()
            }
        };
        code = code.max(session_exit_code(s));
        let retry = s.get("retry").filter(|r| r.is_object());
        let row = json!({"name": name, "sessionId": id, "status": status, "pendingPermissions": pending, "waitingOn": s.get("waitingOn"), "waitingPrompt": s.get("waitingPrompt"), "unread": s.get("unread"), "matched": s.get("matched"), "reply": reply, "error": failed, "retry": retry});
        if opts.notify {
            terminal_notify("acpmux", &wait_notice(&name, &row));
        }
        rows.push(row);
    }
    if timed_out {
        code = 3;
    }
    if json_out {
        print_json(&json!({"sessions": rows, "timedOut": timed_out}));
    } else {
        for r in &rows {
            let g = |k: &str| r.get(k).and_then(Value::as_str).unwrap_or("").to_owned();
            println!("{:<24} {}", g("name"), wait_state(r));
            if opts.print {
                for line in failure_lines(r, crate::store::now_ms()) {
                    println!("{line}");
                }
            }
            if opts.print && !g("reply").is_empty() {
                println!("{}", g("reply"));
                println!();
            }
        }
        if timed_out {
            eprintln!(
                "acpmux: timeout: deadline exceeded while waiting for the requested session state"
            );
        }
    }
    if code != 0 {
        crate::cli::errors::exit_code(code);
    }
    Ok(())
}

/// The error of the session's last turn when that turn failed and no turn runs now: what
/// `wait` reports instead of a reply.
fn failed_turn(s: &Value) -> Option<String> {
    let last = &s["lastTurn"];
    // A turn held for capacity (`capacity`) failed too, and its retry waits.
    if !(last["status"] == "failed" || last["status"] == "capacity")
        || s.get("turn").is_some_and(|t| !t.is_null())
    {
        return None;
    }
    let text = ["errorText", "error", "detail"]
        .iter()
        .filter_map(|k| last[k].as_str())
        .map(str::trim)
        .find(|t| !t.is_empty())
        .unwrap_or("no error text");
    Some(text.to_owned())
}

/// What `wait --print` says of a failed turn: its error, then the automatic retry that waits
/// (what it waits out and when its next attempt runs) and how to retry now, or that none waits.
fn failure_lines(r: &Value, now: u64) -> Vec<String> {
    let Some(error) = r["error"].as_str() else {
        return Vec::new();
    };
    let name = r["name"].as_str().unwrap_or_default();
    let retry_now = format!("`acpmux retry {}`", crate::harness_health::channel::quote(name));
    let mut lines = vec![format!("error: {error}")];
    let retry = &r["retry"];
    if let (Some(attempt), Some(of), Some(next_at)) =
        (retry["attempt"].as_u64(), retry["of"].as_u64(), retry["nextAt"].as_u64())
    {
        let cause = match retry["reason"].as_str().unwrap_or_default() {
            "capacity" => "capacity: the provider or the gateway is full",
            "rate_limit" => "the account's rate limit (the chat holds every turn until its reset)",
            "transport" => "a dropped connection",
            "agent_exited" => "the agent process's exit",
            "context" => "a chat past its context window (it compacts first)",
            other => other,
        };
        lines.push(format!(
            "retry {attempt} of {of} waits out {cause}; the next attempt runs in {} ({retry_now} runs it now)",
            in_time(next_at.saturating_sub(now))
        ));
    } else {
        lines.push(format!("no automatic retry waits; {retry_now} sends the turn again"));
    }
    lines
}

/// `ms` from now, as `45s` or `4m05s`.
fn in_time(ms: u64) -> String {
    let secs = ms.div_ceil(1000);
    if secs < 60 { format!("{secs}s") } else { format!("{}m{:02}s", secs / 60, secs % 60) }
}

/// What a waited-on session's row says it is at: an agent's question reads as
/// a question (the summary's `waitingOn`, `hub/subsession_send.rs`), never as
/// a permission, though acpmux carries it as a permission request.
fn wait_state(r: &Value) -> String {
    let pending = r.get("pendingPermissions").and_then(Value::as_u64).unwrap_or(0);
    match (
        r.get("waitingOn").and_then(Value::as_str),
        r.get("waitingPrompt").and_then(Value::as_str),
    ) {
        (Some("question"), Some(prompt)) if !prompt.is_empty() => {
            format!("asks a question: {prompt}")
        }
        (Some("question"), _) => "asks a question".to_owned(),
        (Some("secret"), _) => "asks for a secret".to_owned(),
        (Some("elevation"), _) => "asks to run a command as root".to_owned(),
        (Some("mcp_connect"), _) => "asks to connect an MCP server".to_owned(),
        _ if pending > 0 => format!("waiting for permission ({pending})"),
        _ if r["error"].is_string() => {
            let status = r.get("status").and_then(Value::as_str).unwrap_or("");
            let retry = if r["retry"].is_object() { ", retry waits" } else { "" };
            format!("{status}: turn failed{retry}")
        }
        _ => r.get("status").and_then(Value::as_str).unwrap_or("").to_owned(),
    }
}

/// The `--notify` line for a waited-on session's row.
fn wait_notice(name: &str, r: &Value) -> String {
    let on = r.get("waitingOn").and_then(Value::as_str);
    if on == Some("question") {
        format!("{name} asks a question")
    } else if on == Some("secret") {
        format!("{name} asks for a secret")
    } else if on == Some("elevation") {
        format!("{name} asks to run a command as root")
    } else if on == Some("mcp_connect") {
        format!("{name} asks to connect an MCP server")
    } else if r.get("pendingPermissions").and_then(Value::as_u64).unwrap_or(0) > 0 {
        format!("{name} needs a permission")
    } else if r["error"].is_string() {
        format!("{name}'s turn failed")
    } else {
        format!("{name} finished")
    }
}

/// Exit code a waited-on session contributes: 2 while it waits for a
/// permission, 1 when its last turn failed and no newer turn runs, otherwise 0.
/// A failed `lastTurn` with a live `turn` is the turn before it (one a pause or
/// a daemon restart cut short, now retried), the same reading `failed_turn` makes,
/// so the exit code never says failed while the row prints no error.
fn session_exit_code(s: &Value) -> i32 {
    let turn_running = s.get("turn").is_some_and(|t| !t.is_null());
    if s.get("pendingPermissions").and_then(Value::as_u64).unwrap_or(0) > 0 {
        2
    } else if !turn_running
        && s.pointer("/lastTurn/status").and_then(Value::as_str) == Some("failed")
    {
        1
    } else {
        0
    }
}

/// Resolve when a session's transcript contains the text (with `all`,
/// when every session's does). Existing text matches at once; then live
/// updates are followed.
async fn wait_match_after_update(
    mut client: Arc<Client>,
    ids: &[(String, String)],
    matcher: &Matcher,
    timeout: Option<u64>,
    all: bool,
    notify: bool,
    json_out: bool,
) -> Result<()> {
    let started = tokio::time::Instant::now();
    let mut retried = false;
    loop {
        match wait_match_once(
            client.clone(),
            ids,
            matcher,
            remaining_timeout(started, timeout),
            all,
            notify,
            json_out,
        )
        .await
        {
            Ok(()) => return Ok(()),
            Err(error) if !retried && daemon_closed_error(&error) => {
                retried = true;
                let budget = timeout.map(|s| {
                    std::time::Duration::from_secs(s.saturating_sub(started.elapsed().as_secs()))
                });
                client = match budget {
                    Some(budget) => reconnect_after_update_with_budget(budget).await?,
                    None => reconnect_after_update().await?,
                };
            }
            Err(error) => return Err(error),
        }
    }
}

async fn wait_match_once(
    client: Arc<Client>,
    ids: &[(String, String)],
    matcher: &Matcher,
    timeout: Option<u64>,
    all: bool,
    notify: bool,
    json_out: bool,
) -> Result<()> {
    let mut notes =
        client.notifications().await.ok_or_else(|| anyhow!("notifications already taken"))?;
    let mut transcripts: Vec<(String, String, Transcript)> = Vec::new();
    for (name, id) in ids {
        // The whole history, oldest page first: a match can be old. The
        // first attach subscribes, so nothing written meanwhile is lost.
        let mut t = Transcript::default();
        let mut after = 0u64;
        loop {
            let page = json!({"sessionId": id, "afterSeq": after, "limit": 5000});
            let v = client.request(method::MUX_ATTACH, page).await?;
            let events = v.get("events").and_then(Value::as_array).cloned().unwrap_or_default();
            for e in &events {
                t.apply_event(e);
            }
            let last = events.last().and_then(|e| e.get("seq")).and_then(Value::as_u64);
            match last {
                Some(seq) if v.get("hasMore") == Some(&json!(true)) && seq > after => after = seq,
                _ => break,
            }
        }
        transcripts.push((name.clone(), id.clone(), t));
    }
    let need = if all { transcripts.len() } else { 1 };
    let mut matched = vec![false; transcripts.len()];
    let mut rows: Vec<Value> = Vec::new();
    let report = |name: &str, id: &str, line: &str| {
        if !json_out {
            println!("{name:<24} matched: {line}");
        }
        if notify {
            terminal_notify(
                "acpmux",
                &format!("{name}: {}", line.chars().take(80).collect::<String>()),
            );
        }
        json!({"name": name, "sessionId": id, "matched": ["text"], "line": line})
    };
    for (i, (name, id, t)) in transcripts.iter().enumerate() {
        if rows.len() >= need {
            break;
        }
        if let Some(line) = matcher.hit(&transcript_text(t)) {
            matched[i] = true;
            rows.push(report(name, id, &line));
        }
    }
    let deadline = timeout.map(|s| tokio::time::Instant::now() + std::time::Duration::from_secs(s));
    while rows.len() < need {
        let next = async { notes.recv().await };
        let m = match deadline {
            Some(d) => match tokio::time::timeout_at(d, next).await {
                Ok(m) => m,
                Err(_) => {
                    return Err(AppError::timeout(
                        "deadline exceeded while waiting for matching text",
                    )
                    .into());
                }
            },
            None => next.await,
        };
        let Some(Message::Notification { method: m, params }) = m else {
            return Err(client.closed("following the session events"));
        };
        if m == method::MUX_DISCONNECTED {
            return Err(client.closed("following the session events"));
        }
        let p = params.unwrap_or(Value::Null);
        let Ok(sid) = crate::cli::resolve::routed_id(&p) else { continue };
        let Some(i) = transcripts.iter().position(|(_, id, _)| *id == sid) else {
            continue;
        };
        if matched[i] {
            continue;
        }
        let (name, id, t) = &mut transcripts[i];
        match m.as_str() {
            method::SESSION_UPDATE => t.apply_update(&p),
            method::MUX_EVENT => t.apply_event(&p),
            _ => continue,
        }
        if let Some(line) = matcher.hit(&transcript_text(t)) {
            matched[i] = true;
            rows.push(report(name, id, &line));
        }
    }
    if json_out {
        print_json(&json!({"sessions": rows, "timedOut": false}));
    }
    Ok(())
}

/// `acpmux ensure NAME`: the session if it exists, else create it.
/// `HARNESS[/MODEL]` → (harness, model). The first slash splits; the model
/// keeps its own slashes (`opencode/zai/glm-5.1` → `opencode`, `zai/glm-5.1`).
///
/// A Claude Code or Codex model is read as the bundled catalog names it, and the rewrite is said
/// on stderr (`model fable-5.2 -> claude-fable-5-2`, `model_catalog.rs`); the daemon reads it
/// again against its own catalog, so a name only the fresher catalog knows still folds there.
pub(crate) fn split_target(spec: &str) -> (String, Option<String>) {
    let (harness, model) = split_target_raw(spec);
    let model = model.map(|m| match canonical_cli_model(&harness, &m) {
        Some(canonical) => {
            eprintln!("{}", canonical.line());
            canonical.model
        }
        None => m,
    });
    (harness, model)
}

/// `HARNESS[/MODEL]` as written.
pub(crate) fn split_target_raw(spec: &str) -> (String, Option<String>) {
    match spec.split_once('/') {
        Some((h, m)) if !m.is_empty() => (h.to_owned(), Some(m.to_owned())),
        Some((h, _)) => (h.to_owned(), None),
        None => (spec.to_owned(), None),
    }
}

/// `model` for the harness `harness` as the bundled catalog names it, when that is a rewrite.
/// An ambiguous name is left for the daemon to refuse with its choices.
pub(crate) fn canonical_cli_model(
    harness: &str,
    model: &str,
) -> Option<crate::model_catalog::Canonical> {
    let entry = crate::model_catalog::bundled_harness(harness)?;
    crate::model_catalog::canonical_model(&entry, model).ok().filter(|c| c.changed())
}

/// Parse repeatable creation tags once, before a session is made.
pub(crate) fn parse_tags(assignments: &[String]) -> Result<Value> {
    let mut tags = serde_json::Map::new();
    for a in assignments {
        let (key, value) = a
            .split_once('=')
            .ok_or_else(|| AppError::usage(format!("tag must be key=value, got {a:?}")))?;
        if key.is_empty() {
            return Err(AppError::usage(format!("tag key cannot be empty, got {a:?}")).into());
        }
        tags.insert(key.to_owned(), json!(value));
    }
    Ok(Value::Object(tags))
}

/// How many times `ensure` reconnects after the daemon closed its connection
/// during the lookup or the create.
const ENSURE_RECONNECTS: usize = 2;

pub(crate) async fn ensure(
    client: Arc<Client>,
    name: &str,
    target: Option<String>,
    preset: Option<String>,
    host: Option<String>,
    cwd: Option<std::path::PathBuf>,
    policy: Option<String>,
    effort: Option<String>,
    tags: Vec<String>,
    harness_from: Option<String>,
    full_record: bool,
    json_out: bool,
) -> Result<()> {
    let (agent, model) = match &target {
        Some(t) => {
            let (h, m) = split_target(t);
            (Some(h), m)
        }
        None => (None, None),
    };
    crate::session_name::validate(name).map_err(AppError::usage)?;
    if let (Some(h), Some(from)) = (&host, &harness_from) {
        return Err(AppError::usage(format!(
            "--harness-from copies a session on this machine only: run \
             `ssh {h} acpmux ensure {name} --harness-from {from}` there instead of --machine {h}"
        ))
        .into());
    }
    let tags = parse_tags(&tags)?;
    let full = match &host {
        Some(h) => format!("{h}/{name}"),
        None => name.to_owned(),
    };
    // A daemon restarted during the lookup or the create closes the connection
    // with no reply, and the create may already have happened: reconnect and
    // look for the session by its name again before making it, so a retry finds
    // that one and never makes a second (`new --reuse` does the same).
    let mut client = client;
    let mut reconnects = 0;
    let (v, created) = loop {
        let attempt = async {
            let existing = client.whole_list(method::MUX_SESSIONS, json!({})).await?;
            let found = existing.get("sessions").and_then(Value::as_array).and_then(|a| {
                a.iter()
                    .find(|s| s.get("name").and_then(Value::as_str) == Some(full.as_str()))
                    .cloned()
            });
            let attempt = match found {
                Some(s) => (s, false),
                None => {
                    if let Some(hint) = crate::session_name::naming_hint(name) {
                        eprintln!("{hint}");
                    }
                    let mut meta = json!({"name": name});
                    if let Some(a) = &agent {
                        meta["harness"] = json!(a);
                    }
                    if let Some(p) = &preset {
                        meta["preset"] = json!(p);
                    }
                    if let Some(p) = &policy {
                        meta["policy"] = json!(p);
                    }
                    if let Some(h) = &host {
                        meta["peer"] = json!(h);
                    }
                    if let Some(m) = &model {
                        meta["model"] = json!(m);
                    }
                    if let Some(e) = &effort {
                        meta["effort"] = json!(e);
                    }
                    if !tags.as_object().is_none_or(|m| m.is_empty()) {
                        meta["tags"] = tags.clone();
                    }
                    if let Some(p) = &harness_from {
                        meta.set(crate::hub::lineage::successor::HARNESS_FROM_FIELD, json!(p));
                    }
                    meta["argv"] = json!(crate::cli::entry::original_args());
                    let mut p = json!({"mcpServers": [], "_meta": {"acpmux": meta}});
                    let cwd = match (&host, cwd.clone()) {
                        (_, Some(c)) => Some(c),
                        (Some(_), None) => None,
                        (None, None) => {
                            Some(default_ensure_cwd(crate::cli::session_folder::implicit_cwd(
                                std::env::current_dir()?,
                                &crate::config::home(),
                            )?))
                        }
                    };
                    if let Some(c) = cwd {
                        p.set("cwd", json!(c));
                    }
                    let v = client.request(method::SESSION_NEW, p).await?;
                    crate::cli::run::launch::print_new_warnings(&v);
                    let id = v.get("sessionId").and_then(Value::as_str).unwrap_or("").to_owned();
                    (client.request(method::MUX_INFO, json!({"sessionId": id})).await?, true)
                }
            };
            Ok::<_, anyhow::Error>(attempt)
        }
        .await;
        match attempt {
            Err(error) if reconnects < ENSURE_RECONNECTS && daemon_closed_error(&error) => {
                reconnects += 1;
                client = reconnect_after_update().await?;
            }
            done => break done?,
        }
    };
    let id = v.get("sessionId").and_then(Value::as_str).unwrap_or("").to_owned();
    if json_out {
        let mut out = v.clone();
        out["created"] = json!(created);
        print_json(&crate::cli::output::session_record(out, full_record));
    } else {
        println!(
            "{} {name} ({})",
            if created { "created" } else { "found" },
            &id[..8.min(id.len())]
        );
    }
    Ok(())
}

/// The folder `ensure` starts a session in when none is named: the current
/// one, or the home folder when this user cannot read the current one (run from
/// `/root` through a root exec that switched user, the harness's start failed
/// as `spawn harness process …: Permission denied`). Said on stderr.
fn default_ensure_cwd(current: std::path::PathBuf) -> std::path::PathBuf {
    match unreadable_fallback(&current, dirs::home_dir()) {
        Some(home) => {
            eprintln!(
                "note: {} is not readable by this user; the session starts in {} (--cwd names another)",
                current.display(),
                home.display()
            );
            home
        }
        None => current,
    }
}

/// `home` when `current` cannot be listed and `home` can.
fn unreadable_fallback(
    current: &std::path::Path,
    home: Option<std::path::PathBuf>,
) -> Option<std::path::PathBuf> {
    let denied = matches!(std::fs::read_dir(current), Err(e) if e.kind() == std::io::ErrorKind::PermissionDenied);
    home.filter(|h| denied && std::fs::read_dir(h).is_ok())
}

#[cfg(all(test, acpmux_tests_cli, unix))]
mod ensure_cwd_tests {
    use super::*;
    use std::os::unix::fs::PermissionsExt;

    #[test]
    fn an_unreadable_current_folder_falls_back_to_home() {
        let root = std::env::temp_dir().join(format!("acpmux-ensure-cwd-{}", uuid::Uuid::now_v7()));
        let (shut, home) = (root.join("shut"), root.join("home"));
        std::fs::create_dir_all(&shut).unwrap();
        std::fs::create_dir_all(&home).unwrap();
        assert_eq!(unreadable_fallback(&shut, Some(home.clone())), None, "a readable folder stays");
        std::fs::set_permissions(&shut, std::fs::Permissions::from_mode(0o000)).unwrap();
        // root reads every folder: nothing to fall back from there.
        if std::fs::read_dir(&shut).is_err() {
            assert_eq!(unreadable_fallback(&shut, Some(home.clone())), Some(home.clone()));
            assert_eq!(unreadable_fallback(&shut, None), None);
        }
        std::fs::set_permissions(&shut, std::fs::Permissions::from_mode(0o700)).unwrap();
        let _ = std::fs::remove_dir_all(&root);
    }
}

/// `acpmux history NAME`.
pub(crate) async fn history(
    client: Arc<Client>,
    key: &str,
    limit: usize,
    json_out: bool,
) -> Result<()> {
    let id = resolve_id(&client, &expand_session_key(key)?).await?;
    let v = client.request(method::MUX_HISTORY, json!({"sessionId": id, "limit": limit})).await?;
    if json_out {
        print_json(&v);
        return Ok(());
    }
    let turns = v.get("turns").and_then(Value::as_array).cloned().unwrap_or_default();
    if turns.is_empty() {
        println!("no turns yet");
        return Ok(());
    }
    // Its peer did not answer: the turns this machine kept of the chat.
    if v.get("stale").and_then(Value::as_bool) == Some(true) {
        println!(
            "peer {} did not answer: turns from this machine's copy of the chat",
            v.get("peer").and_then(Value::as_str).unwrap_or("?")
        );
    }
    let secs = |t: &Value, k: &str| {
        t.get(k)
            .and_then(Value::as_u64)
            .map(|ms| format!("{:.1}s", ms as f64 / 1000.0))
            .unwrap_or_else(|| "-".into())
    };
    // The chat's own start, when its first turn is listed: what a slow first answer waited on
    // before its prompt reached the agent (`hub/history_timing.rs`).
    if let Some(start) = turns.iter().find_map(|t| t.get("agentStart")) {
        let steps: Vec<String> = start
            .get("steps")
            .and_then(Value::as_array)
            .into_iter()
            .flatten()
            .map(|s| format!("{} {}", s["method"].as_str().unwrap_or("?"), secs(s, "ms")))
            .collect();
        println!(
            "agent start: first prompt {} after the chat was created, agent ready at {}{}",
            secs(start, "firstPromptMs"),
            secs(start, "readyMs"),
            if steps.is_empty() { String::new() } else { format!(" ({})", steps.join(", ")) }
        );
    }
    // START: the prompt accepted to the prompt written to the agent (an agent start inside it).
    // QUEUED: the prompt waiting in the agent behind its own work or a compaction, `b` or `c`.
    // MODEL: the end of that wait to the model's first output (the route and the API).
    println!(
        "{:<5} {:<10} {:>7} {:>7} {:>9} {:>7} {:>5} {:>8} PROMPT",
        "SEQ", "STATUS", "WALL", "START", "QUEUED", "MODEL", "TOOLS", "TOKENS"
    );
    for t in turns {
        let g = |k: &str| t.get(k).and_then(Value::as_str).unwrap_or("").to_owned();
        let wall = secs(&t, "wallMs");
        let tokens = t
            .get("tokens")
            .and_then(Value::as_u64)
            .map(|n| n.to_string())
            .unwrap_or_else(|| "-".into());
        let queued = match t.get("queuedOn").and_then(Value::as_str) {
            Some(on) => format!("{} {}", secs(&t, "queuedMs"), &on[..1]),
            None => secs(&t, "queuedMs"),
        };
        println!(
            "{:<5} {:<10} {:>7} {:>7} {:>9} {:>7} {:>5} {:>8} {}",
            t.get("seq").and_then(Value::as_u64).unwrap_or(0),
            g("status"),
            wall,
            secs(&t, "toAgentMs"),
            queued,
            secs(&t, "firstModelMs"),
            t.get("toolCalls").and_then(Value::as_u64).unwrap_or(0),
            tokens,
            short(&g("prompt"), 60)
        );
    }
    Ok(())
}

/// `acpmux session tag NAME k=v… [--remove k] [--ttl S]`.
pub(crate) async fn tag(
    client: Arc<Client>,
    key: &str,
    assignments: Vec<String>,
    remove: Vec<String>,
    ttl: Option<u64>,
    json_out: bool,
) -> Result<()> {
    let id = resolve_id(&client, &expand_session_key(key)?).await?;
    let mut set = serde_json::Map::new();
    for a in &assignments {
        let (k, v) = a
            .split_once('=')
            .ok_or_else(|| AppError::usage(format!("tag must be key=value, got {a:?}")))?;
        set.insert(k.to_owned(), json!(v));
    }
    let v = client
        .request(
            method::MUX_TAG,
            json!({"sessionId": id, "set": set, "remove": remove, "ttlSeconds": ttl}),
        )
        .await?;
    if json_out {
        print_json(&v);
    } else {
        let tags = v.get("tags").and_then(Value::as_object).cloned().unwrap_or_default();
        let list: Vec<String> =
            tags.iter().map(|(k, v)| format!("{k}={}", v.as_str().unwrap_or(""))).collect();
        println!("{}", if list.is_empty() { "no tags".to_owned() } else { list.join(" ") });
    }
    Ok(())
}

/// `acpmux session unsettle NAME`: the chat menu's Unarchive (`_acpmux/archive` false), which
/// also drops a settled chat's reason (`hub/auto_settle.rs`).
pub(crate) async fn unsettle(client: Arc<Client>, key: &str, json_out: bool) -> Result<()> {
    let id = resolve_id(&client, &expand_session_key(key)?).await?;
    let v =
        client.request(method::MUX_ARCHIVE, json!({"sessionId": id, "archived": false})).await?;
    if json_out {
        print_json(&v);
    } else {
        println!("{key}: back on the lists");
    }
    Ok(())
}

/// `acpmux session rules NAME '{json}' | @file | --clear`.
pub(crate) async fn rules(
    client: Arc<Client>,
    key: &str,
    rules: Option<String>,
    clear: bool,
    json_out: bool,
) -> Result<()> {
    let id = resolve_id(&client, &expand_session_key(key)?).await?;
    let value: Value = if clear {
        Value::Null
    } else {
        match rules {
            Some(r) => {
                let text = if let Some(path) = r.strip_prefix('@') {
                    std::fs::read_to_string(path)?
                } else {
                    r
                };
                serde_json::from_str(&text)
                    .map_err(|e| AppError::usage(format!("rules must be JSON: {e}")))?
            }
            None => {
                let info = client.request(method::MUX_INFO, json!({"sessionId": id})).await?;
                let cur = info.get("rulesJson").cloned().unwrap_or(Value::Null);
                if json_out {
                    print_json(&json!({"sessionId": id, "rules": cur}));
                } else if cur.is_null() {
                    println!("no rules (policy decides)");
                } else {
                    println!("{}", serde_json::to_string_pretty(&cur)?);
                }
                return Ok(());
            }
        }
    };
    let v = client.request(method::MUX_SET_RULES, json!({"sessionId": id, "rules": value})).await?;
    if json_out {
        print_json(&v);
    } else {
        println!(
            "{}",
            if v.get("rules").and_then(Value::as_bool).unwrap_or(false) {
                "rules set"
            } else {
                "rules cleared"
            }
        );
    }
    Ok(())
}

/// `acpmux compare a b "prompt"`: one temporary session per harness, run
/// one after another in the same directory so writes cannot race.
pub(crate) async fn compare(
    client: Arc<Client>,
    harnesses: Vec<String>,
    prompt: String,
    cwd: Option<std::path::PathBuf>,
    policy: Option<String>,
    timeout: Option<u64>,
    json_out: bool,
) -> Result<()> {
    let agents = harnesses;
    if agents.is_empty() {
        return Err(AppError::usage("compare needs at least one harness").into());
    }
    let cwd = cwd.unwrap_or(std::env::current_dir()?);
    let mut rows = Vec::new();
    let mut worst = 0;
    for spec in &agents {
        let (agent, model) = split_target(spec);
        let agent = &agent;
        let name = format!(
            "compare-{}-{}",
            agent.replace('/', "-"),
            &uuid::Uuid::now_v7().to_string()[..8]
        );
        let mut meta = json!({"name": name, "harness": agent});
        if let Some(m) = &model {
            meta["model"] = json!(m);
        }
        if let Some(p) = &policy {
            meta["policy"] = json!(p);
        }
        let started = std::time::Instant::now();
        let created = client
            .request(
                method::SESSION_NEW,
                json!({"cwd": cwd, "mcpServers": [], "_meta": {"acpmux": meta}}),
            )
            .await;
        let row = match created {
            Err(e) => {
                let app = crate::cli::errors::classify(&e);
                worst = worst.max(app.code as i32);
                json!({"harness": spec, "status": "error", "error": e.to_string()})
            }
            Ok(v) => {
                let id = v.get("sessionId").and_then(Value::as_str).unwrap_or("").to_owned();
                let outcome = collect_reply(
                    client.clone(),
                    &id,
                    &prompt,
                    CollectOpts {
                        deadline: None,
                        timeout,
                        on_permission: OnPermission::Wait,
                        stall_secs: 0,
                        retries: 0,
                        steer: false,
                    },
                    &crate::cli::output::PromptId::new(None),
                )
                .await;
                let wall = started.elapsed().as_millis() as u64;
                let stats = turn_stats(&client, &id).await;
                let _ =
                    client.request(method::MUX_KILL, json!({"sessionId": id, "purge": true})).await;
                match outcome {
                    Ok(r) => {
                        json!({"harness": spec, "status": if r.stop_reason == "cancelled" { "cancelled" } else { "ok" }, "stopReason": r.stop_reason, "wallMs": wall, "tokens": stats.0, "toolCalls": stats.1, "permissions": r.permissions_asked, "permissionsDenied": r.permissions_denied, "reply": r.reply.chars().take(200).collect::<String>()})
                    }
                    Err(e) => {
                        let app = crate::cli::errors::classify(&e);
                        worst = worst.max(app.code as i32);
                        json!({"harness": spec, "status": app.code.name(), "wallMs": wall, "error": app.message})
                    }
                }
            }
        };
        rows.push(row);
    }
    if json_out {
        print_json(&json!({"prompt": prompt, "results": rows}));
    } else {
        println!(
            "{:<10} {:<10} {:>8} {:>7} {:>5} {:>5} REPLY",
            "AGENT", "STATUS", "WALL", "TOKENS", "TOOLS", "PERMS"
        );
        for r in &rows {
            let g = |k: &str| r.get(k).and_then(Value::as_str).unwrap_or("").to_owned();
            let n = |k: &str| {
                r.get(k)
                    .and_then(Value::as_u64)
                    .map(|v| v.to_string())
                    .unwrap_or_else(|| "-".into())
            };
            let wall = r
                .get("wallMs")
                .and_then(Value::as_u64)
                .map(|ms| format!("{:.1}s", ms as f64 / 1000.0))
                .unwrap_or_else(|| "-".into());
            let text = if g("reply").is_empty() { g("error") } else { g("reply") };
            println!(
                "{:<10} {:<10} {:>8} {:>7} {:>5} {:>5} {}",
                short(&g("harness"), 10),
                g("status"),
                wall,
                n("tokens"),
                n("toolCalls"),
                n("permissions"),
                short(&text.replace('\n', " "), 60)
            );
        }
    }
    if worst != 0 {
        std::process::exit(worst);
    }
    Ok(())
}

/// (tokens, tool calls) of the last turn, from history.
async fn turn_stats(client: &Arc<Client>, id: &str) -> (Option<u64>, u64) {
    let h = client
        .request(method::MUX_HISTORY, json!({"sessionId": id, "limit": 1}))
        .await
        .unwrap_or(Value::Null);
    let t = h
        .get("turns")
        .and_then(Value::as_array)
        .and_then(|a| a.last())
        .cloned()
        .unwrap_or(Value::Null);
    (
        t.get("tokens").and_then(Value::as_u64),
        t.get("toolCalls").and_then(Value::as_u64).unwrap_or(0),
    )
}

// `acpmux session tail` streams a chat's events: `session_tail.rs`.

/// A cursor is `<sessionId>:<seq>` or a bare seq.
pub(crate) fn parse_cursor(cursor: &str, id: &str) -> Result<u64> {
    let (sid, seq) = match cursor.rsplit_once(':') {
        Some((s, n)) => (Some(s), n),
        None => (None, cursor),
    };
    if let Some(s) = sid
        && s != id
    {
        return Err(AppError::new(
            Code::Usage,
            "cursor_foreign",
            format!("cursor belongs to session {s}, not {id}"),
        )
        .into());
    }
    seq.parse::<u64>().map_err(|_| {
        AppError::new(
            Code::Usage,
            "cursor_invalid",
            format!("cursor {cursor:?} is not <sessionId>:<seq>"),
        )
        .into()
    })
}

/// --suppress-reads: blank read-tool payloads but keep the message shape.
/// Stateful, because a `tool_call_update` names only its tool call id: the
/// id is learned from the `tool_call` that announced a read, search or
/// fetch. Raw Claude `claude.user` tool results with a `file` payload are
/// blanked too.
#[derive(Default)]
pub(crate) struct ReadSuppressor {
    read_ids: std::collections::HashSet<String>,
}

impl ReadSuppressor {
    pub(crate) fn apply(&mut self, mut e: Value) -> Value {
        let kind = e.get("kind").and_then(Value::as_str).unwrap_or("").to_owned();
        let placeholder = "[read output suppressed]";
        if kind == "tool_call" || kind == "tool_call_update" {
            let id = e
                .pointer("/msg/params/update/toolCallId")
                .and_then(Value::as_str)
                .map(str::to_owned);
            let is_read_kind = e
                .pointer("/msg/params/update/kind")
                .and_then(Value::as_str)
                .map(|k| matches!(k, "read" | "search" | "fetch"))
                .unwrap_or(false);
            if is_read_kind && let Some(id) = &id {
                self.read_ids.insert(id.clone());
            }
            let is_read =
                is_read_kind || id.as_ref().map(|i| self.read_ids.contains(i)).unwrap_or(false);
            if is_read && let Some(u) = e.pointer_mut("/msg/params/update") {
                if u.get("content").is_some() {
                    u["content"] = json!([{"type": "content", "content": {"type": "text", "text": placeholder}}]);
                }
                if u.get("rawOutput").is_some() {
                    u["rawOutput"] = json!(placeholder);
                }
            }
        } else if kind == "claude.user" && e.pointer("/msg/tool_use_result/file").is_some() {
            if let Some(f) = e.pointer_mut("/msg/tool_use_result/file")
                && f.get("content").is_some()
            {
                f["content"] = json!(placeholder);
            }
            if let Some(arr) = e.pointer_mut("/msg/message/content").and_then(Value::as_array_mut) {
                for c in arr {
                    if c.get("content").is_some() {
                        c["content"] = json!(placeholder);
                    }
                }
            }
        }
        e
    }

    /// The same for the params of a live `session/update` notification,
    /// which carry the update without the event envelope.
    pub(crate) fn apply_update(&mut self, params: Value) -> Value {
        let kind = params.pointer("/update/sessionUpdate").cloned().unwrap_or(Value::Null);
        let mut e = self.apply(json!({"kind": kind, "msg": {"params": params}}));
        e.pointer_mut("/msg/params").map(Value::take).unwrap_or(Value::Null)
    }
}
