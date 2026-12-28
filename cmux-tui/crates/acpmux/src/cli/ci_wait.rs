//! `acpmux ci wait pr N | run ID --timeout SECS`: one bounded wait for GitHub CI that spends
//! almost none of the person's GitHub API quota, so an agent never writes a `sleep` loop around
//! `gh pr checks` or `gh run view` (the `cmux-quota` skill sends agents here).
//!
//! - Every read is conditional. The ETag and body of each URL are kept on disk, shared by every
//!   wait on this machine, so a read nothing changed is a `304 Not Modified`, which GitHub does not
//!   count against the rate limit. Two agents waiting on one pull request cost what one does.
//! - The interval starts at [`Schedule::base`] and grows by half while nothing changes, up to
//!   [`Schedule::cap`]; a change sets it back.
//! - A `403`/`429` waits out its `Retry-After`, or the reset when `x-ratelimit-remaining` is 0.
//!   Under [`LOW_WATER`] calls left the interval stretches to [`LOW_WATER_INTERVAL`].
//! - Every wait has a deadline: `--timeout`, default [`DEFAULT_TIMEOUT_S`]. Past it the command
//!   exits 3 with the last state it saw.
//! - A red wait names what failed: each failing check and the step that failed in it
//!   (`ci_wait_failed.rs`), one read per failing check, at most [`failed::MAX_NAMED`].
//!
//! `acpmux wait pr N` and `acpmux wait run ID` (and so `cmux wait pr|run`) are this command
//! (`wait_alias`); the target may also be `OWNER/REPO#N` or `OWNER/REPO/RUN_ID`.
//!
//! A pull request is green when every check run on its head finished without a failing
//! conclusion and its commit status is not pending or failing; red at the first failing check (no
//! point waiting out the rest); green as soon as it merged; red when it closed unmerged. A head
//! with no checks at all is green after [`NO_CHECKS_GRACE`] (a repository without CI).
//!
//! Exit codes (`errors.rs`): 0 green, 1 red, 2 usage, 3 timeout.
//!
//! Where the reads go: through this machine's daemon when one runs (`_acpmux/github/read`, the
//! poller `acpmux gh-read` uses: one per machine, one budget, ETags, and the daemon's `gh`, so a
//! wrapper or quota shim on that `gh` sees and routes every read). A wait no daemon answers, a
//! daemon read GitHub refused (a 4xx: the daemon's login may not see a repository this caller's
//! token does), or a named `GITHUB_API_URL` reads directly. A direct read sends the caller's own
//! `GH_TOKEN` or `GITHUB_TOKEN` when one is set (a CI job's token). With neither, it is a `gh api`
//! call, so whatever `gh` is first on PATH (a quota shim, the person's own `gh`) sees, routes and
//! counts it: the wait never takes the person's login out of `gh` (`gh auth token`) to call GitHub
//! behind it. Such raw-token reads were untallied spend on a shared login that no ledger names.
//! The API: `GITHUB_API_URL`, else api.github.com.

use std::collections::HashMap;
use std::future::Future;
use std::path::{Path, PathBuf};
use std::pin::Pin;
use std::sync::Arc;
use std::time::{Duration, Instant};

use anyhow::{Context as _, Result, anyhow, bail};
use clap::{Args, Subcommand, ValueEnum};
use serde_json::{Value, json};
use sha2::{Digest as _, Sha256};

use crate::errors::{AppError, Code};
use crate::output::print_json;

/// Below this many REST calls left the wait slows to [`LOW_WATER_INTERVAL`].
pub const LOW_WATER: u64 = 200;
pub const LOW_WATER_INTERVAL: Duration = Duration::from_secs(300);
/// A head with no check run and no status this long into the wait has no CI.
pub const NO_CHECKS_GRACE: Duration = Duration::from_secs(300);
/// The deadline of a wait that names none.
pub const DEFAULT_TIMEOUT_S: u64 = 1800;
/// Each request's own bound.
const REQUEST_TIMEOUT: Duration = Duration::from_secs(30);
/// Check-run pages read per head (100 runs each).
const MAX_PAGES: usize = 10;
/// How old a daemon's kept answer may be and still answer a look: under [`Schedule::base`], so
/// every look of one wait reads GitHub (a 304 while nothing changed), and two waits on one pull
/// request inside it share one read.
const DAEMON_FRESH_SECS: u64 = 10;
/// A daemon refusal with no `retry after` and the budget spent: how long the wait backs off.
const DAEMON_SPENT_BACKOFF: Duration = Duration::from_secs(60);
/// How long finding a running daemon may take before the wait reads directly: a live process can
/// hold the daemon lock and never answer, and `connect_running` waits on such a holder.
const DAEMON_CONNECT_TIMEOUT: Duration = Duration::from_secs(5);
/// GitHub 403s from the daemon in a row before the wait ends with that refusal. The daemon reads
/// with this machine's own GitHub login, so a direct read would be refused the same way; a 403
/// that is GitHub's rate limit clears within a backoff or two.
const DAEMON_FORBIDDEN_LIMIT: u32 = 3;

#[derive(Subcommand, Debug, PartialEq, Eq)]
pub enum CiCmd {
    /// Wait until a pull request's checks or a workflow run finish, with conditional reads that
    /// cost no GitHub quota while nothing changes. Exits 0 green, 1 red, 3 at the timeout.
    Wait(WaitArgs),
}

#[derive(Args, Debug, PartialEq, Eq)]
pub struct WaitArgs {
    /// What to wait for.
    #[arg(value_enum)]
    pub kind: Kind,
    /// The pull request number or the workflow run id.
    pub id: String,
    /// OWNER/REPO; default: the GitHub repository `origin` names in this folder.
    #[arg(long, short = 'R')]
    pub repo: Option<String>,
    /// Give up after this many seconds (exit 3). Size it to the job.
    #[arg(long, default_value_t = DEFAULT_TIMEOUT_S)]
    pub timeout: u64,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, ValueEnum)]
pub enum Kind {
    Pr,
    Run,
}

/// How often to read.
#[derive(Clone, Copy, Debug)]
pub struct Schedule {
    pub base: Duration,
    pub cap: Duration,
}

impl Default for Schedule {
    fn default() -> Self {
        Self { base: Duration::from_secs(15), cap: Duration::from_secs(120) }
    }
}

impl Schedule {
    /// The next interval: back to `base` after a change, else half again, up to `cap`.
    pub fn next(&self, current: Duration, changed: bool) -> Duration {
        if changed {
            self.base
        } else {
            current
                .saturating_add(current.checked_div(2).unwrap_or_default())
                .clamp(self.base, self.cap)
        }
    }
}

/// Where a wait stands.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum State {
    Pending { done: usize, total: usize },
    Green { note: String },
    Red { note: String },
}

/// A pull request's state from its pull, its head's check runs and its combined status.
pub fn pr_state(pull: &Value, runs: &[Value], status: &Value, waited: Duration) -> State {
    if pull["merged"].as_bool() == Some(true) || !pull["merged_at"].is_null() {
        return State::Green { note: "merged".into() };
    }
    if pull["state"].as_str() == Some("closed") {
        return State::Red { note: "closed without merging".into() };
    }
    // Each check by its newest run: a cancel a newer run of the same check replaced is no red.
    let newest = crate::acpmux_mcp::pr::newest_runs(runs);
    let runs: Vec<Value> = newest.into_iter().cloned().collect();
    let runs = runs.as_slice();
    let completed = |r: &&Value| r["status"].as_str() == Some("completed");
    let cancelled = |r: &&Value| r["conclusion"].as_str() == Some("cancelled");
    let failing: Vec<&str> = runs
        .iter()
        .filter(|r| completed(r) && failed(&r["conclusion"]) && !cancelled(r))
        .filter_map(|r| r["name"].as_str())
        .collect();
    let cancelled_names: Vec<&str> = runs
        .iter()
        .filter(|r| completed(r) && cancelled(r))
        .filter_map(|r| r["name"].as_str())
        .collect();
    let statuses = status["statuses"].as_array().map_or(&[][..], Vec::as_slice);
    let failing_statuses: Vec<&str> = statuses
        .iter()
        .filter(|s| matches!(s["state"].as_str(), Some("failure" | "error")))
        .filter_map(|s| s["context"].as_str())
        .collect();
    if !failing.is_empty() || !failing_statuses.is_empty() {
        let names: Vec<&str> = failing.into_iter().chain(failing_statuses).collect();
        return State::Red { note: format!("failing: {}", names.join(", ")) };
    }
    let total = runs.len().saturating_add(statuses.len());
    let done =
        runs.iter().filter(|r| r["status"].as_str() == Some("completed")).count().saturating_add(
            statuses.iter().filter(|s| s["state"].as_str() != Some("pending")).count(),
        );
    if total == 0 {
        return if waited >= NO_CHECKS_GRACE {
            State::Green { note: "no checks on the head".into() }
        } else {
            State::Pending { done: 0, total: 0 }
        };
    }
    if done == total && !cancelled_names.is_empty() {
        return State::Red {
            note: format!("cancelled, no newer run: {}", cancelled_names.join(", ")),
        };
    }
    if done == total {
        State::Green { note: format!("{total} checks passed") }
    } else {
        State::Pending { done, total }
    }
}

/// A workflow run's state.
pub fn run_state(run: &Value) -> State {
    if run["status"].as_str() != Some("completed") {
        return State::Pending { done: 0, total: 1 };
    }
    let conclusion = run["conclusion"].as_str().unwrap_or("unknown");
    if failed(&run["conclusion"]) {
        State::Red { note: conclusion.into() }
    } else {
        State::Green { note: conclusion.into() }
    }
}

fn failed(conclusion: &Value) -> bool {
    matches!(
        conclusion.as_str(),
        Some("failure" | "timed_out" | "cancelled" | "action_required" | "startup_failure")
    )
}

/// What a rate-limited or throttled answer asks the wait to do.
pub fn throttle(
    status: u16,
    headers: &reqwest::header::HeaderMap,
    now_epoch: u64,
) -> Option<Duration> {
    let num = |name: &str| headers.get(name)?.to_str().ok()?.trim().parse::<u64>().ok();
    if let Some(secs) = num("retry-after") {
        return Some(Duration::from_secs(secs.max(1)));
    }
    if num("x-ratelimit-remaining") == Some(0) {
        let reset = num("x-ratelimit-reset").unwrap_or(now_epoch.saturating_add(60));
        return Some(Duration::from_secs(reset.saturating_sub(now_epoch).saturating_add(1)));
    }
    // A secondary limit with neither header: GitHub asks for at least a minute.
    matches!(status, 403 | 429).then_some(Duration::from_secs(60))
}

/// The shared conditional-read cache: one file per URL, `{etag, body}`.
pub struct Cache {
    dir: PathBuf,
}

impl Cache {
    pub fn new(dir: PathBuf) -> Self {
        Self { dir }
    }

    pub fn default_dir() -> Option<PathBuf> {
        Some(dirs::cache_dir()?.join("acpmux").join("ci-wait"))
    }

    fn path(&self, url: &str) -> PathBuf {
        let digest = Sha256::digest(url.as_bytes());
        let name: String = digest.iter().take(16).map(|b| format!("{b:02x}")).collect();
        self.dir.join(format!("{name}.json"))
    }

    pub fn get(&self, url: &str) -> Option<(String, Value)> {
        let entry: Value = serde_json::from_slice(&std::fs::read(self.path(url)).ok()?).ok()?;
        Some((entry.get("etag")?.as_str()?.to_owned(), entry.get("body")?.clone()))
    }

    /// Owner-only (an answer may be a private repository's), written whole through `home_fs`.
    pub fn put(&self, url: &str, etag: &str, body: &Value) {
        let entry = json!({"etag": etag, "body": body});
        let _ = crate::home_fs::write_json_private(&self.path(url), entry.to_string().as_bytes());
    }
}

/// Requests made, and how many GitHub answered from the ETag (free).
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct Counts {
    /// Requests this process sent to GitHub itself (the direct read).
    pub requests: u64,
    pub not_modified: u64,
    /// Reads the daemon answered (its poller's own counters say what GitHub charged for them).
    pub daemon: u64,
    /// Direct reads sent as `gh api` (no caller token): `gh` and anything wrapping it count them.
    pub gh: u64,
}

/// The daemon's `_acpmux/github/read`: a `repos/OWNER/REPO/...` path and `freshSecs` in, the
/// reply (`{data, poller}`) out. A function so a test can stand in for the daemon.
pub type DaemonRead =
    Arc<dyn Fn(Value) -> Pin<Box<dyn Future<Output = Result<Value>> + Send>> + Send + Sync>;

/// The daemon read over a connected client.
pub fn daemon_read(client: Arc<crate::client::Client>) -> DaemonRead {
    Arc::new(move |params| {
        let client = client.clone();
        Box::pin(async move { client.request(crate::rpc::method::MUX_GITHUB_READ, params).await })
    })
}

/// One reader of the GitHub REST API with the shared cache.
pub struct Reader {
    http: reqwest::Client,
    api: String,
    /// The direct read's token: the caller's `GH_TOKEN` or `GITHUB_TOKEN`, read when a read first
    /// goes direct. None then: the direct read is `gh api` ([`Reader::gh_get`]).
    token: Option<String>,
    cache: Cache,
    /// The daemon's read, while it answers; gone after a refusal that is not a spent budget.
    daemon: Option<DaemonRead>,
    /// The bound on each daemon read ([`REQUEST_TIMEOUT`]; a test shortens it).
    daemon_timeout: Duration,
    /// GitHub 403s from the daemon in a row ([`DAEMON_FORBIDDEN_LIMIT`]).
    forbidden: u32,
    /// The last body each daemon-read path gave this wait, to tell a change.
    seen: HashMap<String, Value>,
    pub counts: Counts,
    /// The last `x-ratelimit-remaining` GitHub sent.
    pub remaining: Option<u64>,
    /// The failing check runs of the last look at a pull request.
    pub failing: Vec<Value>,
}

/// What a daemon read gives the look.
enum DaemonAnswer {
    Read(Read),
    /// Read this one directly, and every later one: the daemon did not answer it.
    Direct(String),
    /// End the wait with this refusal: a direct read with the same login would get it too.
    Fail(String),
}

/// A read's outcome: the body and whether it changed, or how long to back off.
enum Read {
    Body { body: Value, changed: bool },
    Throttled(Duration),
}

impl Reader {
    pub fn new(api: String, token: String, cache: Cache) -> Result<Self> {
        let _ = rustls::crypto::ring::default_provider().install_default();
        let http = crate::happy_dial::http_client()
            .timeout(REQUEST_TIMEOUT)
            .user_agent(concat!("acpmux-ci-wait/", env!("CARGO_PKG_VERSION")))
            .build()?;
        Ok(Self {
            http,
            api,
            token: Some(token),
            cache,
            daemon: None,
            daemon_timeout: REQUEST_TIMEOUT,
            forbidden: 0,
            seen: HashMap::new(),
            counts: Counts::default(),
            remaining: None,
            failing: Vec::new(),
        })
    }

    /// A reader whose reads go through the daemon first; the direct read is the fallback, with the
    /// caller's env token or else through `gh api`.
    pub fn with_daemon(api: String, cache: Cache, daemon: DaemonRead) -> Result<Self> {
        let mut reader = Self::new(api, String::new(), cache)?;
        reader.token = None;
        reader.daemon = Some(daemon);
        Ok(reader)
    }

    async fn get(&mut self, path: &str) -> Result<Read> {
        if let Some(daemon) = self.daemon.clone() {
            match self.daemon_get(&daemon, path).await {
                DaemonAnswer::Read(read) => return Ok(read),
                DaemonAnswer::Direct(why) => {
                    eprintln!("acpmux ci wait: reading GitHub directly: {why}");
                    self.daemon = None;
                }
                DaemonAnswer::Fail(why) => return Err(anyhow!(why)),
            }
        }
        self.direct_get(path).await
    }

    /// One read through the daemon's poller. Its budget spent: back off (the wait's own
    /// interval, or the retry it names), never past it to the person's token. Anything else it
    /// refused, or no answer: the direct read.
    async fn daemon_get(&mut self, daemon: &DaemonRead, path: &str) -> DaemonAnswer {
        let params = json!({"path": path.trim_start_matches('/'), "freshSecs": DAEMON_FRESH_SECS});
        // Every daemon read is bounded like a direct request: `ci wait` is no one-shot call, so the
        // client's own call has no deadline, and a wedged daemon would hold the wait past --timeout.
        let reply = match tokio::time::timeout(self.daemon_timeout, daemon(params)).await {
            Ok(Ok(reply)) => reply,
            Err(_) => {
                return DaemonAnswer::Direct(format!(
                    "the daemon did not answer {path} within {}s",
                    self.daemon_timeout.as_secs()
                ));
            }
            Ok(Err(e)) => {
                let text = e.to_string();
                if let Some(wait) = daemon_backoff(&text) {
                    self.forbidden = 0;
                    return DaemonAnswer::Read(Read::Throttled(wait));
                }
                // GitHub's own limit, met by the daemon's login: back off as for a spent budget,
                // never past it onto the caller's token (the same login, the same limit).
                match daemon_limit_status(&text) {
                    Some(429) => {
                        self.forbidden = 0;
                        return DaemonAnswer::Read(Read::Throttled(DAEMON_SPENT_BACKOFF));
                    }
                    Some(_) => {
                        self.forbidden = self.forbidden.saturating_add(1);
                        if self.forbidden >= DAEMON_FORBIDDEN_LIMIT {
                            return DaemonAnswer::Fail(format!(
                                "{text} ({} times in a row; the daemon reads with this machine's own \
                                 GitHub login, so a direct read would be refused too)",
                                self.forbidden
                            ));
                        }
                        return DaemonAnswer::Read(Read::Throttled(DAEMON_SPENT_BACKOFF));
                    }
                    None => {}
                }
                return DaemonAnswer::Direct(format!("the daemon did not read {path}: {text}"));
            }
        };
        self.forbidden = 0;
        self.counts.daemon = self.counts.daemon.saturating_add(1);
        let body = reply.get("data").cloned().unwrap_or(Value::Null);
        let changed = self.seen.get(path) != Some(&body);
        self.seen.insert(path.to_owned(), body.clone());
        DaemonAnswer::Read(Read::Body { body, changed })
    }

    async fn direct_get(&mut self, path: &str) -> Result<Read> {
        if self.token.is_none() {
            self.token = env_token();
        }
        let Some(token) = self.token.clone() else {
            return self.gh_get(path).await;
        };
        let url = format!("{}{path}", self.api);
        let cached = self.cache.get(&url);
        let mut request = self
            .http
            .get(&url)
            .bearer_auth(&token)
            .header("accept", "application/vnd.github+json")
            .header("x-github-api-version", "2022-11-28");
        if let Some((etag, _)) = &cached {
            request = request.header("if-none-match", etag);
        }
        let response = request.send().await.with_context(|| format!("GET {path}"))?;
        self.counts.requests = self.counts.requests.saturating_add(1);
        let status = response.status().as_u16();
        let headers = response.headers().clone();
        if let Some(left) =
            headers.get("x-ratelimit-remaining").and_then(|v| v.to_str().ok()?.parse::<u64>().ok())
        {
            self.remaining = Some(left);
        }
        if status == 304 {
            self.counts.not_modified = self.counts.not_modified.saturating_add(1);
            let (_, body) = cached.ok_or_else(|| anyhow!("GET {path}: 304 with nothing cached"))?;
            return Ok(Read::Body { body, changed: false });
        }
        if matches!(status, 403 | 429) {
            let now = std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .map_or(0, |d| d.as_secs());
            if let Some(wait) = throttle(status, &headers, now)
                && (status == 429
                    || headers.contains_key("retry-after")
                    || headers.get("x-ratelimit-remaining").is_some_and(|v| v == "0")
                    || is_secondary_limit(&response.text().await.unwrap_or_default()))
            {
                return Ok(Read::Throttled(wait));
            }
            bail!("GET {path}: {status}: check the token's access to this repository");
        }
        if !(200..300).contains(&status) {
            let text = response.text().await.unwrap_or_default();
            bail!("GET {path}: {status}: {}", text.chars().take(200).collect::<String>());
        }
        let body: Value = response.json().await.with_context(|| format!("GET {path}: body"))?;
        if let Some(etag) = headers.get("etag").and_then(|v| v.to_str().ok()) {
            self.cache.put(&url, etag, &body);
        }
        let changed = cached.is_none_or(|(_, old)| old != body);
        Ok(Read::Body { body, changed })
    }

    /// The direct read with no caller token: `gh api PATH`, so the `gh` on PATH (a quota shim that
    /// routes it onto an App and counts it, or the person's own `gh`) makes the call. A refusal
    /// for a limit (GitHub's, or a shim's) backs off like a spent daemon budget.
    async fn gh_get(&mut self, path: &str) -> Result<Read> {
        let mut args = vec!["api".to_owned()];
        if let Some(host) = gh_hostname(&self.api) {
            args.extend(["--hostname".to_owned(), host]);
        }
        args.extend([
            path.trim_start_matches('/').to_owned(),
            "-H".to_owned(),
            "Accept: application/vnd.github+json".to_owned(),
        ]);
        let mut command = tokio::process::Command::new("gh");
        command
            .args(&args)
            .stdin(std::process::Stdio::null())
            .stdout(std::process::Stdio::piped())
            .stderr(std::process::Stdio::piped())
            .kill_on_drop(true);
        let output = tokio::time::timeout(REQUEST_TIMEOUT, command.output())
            .await
            .map_err(|_| anyhow!("gh api {path}: no answer within {}s", REQUEST_TIMEOUT.as_secs()))?
            .with_context(|| {
                format!("gh api {path}: run `gh` (sign in with `gh auth login`, or set GH_TOKEN)")
            })?;
        self.counts.gh = self.counts.gh.saturating_add(1);
        if !output.status.success() {
            let text = String::from_utf8_lossy(&output.stderr).to_string();
            let lower = text.to_ascii_lowercase();
            if lower.contains("rate limit")
                || lower.contains("gh-quota: refused")
                || is_secondary_limit(&lower)
            {
                return Ok(Read::Throttled(daemon_backoff(&text).unwrap_or(DAEMON_SPENT_BACKOFF)));
            }
            bail!("gh api {path}: {}", text.trim().chars().take(200).collect::<String>());
        }
        let body: Value = serde_json::from_slice(&output.stdout)
            .with_context(|| format!("gh api {path}: body"))?;
        let changed = self.seen.get(path) != Some(&body);
        self.seen.insert(path.to_owned(), body.clone());
        Ok(Read::Body { body, changed })
    }
}

/// The `--hostname` a `gh api` call needs for API: none for api.github.com, else the named
/// API's host (GitHub Enterprise: `https://HOST/api/v3`).
fn gh_hostname(api: &str) -> Option<String> {
    let host = api.split_once("://").map_or(api, |(_, rest)| rest).split('/').next()?;
    (!host.is_empty() && host != "api.github.com").then(|| host.to_owned())
}

/// How long to wait when the daemon refused a read because this machine's GitHub budget is spent
/// (`pr_poller::Poller::get`: "... budget is spent ... (retry after Ns)"); `None` for any other
/// refusal, which the direct read takes.
fn daemon_backoff(text: &str) -> Option<Duration> {
    if !text.contains("budget is spent") {
        return None;
    }
    let secs = text
        // retry-prompt-ok: parses the daemon's own refusal text for its back-off; nothing here is shown to a person
        .split("retry after ")
        .nth(1)
        .and_then(|rest| rest.split('s').next())
        .and_then(|n| n.trim().parse::<u64>().ok());
    Some(secs.map_or(DAEMON_SPENT_BACKOFF, |s| Duration::from_secs(s.max(1))))
}

/// The GitHub status of a daemon refusal that is a limit or a refusal of the login itself
/// (`pr_poller`: "GitHub answered HTTP 403 ..."): 403 or 429, else `None`.
fn daemon_limit_status(text: &str) -> Option<u16> {
    [403u16, 429].into_iter().find(|status| text.contains(&format!("HTTP {status}")))
}

fn is_secondary_limit(text: &str) -> bool {
    text.contains("secondary rate limit") || text.contains("abuse")
}

/// One look at the target: its state and whether anything changed since the last look, or how
/// long GitHub asked the wait to back off.
async fn look(
    reader: &mut Reader,
    repo: &str,
    kind: Kind,
    id: &str,
    waited: Duration,
) -> Result<Result<(State, bool, Option<String>), Duration>> {
    // One read; a throttle ends the look with GitHub's backoff.
    macro_rules! read {
        ($path:expr, $changed:ident) => {
            match reader.get(&$path).await? {
                Read::Body { body, changed } => {
                    $changed |= changed;
                    body
                }
                Read::Throttled(wait) => return Ok(Err(wait)),
            }
        };
    }
    let mut changed = false;
    if kind == Kind::Run {
        let run = read!(format!("/repos/{repo}/actions/runs/{id}"), changed);
        return Ok(Ok((run_state(&run), changed, None)));
    }
    let pull = read!(format!("/repos/{repo}/pulls/{id}"), changed);
    let sha = pull
        .pointer("/head/sha")
        .and_then(Value::as_str)
        .ok_or_else(|| anyhow!("pull {id} has no head"))?
        .to_owned();
    if pull.get("state").and_then(Value::as_str) == Some("closed") {
        return Ok(Ok((pr_state(&pull, &[], &Value::Null, waited), changed, Some(sha))));
    }
    let mut runs = Vec::new();
    for page in 1..=MAX_PAGES {
        let body = read!(
            format!("/repos/{repo}/commits/{sha}/check-runs?per_page=100&page={page}"),
            changed
        );
        let total = body.get("total_count").and_then(Value::as_u64).unwrap_or(0);
        let page_runs = body.get("check_runs").and_then(Value::as_array);
        runs.extend(page_runs.cloned().unwrap_or_default());
        if runs.len() as u64 >= total || page_runs.is_none_or(Vec::is_empty) {
            break;
        }
    }
    let status = read!(format!("/repos/{repo}/commits/{sha}/status"), changed);
    reader.failing = crate::acpmux_mcp::pr::newest_runs(&runs)
        .into_iter()
        .filter(|r| {
            r["status"].as_str() == Some("completed")
                && failed(&r["conclusion"])
                && r["conclusion"].as_str() != Some("cancelled")
        })
        .cloned()
        .collect();
    Ok(Ok((pr_state(&pull, &runs, &status, waited), changed, Some(sha))))
}

/// The whole wait, with its schedule; `run` gives it the real one.
pub async fn wait(
    reader: &mut Reader,
    repo: &str,
    kind: Kind,
    id: &str,
    deadline: Duration,
    schedule: Schedule,
) -> Result<(State, Option<String>)> {
    let start = Instant::now();
    let mut interval = schedule.base;
    let mut last: Option<(State, Option<String>)> = None;
    loop {
        let waited = start.elapsed();
        let pause = match look(reader, repo, kind, id, waited).await? {
            Ok((state, changed, sha)) => {
                if !matches!(state, State::Pending { .. }) {
                    return Ok((state, sha));
                }
                if changed && let State::Pending { done, total } = &state {
                    eprintln!("acpmux ci wait: {kind:?} {id}: {done}/{total} checks done");
                }
                last = Some((state, sha));
                interval = schedule.next(interval, changed);
                if reader.remaining.is_some_and(|r| r < LOW_WATER) {
                    interval.max(LOW_WATER_INTERVAL)
                } else {
                    interval
                }
            }
            Err(backoff) => {
                eprintln!(
                    "acpmux ci wait: GitHub asked to slow down; waiting {}s",
                    backoff.as_secs()
                );
                backoff
            }
        };
        let left = deadline.saturating_sub(start.elapsed());
        if left.is_zero() || pause >= left {
            if !left.is_zero() {
                tokio::time::sleep(left).await;
            }
            let (state, sha) = last.unwrap_or((State::Pending { done: 0, total: 0 }, None));
            let seen = match &state {
                State::Pending { done, total } => format!("{done}/{total} checks done"),
                _ => String::new(),
            };
            let at = sha
                .as_deref()
                .map(|s| format!(" at {}", s.get(..12).unwrap_or(s)))
                .unwrap_or_default();
            return Err(AppError::timeout(format!(
                "{} {id}{at}: still pending after {}s ({seen}); wait again with a longer --timeout or look at the run",
                kind_name(kind),
                deadline.as_secs()
            ))
            .into());
        }
        tokio::time::sleep(pause).await;
    }
}

/// What a red wait names (`ci_wait_failed.rs`). Best effort: a read that fails or is throttled
/// leaves the check without its step.
pub async fn failures(
    reader: &mut Reader,
    repo: &str,
    kind: Kind,
    id: &str,
) -> Vec<failed::Failure> {
    if kind == Kind::Run {
        let path = format!("/repos/{repo}/actions/runs/{id}/jobs?filter=latest&per_page=100");
        return match reader.get(&path).await {
            Ok(Read::Body { body, .. }) => failed::of_run(&body),
            _ => Vec::new(),
        };
    }
    let mut named = Vec::new();
    for run in reader.failing.clone() {
        let mut failure = failed::of_check(&run);
        if named.len() < failed::MAX_NAMED
            && let Some(job) = failed::job_id(&run)
            && let Ok(Read::Body { body, .. }) =
                reader.get(&format!("/repos/{repo}/actions/jobs/{job}")).await
        {
            failure.step = failed::failed_step(&body);
        }
        named.push(failure);
    }
    named
}

/// `acpmux wait pr N` and `acpmux wait run ID` are `ci wait`: whether the words after `wait`
/// ask for one. A session named `pr` or `run` is still waited on when no target follows.
pub fn wait_alias(after_wait: &[&str]) -> bool {
    matches!(after_wait, [kind, target, ..]
        if matches!(*kind, "pr" | "run") && split_target(target).is_some())
}

/// A target's repository and number: `N`, `#N`, `OWNER/REPO#N` or `OWNER/REPO/N`.
pub fn split_target(target: &str) -> Option<(Option<String>, String)> {
    let digits = |s: &str| !s.is_empty() && s.chars().all(|c| c.is_ascii_digit());
    let bare = target.trim_start_matches('#');
    if digits(bare) {
        return Some((None, bare.to_owned()));
    }
    let (repo, id) = target.rsplit_once('#').or_else(|| target.rsplit_once('/'))?;
    (valid_repo(repo) && digits(id)).then(|| (Some(repo.to_owned()), id.to_owned()))
}

fn kind_name(kind: Kind) -> &'static str {
    match kind {
        Kind::Pr => "pr",
        Kind::Run => "run",
    }
}

/// OWNER/REPO from a GitHub remote URL (`https://github.com/o/r(.git)`, `git@github.com:o/r.git`,
/// `ssh://git@github.com/o/r`).
pub fn repo_from_remote(url: &str) -> Option<String> {
    let url = url.trim();
    let rest = url
        .strip_prefix("git@github.com:")
        .or_else(|| url.split_once("github.com/").map(|(_, r)| r))?;
    let rest = rest.trim_end_matches('/').trim_end_matches(".git");
    let mut parts = rest.split('/');
    let (owner, name) = (parts.next()?, parts.next()?);
    (!owner.is_empty() && !name.is_empty() && parts.next().is_none())
        .then(|| format!("{owner}/{name}"))
}

fn valid_repo(repo: &str) -> bool {
    let mut parts = repo.split('/');
    let ok = |p: Option<&str>| {
        p.is_some_and(|p| {
            !p.is_empty()
                && p.chars().all(|c| c.is_ascii_alphanumeric() || matches!(c, '-' | '_' | '.'))
        })
    };
    ok(parts.next()) && ok(parts.next()) && parts.next().is_none()
}

/// PROGRAM's trimmed stdout when it succeeds within 10 s (`github_status::from_gh`'s pattern).
async fn run_bounded(program: &str, args: &[&str], dir: Option<&Path>) -> Option<String> {
    use std::process::Stdio;
    let mut command = tokio::process::Command::new(program);
    command.args(args).stdin(Stdio::null()).stdout(Stdio::piped()).stderr(Stdio::null());
    command.kill_on_drop(true);
    if let Some(dir) = dir {
        command.current_dir(dir);
    }
    let output =
        tokio::time::timeout(Duration::from_secs(10), command.output()).await.ok()?.ok()?;
    output.status.success().then(|| String::from_utf8_lossy(&output.stdout).trim().to_owned())
}

/// The caller's own token (`GH_TOKEN`, else `GITHUB_TOKEN`). Never `gh auth token`: with none,
/// the direct read goes through `gh` itself ([`Reader::gh_get`]).
fn env_token() -> Option<String> {
    ["GH_TOKEN", "GITHUB_TOKEN"]
        .into_iter()
        .filter_map(|name| std::env::var(name).ok())
        .map(|value| value.trim().to_owned())
        .find(|value| !value.is_empty())
}

pub async fn run(cmd: CiCmd, json_out: bool) -> Result<()> {
    let CiCmd::Wait(args) = cmd;
    if args.timeout == 0 {
        return Err(AppError::usage("--timeout must be more than 0 seconds").into());
    }
    let (named_repo, id) = split_target(&args.id)
        .ok_or_else(|| AppError::usage(format!("{:?} is not a number or OWNER/REPO#N", args.id)))?;
    let repo = match args.repo.or(named_repo) {
        Some(repo) => repo,
        None => run_bounded("git", &["config", "--get", "remote.origin.url"], Some(Path::new(".")))
            .await
            .as_deref()
            .and_then(repo_from_remote)
            .ok_or_else(|| AppError::usage("no GitHub `origin` here: pass --repo OWNER/REPO"))?,
    };
    if !valid_repo(&repo) {
        return Err(AppError::usage(format!("{repo:?} is not OWNER/REPO")).into());
    }
    let named_api = std::env::var("GITHUB_API_URL").ok().filter(|u| !u.is_empty());
    let api = api_url(named_api.clone());
    let cache = Cache::new(Cache::default_dir().ok_or_else(|| anyhow!("no cache folder"))?);
    let api = api.trim_end_matches('/').to_owned();
    // The daemon reads github.com only; a named API (GitHub Enterprise) reads directly.
    let daemon = match named_api {
        Some(_) => None,
        None => tokio::time::timeout(DAEMON_CONNECT_TIMEOUT, crate::daemon::connect_running())
            .await
            .ok()
            .and_then(|connected| connected.ok())
            .map(daemon_read),
    };
    let mut reader = match daemon {
        Some(daemon) => Reader::with_daemon(api, cache, daemon)?,
        None => {
            let mut reader = Reader::new(api, String::new(), cache)?;
            reader.token = env_token();
            reader
        }
    };
    let started = Instant::now();
    let outcome = wait(
        &mut reader,
        &repo,
        args.kind,
        &id,
        Duration::from_secs(args.timeout),
        Schedule::default(),
    )
    .await;
    let (state, sha) = outcome?;
    let failures = if matches!(state, State::Red { .. }) {
        failures(&mut reader, &repo, args.kind, &id).await
    } else {
        Vec::new()
    };
    let counts = reader.counts;
    let (verdict, note) = match &state {
        State::Green { note } => ("green", note.as_str()),
        State::Red { note } => ("red", note.as_str()),
        // `wait` returns only a finished state; a pending one reads as the timeout it would be.
        State::Pending { .. } => ("pending", "not finished"),
    };
    if json_out {
        print_json(&json!({
            "repo": repo, "kind": kind_name(args.kind), "id": id, "sha": sha, "verdict": verdict,
            "note": note, "failed": failures.iter().map(failed::Failure::json).collect::<Vec<_>>(),
            "waitedSecs": started.elapsed().as_secs(),
            "requests": counts.requests, "notModified": counts.not_modified,
            "daemonReads": counts.daemon, "ghReads": counts.gh,
        }));
    } else {
        let at =
            sha.as_deref().map(|s| format!(" at {}", s.get(..12).unwrap_or(s))).unwrap_or_default();
        println!(
            "{repo} {} {id}{at}: {verdict}: {note} ({} reads through the daemon, {} through gh, {} direct requests, {} answered free by ETag)",
            kind_name(args.kind),
            counts.daemon,
            counts.gh,
            counts.requests,
            counts.not_modified
        );
        for failure in &failures {
            let url = failure.url.as_deref().map(|u| format!(" {u}")).unwrap_or_default();
            println!("failed: {}{url}", failure.line());
        }
    }
    let what = format!("{repo} {} {id}: {note}", kind_name(args.kind));
    match verdict {
        "red" => Err(AppError::new(Code::Runtime, "ci_red", what).into()),
        "pending" => Err(AppError::timeout(what).into()),
        _ => Ok(()),
    }
}

/// The GitHub API origin: `GITHUB_API_URL` when set, else github.com's.
fn api_url(named: Option<String>) -> String {
    named
        .filter(|u| !u.is_empty())
        // The person named this host (GITHUB_API_URL); a redirect off it is still checked.
        .inspect(|u| cmux_egress::allow_named(u))
        .unwrap_or_else(|| "https://api.github.com".into())
}

#[path = "ci_wait_failed.rs"]
pub mod failed;

#[cfg(all(test, acpmux_tests_cli))]
#[path = "ci_wait_tests.rs"]
mod tests;
