//! `acpmux gh-read PATH`: one GitHub read of a `repos/OWNER/REPO/...` path through the daemon's
//! one poller per machine (`_acpmux/github/read`, `pr_poller::Poller::get`), so N agents reading
//! one run, issue or file within `--fresh` cost one GitHub call, and a re-read is a conditional
//! request a 304 answers for free.
//!
//! Prints the body as JSON; `--json` prints `{data, poller}` (where it came from, its age, the
//! budget). A stale answer (the budget spent, or GitHub failing) prints with its note on stderr.
//! A refusal (no kept answer, a 4xx) exits non-zero with GitHub's or the budget's reason.
//!
//! For a `gh` wrapper that answers repository reads here before its own path (the fleet's
//! gh-quota-shim did this through `gh_quota.py check`, one Python run per read):
//! - `--written-marks FILE` reads fresh when a write touched the repo inside the window;
//! - `--strict` exits [`NOT_AN_ANSWER`], printing nothing on stdout, for a stale answer or an
//!   empty body, so the wrapper reads the usual way instead of passing on `null`;
//! - `--compact` prints the body as `gh api` does (one line of compact JSON);
//! - `--log FILE --caller NAME` appends one JSON line per answered read, naming who asked.

use crate::cli::output::print_json;
use crate::daemon::connect;
use crate::rpc::method;
use anyhow::Result;
use serde_json::{Value, json};
use std::io::Write as _;
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

/// `--strict`'s exit code when the daemon had no answer to give: the caller reads its own way.
pub const NOT_AN_ANSWER: i32 = 3;
/// The window `--written-marks` uses when the call names no `--fresh` (the daemon's default).
const DEFAULT_FRESH_SECS: u64 = 30;
/// A marks file past this is not read (it is one small object).
const MARKS_MAX_BYTES: u64 = 1 << 20;
/// How long an append waits for the log's lock before the line is dropped (never the read).
// timeout: a caller-log append only; past it the line is dropped, never the read (`append_log`).
const LOG_LOCK_WAIT: Duration = Duration::from_millis(250);
/// The whole read's deadline: connect, the daemon's answer, printing. A kept answer takes
/// milliseconds and a fresh one a GitHub round trip; callers give up
/// at 10 s, so past this nobody is waiting for the answer (RFD 0278: the call carries
/// its bound). Hundreds of gh-reads whose callers had been stopped once sat for hours with no
/// bound of their own.
// timeout: one gh-read, end to end; past it the read refuses (`--strict`: exit 3) and exits.
pub(crate) const READ_DEADLINE: Duration = Duration::from_secs(20);
/// The longest caller, id or cwd a log line keeps.
const LOG_FIELD_MAX: usize = 300;

#[derive(clap::Args, Debug)]
pub struct GhReadArgs {
    /// `repos/OWNER/REPO/...`, with its query (`repos/o/r/actions/runs/1/jobs?per_page=100`).
    pub path: String,
    /// The oldest kept answer, in seconds, that may answer instead of a read (at most 3600).
    #[arg(long)]
    pub fresh: Option<u64>,
    /// A JSON object `{"OWNER/REPO" or "*": unix seconds}` of when a write last touched each
    /// repository; a mark for this path's repository (or `*`) inside the window reads fresh.
    #[arg(long, value_name = "FILE")]
    pub written_marks: Option<PathBuf>,
    /// Exit 3 with nothing on stdout, instead of printing a stale answer or an empty body.
    #[arg(long)]
    pub strict: bool,
    /// Print the body as one line of compact JSON, as `gh api` does.
    #[arg(long)]
    pub compact: bool,
    /// Append one JSON line per answered read to FILE (a calls log; its `STEM.lock` is shared).
    #[arg(long, value_name = "FILE")]
    pub log: Option<PathBuf>,
    /// Who asked, for `--log` (`session:NAME` or `tool:NAME`).
    #[arg(long, requires = "log")]
    pub caller: Option<String>,
    /// The caller's id for this call, for `--log` (pairs the line with the caller's own).
    #[arg(long, requires = "log")]
    pub id: Option<String>,
}

pub async fn run(args: GhReadArgs, json_out: bool) -> Result<()> {
    // A read nobody waits for is no read: once the caller is gone (stopped by PID, so this
    // process is reparented), exit, instead of holding a daemon slot and a process for hours.
    crate::parent_watch::exit_with_parent();
    let strict = args.strict;
    let refused = match within(READ_DEADLINE, answer(args, json_out)).await {
        Ok(None) => return Ok(()),
        Ok(Some(why)) => why,
        Err(e) if strict => e.to_string(),
        Err(e) => return Err(e),
    };
    // The CLI's exit path for a status of its own: the reason on stderr, stdout empty.
    let refusal = crate::cli::errors::AppError::new(
        crate::cli::errors::Code::Timeout,
        "gh_read_not_an_answer",
        format!("gh-read: {refused}"),
    )
    .with_exit(NOT_AN_ANSWER);
    crate::cli::errors::exit_with(&refusal.into(), json_out)
}

/// FUT's result, or an error once DEADLINE passes; FUT is dropped there, so whatever it waits on
/// (the daemon's socket, a child it spawned with `kill_on_drop`) is let go with it.
pub(crate) async fn within<T>(
    deadline: Duration,
    fut: impl std::future::Future<Output = Result<T>>,
) -> Result<T> {
    tokio::time::timeout(deadline, fut)
        .await
        .unwrap_or_else(|_| Err(anyhow::anyhow!("no answer within {}s", deadline.as_secs_f32())))
}

/// Prints and logs the answer; `Some(why)` is `--strict`'s refusal, with nothing printed.
async fn answer(args: GhReadArgs, json_out: bool) -> Result<Option<String>> {
    let started = Instant::now();
    let now = unix_now();
    let mut fresh = args.fresh;
    if let Some(file) = &args.written_marks {
        let window = args.fresh.unwrap_or(DEFAULT_FRESH_SECS);
        if written_within(&args.path, &read_marks(file), window, now) {
            fresh = Some(0);
        }
    }
    let client = connect(true).await?;
    let mut params = json!({"path": args.path});
    if let (Some(fresh), Some(p)) = (fresh, params.as_object_mut()) {
        p.insert("freshSecs".to_owned(), json!(fresh));
    }
    let reply = client.request(method::MUX_GITHUB_READ, params).await?;
    let poller = reply.get("poller").cloned().unwrap_or(Value::Null);
    let data = reply.get("data").unwrap_or(&Value::Null);
    let stale = poller.get("source").and_then(Value::as_str) == Some("stale");
    if args.strict
        && let Some(why) = not_an_answer(data, &poller)
    {
        return Ok(Some(why));
    }
    if json_out {
        print_json(&reply);
    } else {
        if stale {
            let age = poller.get("ageSecs").and_then(Value::as_u64).unwrap_or(0);
            let note = poller.get("note").and_then(Value::as_str).unwrap_or("not refreshed");
            eprintln!("gh-read: stale answer, {age}s old: {note}");
        }
        if args.compact {
            let mut out = std::io::stdout().lock();
            let _ = writeln!(out, "{}", serde_json::to_string(data).unwrap_or_default());
            let _ = out.flush();
        } else {
            print_json(data);
        }
    }
    if let Some(file) = &args.log {
        let cwd =
            std::env::current_dir().map(|p| p.to_string_lossy().into_owned()).unwrap_or_default();
        let ctx = LogContext {
            caller: args.caller.as_deref().unwrap_or(""),
            id: args.id.as_deref(),
            cwd: &cwd,
            session: &session_of(|k| std::env::var(k).ok()),
        };
        append_log(file, &log_line(&args.path, &poller, &ctx, now, started.elapsed()));
    }
    Ok(None)
}

/// Why a reply is no answer for a `--strict` caller: a stale body (it asked for one inside its
/// window and the daemon could not read it), or no body (GitHub answers a repository GET with
/// an object or a list, so `null` is the daemon having none, never GitHub's answer).
pub(crate) fn not_an_answer(data: &Value, poller: &Value) -> Option<String> {
    if poller.get("source").and_then(Value::as_str) == Some("stale") {
        let age = poller.get("ageSecs").and_then(Value::as_u64).unwrap_or(0);
        let note = poller.get("note").and_then(Value::as_str).unwrap_or("not refreshed");
        return Some(format!("only a stale answer, {age}s old: {note}"));
    }
    data.is_null().then(|| "no body in the reply".to_owned())
}

/// `OWNER/REPO` (lowercased) of a `repos/OWNER/REPO/...` path, or None.
pub(crate) fn repo_of_path(path: &str) -> Option<String> {
    let path = path.trim();
    let path = path.strip_prefix("https://api.github.com/").unwrap_or(path);
    let rest = path.trim_start_matches('/').strip_prefix("repos/")?;
    let mut parts = rest.splitn(3, '/');
    match (parts.next(), parts.next()) {
        (Some(owner), Some(repo)) if !owner.is_empty() && !repo.is_empty() => {
            let repo = repo.split(['?', '#']).next().unwrap_or(repo);
            Some(format!("{owner}/{repo}").to_ascii_lowercase())
        }
        _ => None,
    }
}

/// The marks file's object, or `{}` when it is missing, too big or not one.
fn read_marks(file: &Path) -> Value {
    let small = std::fs::metadata(file).is_ok_and(|m| m.len() <= MARKS_MAX_BYTES);
    let text =
        if small { std::fs::read_to_string(file).unwrap_or_default() } else { String::new() };
    serde_json::from_str::<Value>(&text).ok().filter(Value::is_object).unwrap_or_else(|| json!({}))
}

/// Whether a mark for PATH's repository, or `*`, is no more than WINDOW seconds before NOW.
/// A window of 0 asks for a read anyway, so no mark changes it.
pub(crate) fn written_within(path: &str, marks: &Value, window: u64, now: f64) -> bool {
    if window == 0 {
        return false;
    }
    let mark = |k: &str| marks.get(k).and_then(Value::as_f64);
    let latest = repo_of_path(path).and_then(|r| {
        marks
            .as_object()
            .and_then(|o| o.iter().find(|(k, _)| k.eq_ignore_ascii_case(&r)))
            .and_then(|(_, v)| v.as_f64())
    });
    let latest = match (latest, mark("*")) {
        (Some(a), Some(b)) => a.max(b),
        (a, b) => a.or(b).unwrap_or(f64::NEG_INFINITY),
    };
    #[allow(clippy::cast_precision_loss)] // a window is at most an hour of seconds
    let window = window as f64;
    now - latest <= window
}

fn unix_now() -> f64 {
    SystemTime::now().duration_since(UNIX_EPOCH).map_or(0.0, |d| d.as_secs_f64())
}

/// The environment a caller's session is named by, first set wins (as the fleet shim reads it).
const SESSION_KEYS: [&str; 6] = [
    "ACPMUX_SESSION_NAME",
    "ACPMUX_SESSION_ID",
    "CMUX_AGENT_SESSION",
    "CLAUDE_SESSION_ID",
    "CODEX_THREAD_ID",
    "CLAUDE_CODE_SESSION_ID",
];

pub(crate) fn session_of(get: impl Fn(&str) -> Option<String>) -> String {
    SESSION_KEYS.iter().find_map(|k| get(k).filter(|v| !v.is_empty())).unwrap_or_default()
}

#[cfg_attr(test, derive(Default))]
pub(crate) struct LogContext<'a> {
    pub caller: &'a str,
    pub id: Option<&'a str>,
    pub cwd: &'a str,
    pub session: &'a str,
}

fn clip(s: &str) -> String {
    s.chars().filter(|c| !c.is_control()).take(LOG_FIELD_MAX).collect()
}

/// One calls-log line for an answered read: who asked, what, and that it sent nothing on the
/// caller's account (`charged: false`, `via: acpmux`); the poller's source and age say whether
/// the daemon read GitHub for it.
pub(crate) fn log_line(
    path: &str,
    poller: &Value,
    ctx: &LogContext<'_>,
    now: f64,
    took: Duration,
) -> Value {
    let mut line = json!({
        "at": (now * 1000.0).round() / 1000.0,
        "caller": clip(ctx.caller),
        "cwd": clip(ctx.cwd),
        "session": clip(ctx.session),
        "call": format!("api {}", clip(path)),
        "method": "GET",
        "ok": true,
        "charged": false,
        "via": "acpmux",
        "ms": u64::try_from(took.as_millis()).unwrap_or(u64::MAX),
    });
    if let Some(obj) = line.as_object_mut() {
        if let Some(id) = ctx.id.filter(|i| !i.is_empty()) {
            obj.insert("id".to_owned(), json!(clip(id)));
        }
        if let Some(repo) = repo_of_path(path) {
            obj.insert("repo".to_owned(), json!(repo));
        }
        if let Some(source) = poller.get("source").and_then(Value::as_str) {
            obj.insert("source".to_owned(), json!(source));
        }
        if let Some(age) = poller.get("ageSecs").and_then(Value::as_u64) {
            obj.insert("age".to_owned(), json!(age));
        }
    }
    line
}

/// Appends LINE to FILE as one write, holding `STEM.lock` shared, so a writer that cuts the log
/// (holding it alone) never has this line land in the file it is replacing. Best effort: a lock
/// held past [`LOG_LOCK_WAIT`], or any I/O error, drops the line, never the read.
pub(crate) fn append_log(file: &Path, line: &Value) {
    use cmux_file_lock::{FileLock, Kind};
    let stem = file.file_stem().map(|s| s.to_string_lossy().into_owned()).unwrap_or_default();
    let lock_path = file.with_file_name(format!("{stem}.lock"));
    let Ok(lock) = std::fs::OpenOptions::new().create(true).append(true).open(&lock_path) else {
        return;
    };
    let Ok(_held) =
        FileLock::take_within(lock, Kind::Shared, LOG_LOCK_WAIT, Duration::from_millis(10))
    else {
        return;
    };
    let mut text = serde_json::to_string(line).unwrap_or_default();
    text.push('\n');
    if let Ok(mut f) = std::fs::OpenOptions::new().create(true).append(true).open(file) {
        let _ = f.write_all(text.as_bytes());
    }
}

#[cfg(all(test, acpmux_tests_cli))]
#[path = "gh_read_tests.rs"]
mod tests;
