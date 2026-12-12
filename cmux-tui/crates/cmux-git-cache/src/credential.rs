//! `git-cache credential get|store|erase`: git asks credentials for the proxy's URL
//! (`http://127.0.0.1:PORT/github.com/OWNER/REPO.git`); this maps the request back to
//! `https://github.com/OWNER/REPO.git` and asks the machine's own helpers for it with
//! `git credential fill|approve|reject` (lane-gh-credential, `cmux github credential`, the
//! person's). Nothing is printed for any other URL. Never prompts.
//!
//! It also carries the chat's `CMUX_GIT_CACHE` switch (`switch`): with the switch off it
//! answers the off marker, and with no credential of the person's the anonymous marker, so the
//! proxy's challenge always gets an answer. `store` and `erase` of a marker do nothing.

use cmux_process::{Command, Stdio};
use std::io::{Read, Write};
use std::path::{Path, PathBuf};

/// Longest `credential get|store|erase` waits for the machine's own helpers. git waits on this
/// helper for every fetch and push through the proxy, so a stalled chain costs every git call
/// this long; past it the caller gets the anonymous marker (or nothing, for store and erase).
const HELPER_BOUND: std::time::Duration = std::time::Duration::from_secs(10);

/// The rewritten request, or `None` when it is not one of the proxy's github.com paths.
pub fn map_request(input: &str) -> Option<String> {
    let mut path = None;
    let mut rest = Vec::new();
    for line in input.lines() {
        if line.is_empty() {
            break;
        }
        let (key, value) = line.split_once('=')?;
        match key {
            "protocol" | "host" => {}
            "path" => path = Some(value.to_owned()),
            _ => rest.push(line.to_owned()),
        }
    }
    let gh_path = path?.strip_prefix("github.com/")?.to_owned();
    let mut out = format!("protocol=https\nhost=github.com\npath={gh_path}\n");
    for line in rest {
        out.push_str(&line);
        out.push('\n');
    }
    Some(out)
}

/// Keeps only what a helper answer may carry back to git.
pub fn filter_answer(answer: &str) -> String {
    answer
        .lines()
        .filter(|l| {
            l.split_once('=').is_some_and(|(k, _)| {
                matches!(
                    k,
                    "username"
                        | "password"
                        | "password_expiry_utc"
                        | "oauth_refresh_token"
                        | "authtype"
                        | "credential"
                )
            })
        })
        .map(|l| format!("{l}\n"))
        .collect()
}

pub fn run(op: &str) -> u8 {
    let verb = match op {
        "get" => "fill",
        "store" => "approve",
        "erase" => "reject",
        _ => return 0,
    };
    let mut input = String::new();
    if std::io::stdin().read_to_string(&mut input).is_err() {
        return 0;
    }
    let Some(request) = map_request(&input) else { return 0 };
    if crate::switch::names_marker(&input) {
        return 0;
    }
    let mut cmd = Command::new("git");
    cmd.args(["credential", verb])
        .env("GIT_TERMINAL_PROMPT", "0")
        .env_remove("GIT_ASKPASS")
        .env_remove("SSH_ASKPASS")
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        // Its own group: `git credential` starts the helpers (`gh auth git-credential`), and a
        // stalled one must end with it, not keep running after this process answered.
        .process_group(0);
    let filled = cmd.spawn().ok().and_then(|mut child| {
        if let Some(mut stdin) = child.stdin.take() {
            let _ = stdin.write_all(request.as_bytes());
        }
        // Bounded: on a saturated machine the helper chain can stall; git would then wait
        // on this process with no answer. Past the bound, kill it and fail fast.
        match child.wait_timeout(HELPER_BOUND) {
            Ok(Some(status)) if status.success() => {
                let mut out = String::new();
                child.stdout.take()?.read_to_string(&mut out).ok()?;
                Some(filter_answer(&out))
            }
            Ok(Some(_)) | Err(_) => None,
            Ok(None) => {
                // Dropping the child ends its whole group (SIGTERM, then SIGKILL after a grace)
                // and reaps it on a thread of its own, so this answer is not held by the reap.
                drop(child);
                eprintln!("git-cache: credential helper chain gave no answer in {HELPER_BOUND:?}; failing fast");
                None
            }
        }
    });
    if verb == "fill" {
        let answer = if crate::switch::env_off() {
            crate::switch::off_answer(filled.as_deref())
        } else {
            fill_answer(filled)
        };
        let _ = std::io::stdout().write_all(answer.as_bytes());
    }
    0
}

/// What `get` prints: the person's credential, or the anonymous marker when they have none.
pub fn fill_answer(filled: Option<String>) -> String {
    filled
        .filter(|a| a.lines().any(|l| l.starts_with("password=")))
        .unwrap_or_else(|| crate::switch::marker(crate::switch::ANON_USER))
}

/// Where the proxy keeps the credentials git approved, or `None` with no home.
pub fn cache_socket() -> Option<PathBuf> {
    let home = std::env::var_os("HOME").filter(|h| !h.is_empty())?;
    Some(PathBuf::from(home).join(".cache/cmux/git-cache-credential/socket"))
}

/// `get`: the credential kept for REQUEST, else FILL's (the machine's own helpers).
pub fn get_answer(
    request: &str,
    socket: Option<&Path>,
    fill: impl FnOnce(&str) -> Option<String>,
) -> Option<String> {
    let _ = socket;
    fill(request)
}

/// `store`: git says REQUEST's credential worked; APPROVE tells the machine's own helpers.
pub fn store_answer(request: &str, socket: Option<&Path>, approve: impl FnOnce(&str)) {
    let _ = socket;
    approve(request);
}

/// `erase`: git says REQUEST's credential failed; REJECT tells the machine's own helpers.
pub fn erase_answer(request: &str, socket: Option<&Path>, reject: impl FnOnce(&str)) {
    let _ = socket;
    reject(request);
}

#[cfg(test)]
#[path = "credential_tests.rs"]
mod tests;
