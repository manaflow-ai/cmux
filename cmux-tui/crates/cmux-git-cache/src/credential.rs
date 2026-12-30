//! `git-cache credential get|store|erase`: git asks credentials for the proxy's URL
//! (`http://127.0.0.1:PORT/github.com/OWNER/REPO.git`); this maps the request back to
//! `https://github.com/OWNER/REPO.git` and asks the machine's own helpers for it with
//! `git credential fill|approve|reject` (lane-gh-credential, `cmux github credential`, the
//! person's). Nothing is printed for any other URL. Never prompts. A credential git approved
//! answers again from `git credential-cache` (in memory, for minutes) without that chain.
//!
//! It also carries the chat's `CMUX_GIT_CACHE` switch (`switch`): with the switch off it
//! answers the off marker, and with no credential of the person's the anonymous marker, so the
//! proxy's challenge always gets an answer. `store` and `erase` of a marker do nothing.

use cmux_process::{Command, Stdio};
use std::ffi::OsStr;
use std::io::{Read, Write};
use std::path::{Path, PathBuf};

/// Longest `credential get|store|erase` waits for the machine's own helpers. git waits on this
/// helper for every fetch and push through the proxy, so a stalled chain costs every git call
/// this long; past it the caller gets the anonymous marker (or nothing, for store and erase).
const HELPER_BOUND: std::time::Duration = std::time::Duration::from_secs(10);

/// The rewritten request, or `None` when it is not one of the proxy's github.com paths.
pub fn map_request(input: &str) -> Option<String> {
    let mut path: Option<&str> = None;
    let mut rest: Vec<&str> = Vec::new();
    for line in input.lines() {
        if line.is_empty() {
            break;
        }
        let (key, value) = line.split_once('=')?;
        match key {
            "protocol" | "host" => {}
            "path" => path = Some(value),
            _ => rest.push(line),
        }
    }
    let gh_path = path?.strip_prefix("github.com/")?;
    let mut out = String::with_capacity(input.len().saturating_add(16));
    out.push_str("protocol=https\nhost=github.com\npath=");
    out.push_str(gh_path);
    out.push('\n');
    for line in rest {
        out.push_str(line);
        out.push('\n');
    }
    Some(out)
}

/// Keeps only what a helper answer may carry back to git.
pub fn filter_answer(answer: &str) -> String {
    let mut out = String::with_capacity(answer.len());
    for l in answer.lines() {
        if l.split_once('=').is_some_and(|(k, _)| {
            matches!(
                k,
                "username"
                    | "password"
                    | "password_expiry_utc"
                    | "oauth_refresh_token"
                    | "authtype"
                    | "credential"
            )
        }) {
            out.push_str(l);
            out.push('\n');
        }
    }
    out
}

pub fn run(op: &str) -> u8 {
    if !matches!(op, "get" | "store" | "erase") {
        return 0;
    }
    let mut input = String::new();
    if std::io::stdin().read_to_string(&mut input).is_err() {
        return 0;
    }
    let Some(request) = map_request(&input) else { return 0 };
    if crate::switch::names_marker(&input) {
        return 0;
    }
    let socket = cache_socket();
    let socket = socket.as_deref();
    match op {
        "get" => {
            let filled = get_answer(&request, socket, |r| chain("fill", r));
            let answer = if crate::switch::env_off() {
                crate::switch::off_answer(filled.as_deref())
            } else {
                fill_answer(filled)
            };
            let _ = std::io::stdout().write_all(answer.as_bytes());
        }
        "store" => store_answer(&request, socket, |r| {
            chain("approve", r);
        }),
        _ => erase_answer(&request, socket, |r| {
            chain("reject", r);
        }),
    }
    0
}

/// How a bounded `git` run ended.
enum Ran {
    Answered(String),
    Failed,
    TimedOut,
}

/// Whether `bounded_git` should set `GIT_CONFIG_NOSYSTEM=1` to avoid reading system-level
/// credential helpers (such as `/opt/homebrew/etc/gitconfig`'s `osxkeychain`) when the caller
/// isolated global config to `/dev/null` without explicitly specifying `GIT_CONFIG_NOSYSTEM`.
fn should_suppress_system_config(global: Option<&OsStr>, nosystem: Option<&OsStr>) -> bool {
    global.is_some_and(|v| v == OsStr::new("/dev/null")) && nosystem.is_none()
}

fn configure_git_env(cmd: &mut Command, global: Option<&OsStr>, nosystem: Option<&OsStr>) {
    cmd.env("GIT_TERMINAL_PROMPT", "0").env_remove("GIT_ASKPASS").env_remove("SSH_ASKPASS");
    // If a caller cleared global config (`/dev/null`) without setting GIT_CONFIG_NOSYSTEM, git
    // skips `~/.gitconfig`'s `[credential] helper =` while still reading `/opt/homebrew/etc/gitconfig`
    // (`helper = osxkeychain`), popping a macOS Keychain modal. Suppress system config in that case.
    if should_suppress_system_config(global, nosystem) {
        cmd.env("GIT_CONFIG_NOSYSTEM", "1");
    }
}

/// `git ARGS` with INPUT on stdin, in a process group of its own, for at most BOUND.
fn bounded_git(args: &[&OsStr], input: &str, bound: std::time::Duration) -> Ran {
    let mut cmd = Command::new("git");
    cmd.args(args);
    configure_git_env(
        &mut cmd,
        std::env::var_os("GIT_CONFIG_GLOBAL").as_deref(),
        std::env::var_os("GIT_CONFIG_NOSYSTEM").as_deref(),
    );
    cmd.stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        // Its own group: `git credential` starts the helpers (`gh auth git-credential`), and a
        // stalled one must end with it, not keep running after this process answered.
        .process_group(0);
    let Ok(mut child) = cmd.spawn() else { return Ran::Failed };
    if let Some(mut stdin) = child.stdin.take() {
        let _ = stdin.write_all(input.as_bytes());
    }
    // Bounded: on a saturated machine the helper chain can stall; git would then wait
    // on this process with no answer. Past the bound, kill it and fail fast.
    match child.wait_timeout(bound) {
        Ok(Some(status)) if status.success() => {
            let mut out = String::new();
            match child.stdout.take().map(|mut s| s.read_to_string(&mut out)) {
                Some(Ok(_)) => Ran::Answered(out),
                _ => Ran::Failed,
            }
        }
        Ok(Some(_)) | Err(_) => Ran::Failed,
        Ok(None) => {
            // Dropping the child ends its whole group (SIGTERM, then SIGKILL after a grace)
            // and reaps it on a thread of its own, so this answer is not held by the reap.
            drop(child);
            Ran::TimedOut
        }
    }
}

/// `git credential VERB` (fill, approve, reject): the machine's own helpers.
fn chain(verb: &str, request: &str) -> Option<String> {
    match bounded_git(&[OsStr::new("credential"), OsStr::new(verb)], request, HELPER_BOUND) {
        Ran::Answered(out) => Some(filter_answer(&out)),
        Ran::Failed => None,
        Ran::TimedOut => {
            eprintln!(
                "git-cache: credential helper chain gave no answer in {HELPER_BOUND:?}; failing fast"
            );
            None
        }
    }
}

/// What `get` prints: the person's credential, or the anonymous marker when they have none.
pub fn fill_answer(filled: Option<String>) -> String {
    filled
        .filter(|a| a.lines().any(|l| l.starts_with("password=")))
        .unwrap_or_else(|| crate::switch::marker(crate::switch::ANON_USER))
}

/// How long a credential git approved answers from the proxy's cache (`git credential-cache`,
/// which keeps it in its daemon's memory, never on disk, behind a socket in a 0700 directory).
/// GitHub App installation tokens live an hour and their minting helpers renew them ten minutes
/// before that, so a five-minute copy never outlives the helper's own; a credential git rejects
/// is dropped at once (`erase`), and a `password_expiry_utc` the helpers gave is kept with it.
const CACHE_TTL_S: u64 = 300;

/// Longest a cache lookup waits: a miss costs only this before the helper chain is asked.
const CACHE_BOUND: std::time::Duration = std::time::Duration::from_secs(2);

/// Where the proxy keeps the credentials git approved, or `None` with no home.
pub fn cache_socket() -> Option<PathBuf> {
    let home = std::env::var_os("HOME").filter(|h| !h.is_empty())?;
    Some(PathBuf::from(home).join(".cache/cmux-git-cache/credential/socket"))
}

/// `git credential-cache --socket SOCKET --timeout CACHE_TTL_S VERB` (get, store, erase).
fn cache(socket: &Path, verb: &str, request: &str) -> Option<String> {
    let ttl = CACHE_TTL_S.to_string();
    let args: [&OsStr; 6] = [
        OsStr::new("credential-cache"),
        OsStr::new("--socket"),
        socket.as_os_str(),
        OsStr::new("--timeout"),
        OsStr::new(&ttl),
        OsStr::new(verb),
    ];
    match bounded_git(&args, request, CACHE_BOUND) {
        Ran::Answered(out) => Some(filter_answer(&out)),
        Ran::Failed | Ran::TimedOut => None,
    }
}

fn password(answer: &str) -> Option<&str> {
    answer.lines().find_map(|l| l.strip_prefix("password="))
}

/// `get`: the credential kept for REQUEST, else FILL's (the machine's own helpers). git asks
/// this for every fetch and push through the proxy, and the chain is several processes
/// (a Python minting helper or two); on a saturated machine it took past `HELPER_BOUND`, and
/// the fetch failed with the anonymous marker. A kept credential answers without it.
pub fn get_answer(
    request: &str,
    socket: Option<&Path>,
    fill: impl FnOnce(&str) -> Option<String>,
) -> Option<String> {
    let kept = socket.and_then(|s| cache(s, "get", request)).filter(|a| password(a).is_some());
    kept.or_else(|| fill(request))
}

/// `store`: git says REQUEST's credential worked. APPROVE tells the machine's own helpers,
/// unless the cache already held this very credential (they were told when it was kept), and
/// the cache keeps it.
pub fn store_answer(request: &str, socket: Option<&Path>, approve: impl FnOnce(&str)) {
    let Some(socket) = socket else { return approve(request) };
    let query: String = request
        .lines()
        .filter(|l| !l.starts_with("password=") && !l.starts_with("password_expiry_utc="))
        .map(|l| format!("{l}\n"))
        .collect();
    let kept = cache(socket, "get", &query);
    if kept.as_deref().and_then(password) != password(request) {
        approve(request);
    }
    cache(socket, "store", request);
}

/// `erase`: git says REQUEST's credential failed: the cache drops it and REJECT tells the
/// machine's own helpers.
pub fn erase_answer(request: &str, socket: Option<&Path>, reject: impl FnOnce(&str)) {
    if let Some(socket) = socket {
        cache(socket, "erase", request);
    }
    reject(request);
}

#[cfg(test)]
#[path = "credential_tests.rs"]
mod tests;
