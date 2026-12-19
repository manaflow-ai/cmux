//! The Review inbox (Leo, 2026-12-14: "man ok cmux ought to have a better way to surface and examine
//! all these..."): the pull requests that need the person's product decision, as cards
//! (`cmux_review_inbox`), and the decisions on them.
//!
//! - `_acpmux/review/inbox {repo?, base?, prs?, freshSecs?}` -> `{inbox, repo, notes}`: the open
//!   pull requests of `repo` (into `base` when set; or exactly `prs`), read through this machine's
//!   GitHub poller (`pr_poller::Poller::get`: kept answers, conditional reads, one budget). Each
//!   one's changed files are read once per head; its route (decision, fix or proof) comes from the
//!   configured route command once per head, so the rule that decides it is the one rule there is
//!   (a fix is approved elsewhere and never shown). Check runs are read for the cards only.
//! - `_acpmux/review/act {repo, pr, action, head?, text?}`: `ship` (the configured ship command
//!   after the head is read again and is still the one shown), `try` (`cmux app try N`, detached),
//!   `comment` (`gh pr comment`), `later` (hidden until the head moves). Every action is logged.
//!
//! - `_acpmux/review/media {url}` -> `{contentType, size, data}` (base64): one picture or video a
//!   card shows, fetched here (the page's content policy loads only `data:` and `blob:` media) from
//!   GitHub's attachment and raw hosts only, at most [`MEDIA_MAX`] bytes, kept on disk by URL.
//!   When the artifact store (`cmux artifact`) holds a PR's media, this is where it is read from.
//!
//! Config: `ACPMUX_HOME/review-inbox/config.json`:
//! `{"repo": "OWNER/REPO", "base": "BRANCH", "routeCommand": [ARGV], "shipCommand": [ARGV]}`.
//! The route command reads one PR per line on stdin (`number, title, body, additions, deletions,
//! changedFiles, labels, files`) and writes `{"number", "route", "held"}` per line. The ship command's
//! words `{repo}`, `{number}`, `{head}` and `{why}` are filled in. With no route command every PR is
//! shown; with no ship command Ship refuses (never a merge of its own).
//!
//! Only this machine's clients get them (the app, the CLI): never a remote WebSocket or a peer.

use super::{Conn, str_param};
use crate::pr_poller;
use crate::rpc::{RpcError, method};
use cmux_review_inbox as inbox;
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::collections::{BTreeMap, HashMap};
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::{Duration, SystemTime, UNIX_EPOCH};
use tokio::io::AsyncWriteExt as _;

/// How old a kept list or check-run answer may be when the call names no `freshSecs`.
const LIST_FRESH: Duration = Duration::from_secs(60);
/// A head's changed files never change: read them once, keep them for the poller's longest.
const FILES_FRESH: Duration = Duration::from_secs(3600);
/// Open pull requests read per list (100 per page).
const MAX_PAGES: u32 = 5;
/// Reads in flight at once against the poller.
const READS_AT_ONCE: usize = 8;
// timeout: the route command for one batch of new heads; past it they stay unrouted (shown).
const ROUTE_TIMEOUT: Duration = Duration::from_secs(90);
// timeout: the ship command (approve, then a pinned merge it starts); past it Ship reports unknown.
const SHIP_TIMEOUT: Duration = Duration::from_secs(180);
// timeout: one `gh pr comment`.
const COMMENT_TIMEOUT: Duration = Duration::from_secs(60);
/// Hold labels read when no route command names the hold.
const HOLD_LABELS: &[&str] =
    &["hold", "do-not-merge", "do not merge", "needs a call", "needs-a-call", "wip"];

pub(super) async fn dispatch(
    conn: &Arc<Conn>,
    m: &str,
    params: &Value,
) -> Option<Result<Value, RpcError>> {
    if !matches!(m, method::MUX_REVIEW_INBOX | method::MUX_REVIEW_ACT | method::MUX_REVIEW_MEDIA) {
        return None;
    }
    if conn.origin.web_class() {
        return Some(Err(RpcError::method_not_found(&format!(
            "{m} (not served to a remote WebSocket connection or a peer)"
        ))));
    }
    Some(match m {
        method::MUX_REVIEW_INBOX => list(params).await,
        method::MUX_REVIEW_MEDIA => media(params).await,
        _ => act(params).await,
    })
}

#[derive(Clone, Debug, Default, Deserialize)]
#[serde(rename_all = "camelCase", default)]
struct Config {
    repo: String,
    base: String,
    route_command: Vec<String>,
    ship_command: Vec<String>,
}

#[derive(Clone, Debug, Default, Deserialize, Serialize)]
#[serde(rename_all = "camelCase", default)]
struct Routed {
    head: String,
    route: String,
    held: String,
    files: Vec<String>,
    additions: u64,
    deletions: u64,
}

#[derive(Debug, Default, Deserialize, Serialize)]
#[serde(rename_all = "camelCase", default)]
struct State {
    /// `OWNER/REPO#N` -> what was read and routed at its head.
    routes: BTreeMap<String, Routed>,
    /// `OWNER/REPO#N` -> the head that was put off.
    snoozed: BTreeMap<String, String>,
}

fn dir() -> PathBuf {
    crate::config::home().join("review-inbox")
}

fn load_config() -> Config {
    std::fs::read(dir().join("config.json"))
        .ok()
        .and_then(|b| serde_json::from_slice(&b).ok())
        .unwrap_or_default()
}

fn load_state() -> State {
    std::fs::read(dir().join("state.json"))
        .ok()
        .and_then(|b| serde_json::from_slice(&b).ok())
        .unwrap_or_default()
}

/// Written to a temporary file and renamed over, so a reader never sees half of it.
fn save_state(state: &State) -> std::io::Result<()> {
    let dir = dir();
    std::fs::create_dir_all(&dir)?;
    let file = dir.join("state.json");
    let tmp = file.with_extension(format!("tmp{}", std::process::id()));
    std::fs::write(&tmp, serde_json::to_vec_pretty(state).unwrap_or_default())?;
    std::fs::rename(tmp, file)
}

fn log(entry: &Value) {
    use std::io::Write as _;
    let dir = dir();
    if std::fs::create_dir_all(&dir).is_err() {
        return;
    }
    if let Ok(mut f) =
        std::fs::OpenOptions::new().create(true).append(true).open(dir.join("decisions.jsonl"))
    {
        let _ = writeln!(f, "{entry}");
    }
}

fn key(repo: &str, number: u64) -> String {
    format!("{repo}#{number}")
}

fn unix_now() -> u64 {
    SystemTime::now().duration_since(UNIX_EPOCH).map_or(0, |d| d.as_secs())
}

fn valid_repo(repo: &str) -> bool {
    let part = |p: &str| {
        !p.is_empty()
            && p.len() <= 100
            && p.bytes().all(|b| b.is_ascii_alphanumeric() || b"-_.".contains(&b))
    };
    matches!(repo.split_once('/'), Some((o, r)) if part(o) && part(r) && o != ".." && r != "..")
}

fn repo_param(params: &Value, config: &Config) -> Result<String, RpcError> {
    let repo =
        str_param(params, "repo").map(str::trim).filter(|r| !r.is_empty()).unwrap_or(&config.repo);
    if valid_repo(repo) {
        Ok(repo.to_owned())
    } else {
        Err(RpcError::invalid_params(format!(
            "repo must be OWNER/REPO (or set \"repo\" in {})",
            dir().join("config.json").display()
        )))
    }
}

fn number(value: &Value) -> Option<u64> {
    match value {
        Value::Number(n) => n.as_u64(),
        Value::String(s) => s.trim().trim_start_matches('#').parse().ok(),
        _ => None,
    }
    .filter(|n| *n > 0)
}

/// F over INPUTS, at most READS_AT_ONCE at a time, each its own task (owned inputs, so the
/// futures are `Send + 'static`), answers in INPUTS' order.
async fn each<I, T, Fut>(inputs: Vec<I>, f: impl Fn(I) -> Fut) -> Vec<T>
where
    I: Send + 'static,
    T: Send + 'static,
    Fut: std::future::Future<Output = T> + Send + 'static,
{
    let mut set = tokio::task::JoinSet::new();
    let mut got: Vec<(usize, T)> = Vec::new();
    for (i, input) in inputs.into_iter().enumerate() {
        if set.len() >= READS_AT_ONCE
            && let Some(Ok(done)) = set.join_next().await
        {
            got.push(done);
        }
        let fut = f(input);
        set.spawn(async move { (i, fut.await) });
    }
    while let Some(done) = set.join_next().await {
        if let Ok(done) = done {
            got.push(done);
        }
    }
    got.sort_by_key(|(i, _)| *i);
    got.into_iter().map(|(_, t)| t).collect()
}

async fn get(path: &str, fresh: Duration) -> Result<Value, String> {
    pr_poller::machine().get(path, fresh).await.map(|a| a.pr).map_err(|r| r.message)
}

fn s(v: &Value, k: &str) -> String {
    v.get(k).and_then(Value::as_str).unwrap_or_default().to_owned()
}

/// A REST pull object (from a list or `pulls/N`) as a card's input, its files and checks unread.
fn pr_from_rest(repo: &str, v: &Value) -> Option<inbox::Pr> {
    Some(inbox::Pr {
        repo: repo.to_owned(),
        number: v.get("number").and_then(Value::as_u64)?,
        title: s(v, "title"),
        body: s(v, "body"),
        url: s(v, "html_url"),
        state: s(v, "state"),
        merged: v.get("merged_at").is_some_and(|m| !m.is_null())
            || v.get("merged").and_then(Value::as_bool) == Some(true),
        draft: v.get("draft").and_then(Value::as_bool).unwrap_or(false),
        head: v.pointer("/head/sha").and_then(Value::as_str).unwrap_or_default().to_owned(),
        base: v.pointer("/base/ref").and_then(Value::as_str).unwrap_or_default().to_owned(),
        author: v.pointer("/user/login").and_then(Value::as_str).unwrap_or_default().to_owned(),
        labels: v
            .get("labels")
            .and_then(Value::as_array)
            .map(|l| {
                l.iter()
                    .filter_map(|x| x.get("name").and_then(Value::as_str))
                    .map(str::to_owned)
                    .collect()
            })
            .unwrap_or_default(),
        updated_at: s(v, "updated_at"),
        ..inbox::Pr::default()
    })
}

/// The open pull requests of REPO (into BASE when set), newest first.
async fn open_prs(
    repo: &str,
    base: &str,
    fresh: Duration,
    notes: &mut Vec<String>,
) -> Vec<inbox::Pr> {
    let mut out = Vec::new();
    for page in 1..=MAX_PAGES {
        let mut path = format!(
            "repos/{repo}/pulls?state=open&per_page=100&page={page}&sort=created&direction=desc"
        );
        if !base.is_empty() {
            path.push_str(&format!("&base={base}"));
        }
        match get(&path, fresh).await {
            Ok(Value::Array(items)) => {
                let n = items.len();
                out.extend(items.iter().filter_map(|v| pr_from_rest(repo, v)));
                if n < 100 {
                    break;
                }
            }
            Ok(_) => break,
            Err(why) => {
                notes.push(format!("open pull requests, page {page}: {why}"));
                break;
            }
        }
    }
    out
}

/// A head's changed files: (paths, additions, deletions).
async fn files(repo: &str, number: u64) -> Result<(Vec<String>, u64, u64), String> {
    let mut paths = Vec::new();
    let (mut add, mut del) = (0, 0);
    for page in 1..=30 {
        let got = get(
            &format!("repos/{repo}/pulls/{number}/files?per_page=100&page={page}"),
            FILES_FRESH,
        )
        .await?;
        let Value::Array(items) = got else { break };
        for f in &items {
            paths.push(s(f, "filename"));
            add += f.get("additions").and_then(Value::as_u64).unwrap_or(0);
            del += f.get("deletions").and_then(Value::as_u64).unwrap_or(0);
        }
        if items.len() < 100 {
            break;
        }
    }
    Ok((paths, add, del))
}

const GOOD: &[&str] = &["success", "neutral", "skipped"];

async fn checks(repo: &str, head: &str, fresh: Duration) -> inbox::Checks {
    let Ok(got) = get(&format!("repos/{repo}/commits/{head}/check-runs?per_page=100"), fresh).await
    else {
        return inbox::Checks::default();
    };
    let mut c = inbox::Checks { read: true, ..inbox::Checks::default() };
    for run in got.get("check_runs").and_then(Value::as_array).into_iter().flatten() {
        let name = s(run, "name");
        if s(run, "status") != "completed" {
            c.pending.push(name);
        } else if GOOD.contains(&s(run, "conclusion").as_str()) {
            c.passed += 1;
        } else {
            c.failed.push(name);
        }
    }
    c.failed.sort();
    c.failed.dedup();
    c
}

fn fallback_held(labels: &[String]) -> String {
    let found: Vec<String> = labels
        .iter()
        .filter(|l| HOLD_LABELS.iter().any(|h| l.eq_ignore_ascii_case(h)))
        .map(|l| format!("label {l}"))
        .collect();
    found.join("; ")
}

/// Runs ARGV with LINES on stdin, under TIMEOUT; its stdout, or why not.
async fn run_with_input(
    argv: &[String],
    input: &[u8],
    timeout: Duration,
) -> Result<(i32, String, String), String> {
    let (program, args) = argv.split_first().ok_or("no command")?;
    let mut cmd = tokio::process::Command::new(expand_home(program));
    cmd.args(args.iter().map(|a| expand_home(a)))
        .stdin(std::process::Stdio::piped())
        .stdout(std::process::Stdio::piped())
        .stderr(std::process::Stdio::piped())
        .kill_on_drop(true);
    let mut child = cmd.spawn().map_err(|e| format!("{program}: {e}"))?;
    if let Some(mut stdin) = child.stdin.take() {
        let input = input.to_vec();
        tokio::spawn(async move {
            let _ = stdin.write_all(&input).await;
        });
    }
    match tokio::time::timeout(timeout, child.wait_with_output()).await {
        Ok(Ok(out)) => Ok((
            out.status.code().unwrap_or(-1),
            String::from_utf8_lossy(&out.stdout).into_owned(),
            String::from_utf8_lossy(&out.stderr).into_owned(),
        )),
        Ok(Err(e)) => Err(format!("{program}: {e}")),
        Err(_) => Err(format!("{program}: no answer within {}s", timeout.as_secs())),
    }
}

fn expand_home(word: &str) -> String {
    match (word.strip_prefix("~/"), dirs::home_dir()) {
        (Some(rest), Some(home)) => home.join(rest).to_string_lossy().into_owned(),
        _ => word.to_owned(),
    }
}

/// The route of each PR in TODO, from the route command (one batch).
async fn route(
    command: &[String],
    todo: &[(inbox::Pr, Routed)],
    notes: &mut Vec<String>,
) -> HashMap<u64, (String, String)> {
    let mut input = Vec::new();
    for (pr, r) in todo {
        let line = json!({
            "number": pr.number, "title": pr.title, "body": pr.body,
            "additions": r.additions, "deletions": r.deletions, "changedFiles": r.files.len(),
            "labels": pr.labels.iter().map(|n| json!({"name": n})).collect::<Vec<_>>(),
            "files": r.files,
        });
        input.extend_from_slice(line.to_string().as_bytes());
        input.push(b'\n');
    }
    let mut out = HashMap::new();
    match run_with_input(command, &input, ROUTE_TIMEOUT).await {
        Ok((_, stdout, stderr)) => {
            for line in stdout.lines() {
                let Ok(v) = serde_json::from_str::<Value>(line) else { continue };
                if let Some(n) = v.get("number").and_then(Value::as_u64) {
                    out.insert(n, (s(&v, "route"), s(&v, "held")));
                }
            }
            if out.len() < todo.len() {
                notes.push(format!(
                    "the route command answered {} of {}: {}",
                    out.len(),
                    todo.len(),
                    stderr.lines().last().unwrap_or("")
                ));
            }
        }
        Err(why) => notes.push(format!("the route command: {why}")),
    }
    out
}

async fn list(params: &Value) -> Result<Value, RpcError> {
    let config = load_config();
    let repo = repo_param(params, &config)?;
    let base = str_param(params, "base").unwrap_or(&config.base).trim().to_owned();
    let fresh =
        params.get("freshSecs").and_then(Value::as_u64).map_or(LIST_FRESH, Duration::from_secs);
    let mut notes = Vec::new();
    let explicit: Vec<u64> = params
        .get("prs")
        .and_then(Value::as_array)
        .map_or_else(Vec::new, |a| a.iter().filter_map(number).collect());
    let mut prs: Vec<inbox::Pr> = if explicit.is_empty() {
        open_prs(&repo, &base, fresh, &mut notes).await
    } else {
        let reads = each(explicit.clone(), |n| {
            let repo = repo.clone();
            async move { (n, get(&format!("repos/{repo}/pulls/{n}"), fresh).await) }
        })
        .await;
        reads
            .into_iter()
            .filter_map(|(n, got)| match got {
                Ok(v) => pr_from_rest(&repo, &v),
                Err(why) => {
                    notes.push(format!("#{n}: {why}"));
                    None
                }
            })
            .collect()
    };

    // Files and route, once per head.
    let mut state = load_state();
    let open: Vec<&inbox::Pr> =
        prs.iter().filter(|p| p.state == "open" && !p.merged && !p.draft).collect();
    let need: Vec<inbox::Pr> = open
        .iter()
        .filter(|p| state.routes.get(&key(&repo, p.number)).is_none_or(|r| r.head != p.head))
        .map(|p| (*p).clone())
        .collect();
    let read = each(need, |p| {
        let repo = repo.clone();
        async move {
            let got = files(&repo, p.number).await;
            (p, got)
        }
    })
    .await;
    let mut todo = Vec::new();
    let mut unread = Vec::new();
    for (p, got) in read {
        match got {
            Ok((files, additions, deletions)) => {
                let r = Routed {
                    head: p.head.clone(),
                    files,
                    additions,
                    deletions,
                    ..Routed::default()
                };
                todo.push((p, r));
            }
            Err(why) => {
                unread.push(p.number);
                notes.push(format!("#{}: files not read: {why}", p.number));
            }
        }
    }
    if !todo.is_empty() {
        let routes = if config.route_command.is_empty() {
            HashMap::new()
        } else {
            route(&config.route_command, &todo, &mut notes).await
        };
        for (p, mut r) in todo {
            match routes.get(&p.number) {
                Some((word, held)) => {
                    r.route = word.clone();
                    r.held = held.clone();
                }
                None if config.route_command.is_empty() => {
                    r.route = "decision".to_owned();
                    r.held = fallback_held(&p.labels);
                }
                // Not answered: left unrouted so the next refresh asks again.
                None => r.route = String::new(),
            }
            state.routes.insert(key(&repo, p.number), r);
        }
    }
    // A PR whose files were not read this time is left out until a refresh reads them, so a spent
    // budget never fills the inbox with pull requests nobody routed.
    prs.retain(|p| !unread.contains(&p.number));

    let mut verdicts = HashMap::new();
    for p in &mut prs {
        if let Some(r) = state.routes.get(&key(&repo, p.number)).filter(|r| r.head == p.head) {
            p.files.clone_from(&r.files);
            p.additions = r.additions;
            p.deletions = r.deletions;
            if !r.route.is_empty() {
                verdicts.insert(
                    p.number,
                    inbox::Verdict { route: inbox::Route::parse(&r.route), held: r.held.clone() },
                );
            }
        }
    }
    // Check runs for the pull requests that will be cards.
    let shown: Vec<(u64, String)> = prs
        .iter()
        .filter(|p| p.state == "open" && !p.merged && !p.draft)
        .filter(|p| verdicts.get(&p.number).is_none_or(|v| v.route == inbox::Route::Decision))
        .map(|p| (p.number, p.head.clone()))
        .collect();
    let got: HashMap<u64, inbox::Checks> = each(shown, |(n, head)| {
        let repo = repo.clone();
        async move { (n, checks(&repo, &head, fresh).await) }
    })
    .await
    .into_iter()
    .collect();
    for p in &mut prs {
        if let Some(c) = got.get(&p.number) {
            p.checks = c.clone();
        }
    }
    // Keep only the routes of pull requests still open, so the state stays small.
    let live: std::collections::HashSet<String> =
        prs.iter().map(|p| key(&repo, p.number)).collect();
    if explicit.is_empty() {
        let prefix = format!("{repo}#");
        state.routes.retain(|k, _| !k.starts_with(&prefix) || live.contains(k));
    }
    if let Err(e) = save_state(&state) {
        notes.push(format!("state not saved: {e}"));
    }
    let snoozed: HashMap<u64, String> = state
        .snoozed
        .iter()
        .filter_map(|(k, head)| {
            k.strip_prefix(&format!("{repo}#"))
                .and_then(|n| n.parse().ok())
                .map(|n| (n, head.clone()))
        })
        .collect();
    if config.route_command.is_empty() {
        notes.push("no route command: every open pull request is shown".to_owned());
    }
    let built = inbox::build(&prs, &verdicts, &snoozed);
    Ok(json!({"inbox": built, "repo": repo, "base": base, "notes": notes, "readAt": unix_now()}))
}

fn fill(argv: &[String], vars: &[(&str, &str)]) -> Vec<String> {
    argv.iter()
        .map(|a| vars.iter().fold(a.clone(), |acc, (k, v)| acc.replace(&format!("{{{k}}}"), v)))
        .collect()
}

fn last_line(text: &str) -> String {
    text.lines().rev().find(|l| !l.trim().is_empty()).unwrap_or("").trim().to_owned()
}

async fn act(params: &Value) -> Result<Value, RpcError> {
    let config = load_config();
    let repo = repo_param(params, &config)?;
    let n = params
        .get("pr")
        .and_then(number)
        .ok_or_else(|| RpcError::invalid_params("pr must be a pull request number"))?;
    let action = str_param(params, "action").unwrap_or_default();
    let head = str_param(params, "head").unwrap_or_default().trim().to_owned();
    let text = str_param(params, "text").unwrap_or_default().trim().to_owned();
    let via = str_param(params, "via").unwrap_or("cli").to_owned();
    let (ok, line) = match action {
        "later" => later(&repo, n, &head).await?,
        "ship" => ship(&config, &repo, n, &head, &text).await?,
        "try" => try_pr(n).await,
        "comment" => comment(&repo, n, &text).await?,
        other => {
            return Err(RpcError::invalid_params(format!(
                "action must be ship, try, comment or later, not {other:?}"
            )));
        }
    };
    log(
        &json!({"at": unix_now(), "repo": repo, "pr": n, "action": action, "head": head, "via": via, "ok": ok, "line": line}),
    );
    Ok(json!({"ok": ok, "line": line}))
}

fn full_sha(head: &str) -> bool {
    head.len() == 40 && head.bytes().all(|b| b.is_ascii_hexdigit())
}

async fn later(repo: &str, n: u64, head: &str) -> Result<(bool, String), RpcError> {
    let head = if full_sha(head) {
        head.to_owned()
    } else {
        let v = get(&format!("repos/{repo}/pulls/{n}"), LIST_FRESH)
            .await
            .map_err(|e| RpcError::internal(&e))?;
        v.pointer("/head/sha").and_then(Value::as_str).unwrap_or_default().to_owned()
    };
    let mut state = load_state();
    state.snoozed.insert(key(repo, n), head.clone());
    save_state(&state).map_err(|e| RpcError::internal(&e.to_string()))?;
    Ok((true, format!("#{n} put off until its head moves from {}", &head[..head.len().min(12)])))
}

/// Ship: the head is read again, and only the one the person looked at is shipped.
async fn ship(
    config: &Config,
    repo: &str,
    n: u64,
    head: &str,
    why: &str,
) -> Result<(bool, String), RpcError> {
    if !full_sha(head) {
        return Err(RpcError::invalid_params(
            "head must be the full 40-character head the card showed",
        ));
    }
    if config.ship_command.is_empty() {
        return Ok((
            false,
            format!(
                "no ship command: set \"shipCommand\" in {}",
                dir().join("config.json").display()
            ),
        ));
    }
    let now = get(&format!("repos/{repo}/pulls/{n}"), Duration::ZERO)
        .await
        .map_err(|e| RpcError::internal(&e))?;
    let live = now.pointer("/head/sha").and_then(Value::as_str).unwrap_or_default();
    if now.get("state").and_then(Value::as_str) != Some("open") {
        return Ok((false, format!("#{n} is not open any more")));
    }
    if live != head {
        return Ok((
            false,
            format!(
                "#{n} moved to {} since you looked: refresh and look again",
                &live[..live.len().min(12)]
            ),
        ));
    }
    let why = if why.is_empty() {
        format!("Shipped from the cmux Review inbox at {}", &head[..12])
    } else {
        why.to_owned()
    };
    let number = n.to_string();
    let argv = fill(
        &config.ship_command,
        &[("repo", repo), ("number", &number), ("head", head), ("why", &why)],
    );
    match run_with_input(&argv, b"", SHIP_TIMEOUT).await {
        Ok((code, out, err)) => {
            let said = if last_line(&out).is_empty() { last_line(&err) } else { last_line(&out) };
            if code == 0 {
                let mut state = load_state();
                state.snoozed.remove(&key(repo, n));
                let _ = save_state(&state);
            }
            Ok((code == 0, said))
        }
        Err(why) => Ok((false, why)),
    }
}

/// This binary: `cmux`, `acpmux` and `cmux-tui` are one program, and `app try` is its own verb.
fn cmux_program() -> PathBuf {
    std::env::current_exe().unwrap_or_else(|_| Path::new("cmux-tui").to_path_buf())
}

/// `cmux app try N`, detached: it opens a copy of the app with the PR in it; its log is kept.
async fn try_pr(n: u64) -> (bool, String) {
    let log = dir().join(format!("try-{n}.log"));
    let _ = std::fs::create_dir_all(dir());
    let out = std::fs::File::create(&log);
    let mut cmd = std::process::Command::new(cmux_program());
    cmd.args(["app", "try", &n.to_string()]).stdin(std::process::Stdio::null());
    if let Ok(f) = out {
        if let Ok(f2) = f.try_clone() {
            cmd.stdout(f).stderr(f2);
        }
    }
    match cmd.spawn() {
        Ok(_) => (true, format!("opening #{n} in a try copy of the app (log {})", log.display())),
        Err(e) => (false, format!("cmux app try {n}: {e}")),
    }
}

async fn comment(repo: &str, n: u64, text: &str) -> Result<(bool, String), RpcError> {
    if text.is_empty() {
        return Err(RpcError::invalid_params("text must be the comment"));
    }
    let argv: Vec<String> = ["gh", "pr", "comment", &n.to_string(), "-R", repo, "--body-file", "-"]
        .map(str::to_owned)
        .to_vec();
    match run_with_input(&argv, text.as_bytes(), COMMENT_TIMEOUT).await {
        Ok((0, out, _)) => Ok((true, last_line(&out))),
        Ok((_, out, err)) => {
            Ok((false, if last_line(&err).is_empty() { last_line(&out) } else { last_line(&err) }))
        }
        Err(why) => Ok((false, why)),
    }
}

/// The largest picture or video a card fetches.
const MEDIA_MAX: usize = 64 << 20;
// timeout: one media download (a 120 fps video is a few MB); past it the card shows a link.
const MEDIA_TIMEOUT: Duration = Duration::from_secs(60);

/// GitHub's attachment and raw content hosts: the only places a card's media is fetched from.
fn media_host(host: &str) -> bool {
    host == "github.com"
        || host == "raw.githubusercontent.com"
        || host.ends_with(".githubusercontent.com")
}

fn media_url(url: &str) -> Option<reqwest::Url> {
    let parsed = reqwest::Url::parse(url).ok()?;
    let host = parsed.host_str()?.to_owned();
    if parsed.scheme() != "https" || !media_host(&host) {
        return None;
    }
    if host == "github.com" {
        let path = parsed.path();
        let parts: Vec<&str> = path.trim_start_matches('/').split('/').collect();
        let attachment = path.starts_with("/user-attachments/assets/")
            || (parts.len() == 4 && parts[2] == "assets");
        if !attachment {
            return None;
        }
    }
    Some(parsed)
}

async fn media(params: &Value) -> Result<Value, RpcError> {
    use base64::Engine as _;
    use sha2::Digest as _;
    let url = str_param(params, "url").unwrap_or_default().trim().to_owned();
    let parsed = media_url(&url).ok_or_else(|| {
        RpcError::invalid_params(
            "url must be a GitHub attachment or raw.githubusercontent.com https URL",
        )
    })?;
    let name: String =
        sha2::Sha256::digest(url.as_bytes()).iter().map(|b| format!("{b:02x}")).collect();
    let cache = dir().join("media");
    let body_file = cache.join(&name);
    let type_file = cache.join(format!("{name}.type"));
    let (bytes, content_type) =
        match (std::fs::read(&body_file), std::fs::read_to_string(&type_file)) {
            (Ok(bytes), Ok(t)) => (bytes, t),
            _ => {
                let client = reqwest::Client::builder()
                    .timeout(MEDIA_TIMEOUT)
                    .redirect(reqwest::redirect::Policy::custom(|attempt| {
                        if attempt.previous().len() < 5
                            && attempt.url().host_str().is_some_and(media_host)
                        {
                            attempt.follow()
                        } else {
                            attempt.stop()
                        }
                    }))
                    .build()
                    .map_err(|e| RpcError::internal(&e.to_string()))?;
                let reply = client
                    .get(parsed)
                    .send()
                    .await
                    .map_err(|e| RpcError::internal(&format!("media: {e}")))?;
                if !reply.status().is_success() {
                    return Err(RpcError::internal(&format!(
                        "media: GitHub answered {}",
                        reply.status()
                    )));
                }
                if reply.content_length().is_some_and(|n| n > MEDIA_MAX as u64) {
                    return Err(RpcError::internal("media: larger than the inbox shows"));
                }
                let content_type = reply
                    .headers()
                    .get(reqwest::header::CONTENT_TYPE)
                    .and_then(|v| v.to_str().ok())
                    .unwrap_or("application/octet-stream")
                    .to_owned();
                let bytes =
                    reply.bytes().await.map_err(|e| RpcError::internal(&format!("media: {e}")))?;
                if bytes.len() > MEDIA_MAX {
                    return Err(RpcError::internal("media: larger than the inbox shows"));
                }
                if std::fs::create_dir_all(&cache).is_ok() {
                    let tmp = body_file.with_extension(format!("tmp{}", std::process::id()));
                    if std::fs::write(&tmp, &bytes).is_ok()
                        && std::fs::rename(&tmp, &body_file).is_ok()
                    {
                        let _ = std::fs::write(&type_file, &content_type);
                    }
                }
                (bytes.to_vec(), content_type)
            }
        };
    if !(content_type.starts_with("image/")
        || content_type.starts_with("video/")
        || content_type == "application/octet-stream")
    {
        return Err(RpcError::internal(&format!(
            "media: {content_type} is not a picture or a video"
        )));
    }
    Ok(json!({
        "contentType": content_type,
        "size": bytes.len(),
        "data": base64::engine::general_purpose::STANDARD.encode(&bytes),
    }))
}

#[cfg(test)]
mod tests {
    #[test]
    fn media_is_fetched_only_from_github_attachment_and_raw_hosts() {
        assert!(media_url("https://raw.githubusercontent.com/o/r/media/a.png").is_some());
        assert!(media_url("https://github.com/user-attachments/assets/0a1b2c3d-1111").is_some());
        assert!(media_url("https://github.com/o/r/assets/123/abc").is_some());
        assert!(media_url("https://private-user-images.githubusercontent.com/1/x.mp4").is_some());
        assert!(media_url("http://raw.githubusercontent.com/o/r/a.png").is_none());
        assert!(media_url("https://github.com/o/r/pull/5").is_none());
        assert!(media_url("https://evil.example/x.mp4").is_none());
        assert!(media_url("https://githubusercontent.com.evil.example/x.png").is_none());
    }

    use super::*;

    #[test]
    fn the_ship_command_words_are_filled() {
        let argv =
            ["approve", "ack", "{repo}", "{number}", "--why", "{why}"].map(str::to_owned).to_vec();
        assert_eq!(
            fill(&argv, &[("repo", "o/r"), ("number", "7"), ("why", "Leo pressed Ship")]),
            vec!["approve", "ack", "o/r", "7", "--why", "Leo pressed Ship"]
        );
    }

    #[test]
    fn a_rest_pull_reads_as_a_card_input() {
        let v = json!({"number": 5, "title": "t", "body": null, "state": "open", "draft": false, "merged_at": null,
                       "head": {"sha": "a"}, "base": {"ref": "main"}, "user": {"login": "x"},
                       "labels": [{"name": "hold"}], "html_url": "u"});
        let p = pr_from_rest("o/r", &v).expect("pr");
        assert_eq!((p.number, p.head.as_str(), p.base.as_str(), p.merged), (5, "a", "main", false));
        assert_eq!(fallback_held(&p.labels), "label hold");
    }

    #[test]
    fn only_a_full_head_ships() {
        assert!(full_sha(&"a".repeat(40)));
        assert!(!full_sha("abc"));
        assert!(!full_sha(&"g".repeat(40)));
    }

    #[test]
    fn repos_are_checked() {
        assert!(valid_repo("manaflow-ai/cmux"));
        assert!(!valid_repo("../x"));
        assert!(!valid_repo("a/b/c"));
    }
}
