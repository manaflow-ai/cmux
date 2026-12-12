//! Collated `gh` reads (RFD collate-agent-intents, slice 2).
//!
//! Many sessions on one machine ask GitHub the same thing: the same `gh api` endpoint, the same
//! `gh pr view`, each its own request against one shared rate limit. Two things collate them:
//!
//! - **One in flight**: identical reads asked while one runs wait for it and take its answer (the
//!   same exit, stdout and stderr). Only a run that began after the caller asked answers it, so no
//!   caller sees an older GitHub than its own call would have.
//! - **Revalidation** (`gh api` GETs printed as is): the answer is kept with its `ETag`, and the
//!   next caller's request carries `If-None-Match`. A `304 Not Modified` replays the kept body; it
//!   still asks GitHub, so it is never stale, and GitHub does not count a 304 against the rate
//!   limit.
//!
//! What is shared is keyed by everything the answer depends on: the `gh` that runs, the identity
//! (a hash of every `GH_*`/`GITHUB_*` variable and of gh's `hosts.yml`, never the token itself),
//! the repository the call runs in, and the call's own words. Anything that writes, opens a
//! browser, watches, reads stdin or prints for a terminal runs as asked.
//!
//! Not collated here on purpose: our fleet's `gh_quota.py check` charges each call to its caller,
//! so two checks are not one answer. Collating the `gh` read above it removes the duplicate checks
//! with it, since the wrapper that runs the check then runs once.

use super::shared::{hex, lock, now_ms, read_kept, replay, run_kept, write_kept};
use super::*;
use serde_json::json;
use std::time::Instant;

/// `gh` command groups whose read subcommands are collated (beside `api`).
pub const GH_GROUPS: &[&str] = &["pr", "issue", "run", "repo", "release"];
/// Their read subcommands.
pub const GH_READS: &[&str] = &["view", "list", "checks", "diff"];

/// Options that make a `gh` group read not one to share: a browser, a watch, an interactive pick.
fn gh_unshared(a: &str) -> bool {
    matches!(a, "-w" | "--web" | "--watch" | "-i" | "--interactive" | "--exit-status")
        || a.starts_with("--web=")
        || a.starts_with("--watch=")
}

/// Whether this process's stdout is a terminal (`gh` prints differently there).
pub(super) fn stdout_is_tty() -> bool {
    #[cfg(unix)]
    {
        // SAFETY: isatty has no preconditions.
        unsafe { libc::isatty(1) == 1 }
    }
    #[cfg(not(unix))]
    {
        true
    }
}

/// gh's config folder, where `hosts.yml` names the signed-in account.
fn gh_config_dir() -> Option<PathBuf> {
    if let Some(d) = std::env::var_os("GH_CONFIG_DIR").filter(|d| !d.is_empty()) {
        return Some(PathBuf::from(d));
    }
    if let Some(d) = std::env::var_os("XDG_CONFIG_HOME").filter(|d| !d.is_empty()) {
        return Some(PathBuf::from(d).join("gh"));
    }
    std::env::var_os("HOME").map(|h| PathBuf::from(h).join(".config").join("gh"))
}

/// Who a `gh` call asks as, hashed: every `GH_*` and `GITHUB_*` variable and gh's `hosts.yml`.
/// Two callers with a different token, host or account never share an answer.
pub fn gh_identity() -> String {
    let mut vars: Vec<(String, String)> = std::env::vars()
        .filter(|(k, _)| k.starts_with("GH_") || k.starts_with("GITHUB_"))
        .collect();
    vars.sort();
    let hosts = gh_config_dir()
        .and_then(|d| std::fs::read(d.join("hosts.yml")).ok())
        .map(|b| crate::sha256::sha256_hex(&b))
        .unwrap_or_default();
    let text = json!({"vars": vars, "hosts": hosts}).to_string();
    crate::sha256::sha256_hex(text.as_bytes())
}

/// The repository a `gh` call in `repo_dir` reads by default: its common git dir (so every
/// worktree of one clone shares), else the folder itself.
fn gh_repo_scope(git: &str, repo_dir: &Path) -> String {
    let out = cmux_process::Command::new(git)
        .arg("-C")
        .arg(repo_dir)
        .args(["rev-parse", "--git-common-dir"])
        .env(DONE_ENV, "1")
        .stdin(cmux_process::Stdio::null())
        .stderr(cmux_process::Stdio::null())
        .output();
    if let Ok(o) = out
        && o.status.success()
        && let Ok(text) = String::from_utf8(o.stdout)
        && let Some(line) = text.lines().next()
    {
        let p = PathBuf::from(line);
        let p = if p.is_absolute() { p } else { repo_dir.join(p) };
        return std::fs::canonicalize(&p).unwrap_or(p).to_string_lossy().into_owned();
    }
    std::fs::canonicalize(repo_dir)
        .unwrap_or_else(|_| repo_dir.to_path_buf())
        .to_string_lossy()
        .into_owned()
}

/// The intent of `gh ARGS` in `cwd`. `tty`: stdout is a terminal (then it runs as asked);
/// `gh` is the program that would run; `identity` is [`gh_identity`].
pub fn classify_gh(
    args: &[String],
    cwd: &Path,
    gh: &str,
    git: &str,
    identity: &str,
    tty: bool,
) -> Intent {
    if tty {
        return Intent::Pass;
    }
    let Some(first) = args.first() else { return Intent::Pass };
    let scope = || gh_repo_scope(git, cwd);
    if first == "api" {
        return classify_gh_api(args.get(1..).unwrap_or_default(), gh, identity, &scope);
    }
    if !GH_GROUPS.contains(&first.as_str())
        || !args.get(1).is_some_and(|s| GH_READS.contains(&s.as_str()))
    {
        return Intent::Pass;
    }
    // `pr checks` exits by the checks' state, a read; `--watch` makes it a poll that never shares.
    if args.get(2..).unwrap_or_default().iter().any(|a| gh_unshared(a)) {
        return Intent::Pass;
    }
    let key = json!({"gh": gh, "id": identity, "repo": std::env::var("GH_REPO").ok(),
                     "scope": scope(), "args": args})
    .to_string();
    Intent::GhRead { key, revalidate: false }
}

fn classify_gh_api(
    rest: &[String],
    gh: &str,
    identity: &str,
    scope: &dyn Fn() -> String,
) -> Intent {
    let mut endpoint: Option<&str> = None;
    let mut headers: Vec<&str> = Vec::new();
    // Options that leave the request a GET but change what is printed: shared, not revalidated.
    let mut printed: Vec<&str> = Vec::new();
    let mut revalidate = true;
    let mut i = 0;
    while i < rest.len() {
        let Some(a) = rest.get(i).map(String::as_str) else { break };
        let next = rest.get(i + 1).map(String::as_str);
        match a {
            "-H" | "--header" => {
                let Some(h) = next else { return Intent::Pass };
                let name = h.split(':').next().unwrap_or("").trim().to_ascii_lowercase();
                if name.starts_with("if-") {
                    revalidate = false;
                }
                headers.push(h);
                i += 2;
            }
            "-X" | "--method" => {
                if !next.is_some_and(|m| m.eq_ignore_ascii_case("GET")) {
                    return Intent::Pass;
                }
                i += 2;
            }
            "--hostname" | "-p" | "--preview" => {
                let Some(v) = next else { return Intent::Pass };
                headers.push(a);
                headers.push(v);
                i += 2;
            }
            "-q" | "--jq" | "-t" | "--template" | "--cache" => {
                let Some(v) = next else { return Intent::Pass };
                printed.push(a);
                printed.push(v);
                revalidate = false;
                i += 2;
            }
            "-i" | "--include" | "--silent" | "--paginate" | "--slurp" => {
                printed.push(a);
                revalidate = false;
                i += 1;
            }
            _ if a.starts_with("--method=") || a.starts_with("-X") && a.len() > 2 => {
                let m = a.strip_prefix("--method=").or_else(|| a.strip_prefix("-X")).unwrap_or("");
                if !m.eq_ignore_ascii_case("GET") {
                    return Intent::Pass;
                }
                i += 1;
            }
            _ if a.starts_with("--header=") => {
                let h = a.strip_prefix("--header=").unwrap_or_default();
                if h.trim().to_ascii_lowercase().starts_with("if-") {
                    revalidate = false;
                }
                headers.push(h);
                i += 1;
            }
            _ if a.starts_with("--jq=")
                || a.starts_with("--template=")
                || a.starts_with("--cache=") =>
            {
                printed.push(a);
                revalidate = false;
                i += 1;
            }
            // Fields, a body from a file or stdin, verbose output (it prints the request), help,
            // and any option not known here: run as asked.
            _ if a.starts_with('-') => return Intent::Pass,
            _ => {
                if endpoint.is_some() {
                    return Intent::Pass;
                }
                endpoint = Some(a);
                i += 1;
            }
        }
    }
    let Some(endpoint) = endpoint else { return Intent::Pass };
    if endpoint == "graphql" || endpoint.trim_start_matches('/').starts_with("graphql") {
        return Intent::Pass;
    }
    let key = json!({"gh": gh, "id": identity, "repo": std::env::var("GH_REPO").ok(),
                     "scope": scope(), "api": endpoint, "headers": headers, "printed": printed})
    .to_string();
    Intent::GhRead { key, revalidate }
}

/// A response `gh api -i` printed: (status code, `ETag`, body). `None` when it is not one.
pub fn split_included(out: &[u8]) -> Option<(u16, Option<String>, &[u8])> {
    if !out.starts_with(b"HTTP/") {
        return None;
    }
    let mut at = 0;
    let mut status = None;
    let mut etag = None;
    loop {
        let rel = out.get(at..)?.iter().position(|&b| b == b'\n')?;
        let line = out.get(at..at + rel)?;
        let line = line.strip_suffix(b"\r").unwrap_or(line);
        at += rel + 1;
        if status.is_none() {
            let text = std::str::from_utf8(line).ok()?;
            status = Some(text.split_whitespace().nth(1)?.parse::<u16>().ok()?);
            continue;
        }
        if line.is_empty() {
            break;
        }
        let text = String::from_utf8_lossy(line);
        if let Some((name, value)) = text.split_once(':')
            && name.trim().eq_ignore_ascii_case("etag")
        {
            etag = Some(value.trim().to_owned());
        }
    }
    Some((status?, etag, out.get(at..)?))
}

/// `args` with `-i` (and `If-None-Match: etag`) put right after `api`.
pub fn revalidating_args(args: &[String], etag: Option<&str>) -> Vec<String> {
    let mut out = Vec::with_capacity(args.len() + 3);
    let mut put = false;
    for a in args {
        out.push(a.clone());
        if !put && a == "api" {
            out.push("-i".into());
            if let Some(tag) = etag {
                out.push("-H".into());
                out.push(format!("If-None-Match: {tag}"));
            }
            put = true;
        }
    }
    out
}

/// What a revalidating run's output becomes: the kept answer (304 on a kept one) or the new
/// one, with the headers `-i` added taken off. `None`: the output was not a response (it is then
/// passed on as it was).
pub fn after_revalidation(
    prev: Option<&Kept>,
    key: &str,
    (exit, out, err): (i32, &[u8], &[u8]),
    start_ms: u64,
    end_ms: u64,
) -> Option<(Kept, bool)> {
    let (status, etag, body) = split_included(out)?;
    if status == 304
        && let Some(prev) = prev
    {
        let kept = Kept { start_ms, end_ms, ..prev.clone() };
        return Some((kept, true));
    }
    let kept = Kept {
        key: key.to_owned(),
        start_ms,
        end_ms,
        exit,
        stdout: String::from_utf8_lossy(body).into_owned(),
        stderr: String::from_utf8_lossy(err).into_owned(),
        fetch_head: None,
        etag: if exit == 0 && (200..300).contains(&status) { etag } else { None },
    };
    Some((kept, false))
}

/// A collated `gh` read: the exit the caller reads.
pub(super) fn gh_read(
    dir: &Path,
    gh: &str,
    args: &[String],
    cwd: &Path,
    path_env: &str,
    key: &str,
    revalidate: bool,
) -> i32 {
    let h = &hex(key)[..32];
    let lock_path = dir.join(format!("gh-{h}.lock"));
    let kept_path = dir.join(format!("gh-{h}.json"));
    let asked = now_ms();
    let started = Instant::now();
    let held = lock(&lock_path, LOCK_WAIT);
    let wait_ms = started.elapsed().as_millis() as u64;
    let prev = if held.is_some() { read_kept(&kept_path).filter(|k| k.key == key) } else { None };
    if let Some(kept) = &prev
        && reusable(kept, key, asked, now_ms(), 0)
    {
        record(
            dir,
            json!({"kind": "gh", "what": if revalidate { "api" } else { "read" },
                   "outcome": "shared", "waitMs": wait_ms, "exit": kept.exit}),
        );
        return replay(kept);
    }
    let etag = prev.as_ref().filter(|k| k.exit == 0).and_then(|k| k.etag.clone());
    let run_args =
        if revalidate { revalidating_args(args, etag.as_deref()) } else { args.to_vec() };
    let start_ms = now_ms();
    let (exit, out, err) = run_kept(gh, &run_args, cwd, path_env);
    let end_ms = now_ms();
    let revalidated = if revalidate {
        after_revalidation(
            prev.as_ref().filter(|_| etag.is_some()),
            key,
            (exit, &out, &err),
            start_ms,
            end_ms,
        )
    } else {
        None
    };
    let (kept, was_304) = revalidated.unwrap_or_else(|| {
        (
            Kept {
                key: key.to_owned(),
                start_ms,
                end_ms,
                exit,
                stdout: String::from_utf8_lossy(&out).into_owned(),
                stderr: String::from_utf8_lossy(&err).into_owned(),
                fetch_head: None,
                etag: None,
            },
            false,
        )
    });
    let outcome = match (held.is_some(), was_304) {
        (_, true) => "revalidated",
        (true, false) => "ran",
        (false, false) => "unshared",
    };
    if held.is_some() && kept.stdout.len() + kept.stderr.len() <= MAX_KEPT {
        write_kept(&kept_path, &kept);
    }
    drop(held);
    record(
        dir,
        json!({"kind": "gh", "what": if revalidate { "api" } else { "read" }, "outcome": outcome,
               "waitMs": wait_ms, "runMs": end_ms.saturating_sub(start_ms), "exit": kept.exit}),
    );
    replay(&kept)
}
