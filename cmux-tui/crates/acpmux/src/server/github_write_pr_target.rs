//! The cmux PR target check on `_acpmux/github/write` (`github_write.rs`), for a daemon whose
//! owner turned it on ([`ENABLE_ENV`] set to `1`; off by default, so a person's own PRs are never
//! retargeted). With it on, NEXT work belongs on `feat-cmux-next`:
//!
//! - `gh pr create` in `manaflow-ai/cmux` with no `--base` gets `--base feat-cmux-next`.
//! - A `pr create` into `main` whose changed paths are all NEXT paths ([`NEXT_PATHS`]), or whose
//!   paths cannot be read from the call's checkout, needs [`ACK`]; so does any `pr edit --base main`
//!   (a retarget names a remote PR, whose diff this checkout does not hold).
//! - [`ACK`] is taken out before `gh` runs. It is refused anywhere it would mean nothing: twice, in
//!   another repo, or with a base that is not `main`.
//!
//! What this does not do: refuse a retarget of a PR a GitHub App opened (main's CLA reads the
//! opener), which takes a GitHub read; a caller that needs it checks before calling.

use serde_json::json;

use crate::rpc::RpcError;
use std::path::PathBuf;

/// The env that turns this check on (`1`); unset or anything else leaves every call as it is.
pub const ENABLE_ENV: &str = "ACPMUX_GH_PR_TARGET";

/// Whether this daemon's owner turned the check on ([`ENABLE_ENV`]).
pub(crate) fn enabled() -> bool {
    std::env::var_os(ENABLE_ENV).is_some_and(|v| v == "1")
}

/// The word a caller adds when main is really meant.
pub const ACK: &str = "--ack-cmux-main";
/// The repo this check is for.
const REPO: &str = "manaflow-ai/cmux";
/// The base NEXT work goes to.
pub const NEXT_BASE: &str = "feat-cmux-next";
/// How long one git read may take.
// timeout: one local git read in the call's checkout (killed on drop); past it the read is None, as a failed read.
const GIT_TIMEOUT: std::time::Duration = std::time::Duration::from_secs(5);
/// The paths that are NEXT's.
pub const NEXT_PATHS: [&str; 3] = ["cmux-tui/", "Packages/macOS/CmuxNext/", "webviews/"];

/// The flags of `gh pr create` and `gh pr edit` that take a value (`gh pr create|edit --help`), so
/// a title or body that happens to read as [`ACK`] or `--base` is never taken for one.
const CREATE_VALUES: &[&str] = &[
    "-a",
    "--assignee",
    "--attach",
    "-B",
    "--base",
    "-b",
    "--body",
    "-F",
    "--body-file",
    "-H",
    "--head",
    "-l",
    "--label",
    "-m",
    "--milestone",
    "-p",
    "--project",
    "--recover",
    "-r",
    "--reviewer",
    "-T",
    "--template",
    "-t",
    "--title",
    "-R",
    "--repo",
];
const EDIT_VALUES: &[&str] = &[
    "--add-assignee",
    "--add-label",
    "--add-project",
    "--add-reviewer",
    "--attach",
    "-B",
    "--base",
    "-b",
    "--body",
    "-F",
    "--body-file",
    "-m",
    "--milestone",
    "--remove-assignee",
    "--remove-label",
    "--remove-project",
    "--remove-reviewer",
    "-t",
    "--title",
    "-R",
    "--repo",
];

/// One flag's value as cobra reads it, or a positional (`flag` None). `at` is the word holding it.
#[derive(Debug, PartialEq, Eq)]
pub(super) struct Word {
    pub flag: Option<String>,
    pub value: String,
    pub at: usize,
    /// The value shares its word with the flag (`--base=x`, `-Bx`).
    pub joined: bool,
}

/// Every value flag in TAKES and every positional, as cobra parses them (`public_body_guard.flags`).
pub(super) fn words(args: &[String], takes: &[&str]) -> Vec<Word> {
    let mut out = Vec::new();
    let mut i = 0;
    while let Some(arg) = args.get(i).map(String::as_str) {
        i += 1;
        if arg == "--" {
            out.extend(args.get(i..).unwrap_or_default().iter().enumerate().map(|(j, a)| Word {
                flag: None,
                value: a.clone(),
                at: i + j,
                joined: false,
            }));
            break;
        }
        if arg.starts_with("--") {
            let (flag, value) = match arg.split_once('=') {
                Some((f, v)) => (f, Some(v)),
                None => (arg, None),
            };
            if !takes.contains(&flag) {
                continue;
            }
            match value {
                Some(v) => out.push(Word {
                    flag: Some(flag.to_owned()),
                    value: v.to_owned(),
                    at: i - 1,
                    joined: true,
                }),
                None => {
                    out.push(Word {
                        flag: Some(flag.to_owned()),
                        value: args.get(i).cloned().unwrap_or_default(),
                        at: i,
                        joined: false,
                    });
                    i += 1;
                }
            }
            continue;
        }
        if !arg.starts_with('-') || arg == "-" {
            out.push(Word { flag: None, value: arg.to_owned(), at: i - 1, joined: false });
            continue;
        }
        let chars: Vec<char> = arg.chars().collect();
        for (j, ch) in chars.iter().enumerate().skip(1) {
            let flag = format!("-{ch}");
            if !takes.contains(&flag.as_str()) {
                continue;
            }
            let rest: String = chars.get(j + 1..).unwrap_or_default().iter().collect();
            if rest.is_empty() {
                out.push(Word {
                    flag: Some(flag),
                    value: args.get(i).cloned().unwrap_or_default(),
                    at: i,
                    joined: false,
                });
                i += 1;
            } else {
                let value = rest.strip_prefix('=').unwrap_or(&rest).to_owned();
                out.push(Word { flag: Some(flag), value, at: i - 1, joined: true });
            }
            break;
        }
    }
    out
}

fn refused(why: &str) -> RpcError {
    RpcError::new(-32003, format!("cmux {why}"))
        .with_data(json!({"reason": "github.write.pr_target"}))
}

/// The OWNER/REPO a checkout's `origin` points at.
pub(super) async fn repo_of(cwd: Option<&str>) -> Option<String> {
    let url = git(cwd, &["remote", "get-url", "origin"]).await?;
    let rest = url.trim().split_once("github.com").map(|(_, r)| r)?;
    let rest = rest.trim_start_matches([':', '/']);
    let rest = rest.strip_suffix(".git").unwrap_or(rest);
    let mut parts = rest.split('/');
    let (owner, name) = (parts.next()?, parts.next()?);
    (!owner.is_empty() && !name.is_empty()).then(|| format!("{owner}/{name}"))
}

/// The last two parts of a `--repo` (`[HOST/]OWNER/REPO`).
fn short(repo: &str) -> String {
    let parts: Vec<&str> = repo.rsplitn(3, '/').collect();
    match parts.as_slice() {
        [name, owner, ..] => format!("{owner}/{name}"),
        _ => repo.to_owned(),
    }
}

/// One git read in the call's checkout, bounded by [`GIT_TIMEOUT`]; None when it fails. Nobody asked
/// for it, so it starts no program that the checkout names, and fetches nothing.
async fn git(cwd: Option<&str>, args: &[&str]) -> Option<String> {
    let dir = PathBuf::from(cwd.unwrap_or("."));
    let args: Vec<String> = args.iter().map(|a| (*a).to_owned()).collect();
    let read = move || {
        let args: Vec<&str> = args.iter().map(String::as_str).collect();
        cmux_git::unasked::read_all(&dir, &args, GIT_TIMEOUT)
    };
    let out = tokio::task::spawn_blocking(read).await.ok()??;
    Some(String::from_utf8_lossy(&out).into_owned())
}

/// The paths HEAD changes against `origin/main`, in the call's checkout of cmux; None when they
/// cannot be read (no checkout, another repo's head, an unknown ref).
async fn changed_paths(cwd: Option<&str>, head: &str) -> Option<Vec<String>> {
    cwd?;
    let head = match head.split_once(':') {
        Some((owner, h)) if owner.eq_ignore_ascii_case("manaflow-ai") => h,
        Some(_) => return None,
        None => head,
    };
    let base = git(cwd, &["rev-parse", "--verify", "refs/remotes/origin/main^{commit}"]).await?;
    let base = base.trim();
    for r in [head.to_owned(), format!("refs/remotes/origin/{head}")] {
        let spec = format!("{r}^{{commit}}");
        let Some(sha) = git(cwd, &["rev-parse", "--verify", "--end-of-options", &spec]).await
        else {
            continue;
        };
        // No rename folding: both sides must be NEXT's. NUL framing keeps a newline in a name
        // from making a second path.
        let range = format!("{base}...{}", sha.trim());
        let diff =
            git(cwd, &["diff", "--no-ext-diff", "--no-renames", "--name-only", "-z", &range, "--"])
                .await?;
        return Some(diff.split('\0').filter(|p| !p.is_empty()).map(str::to_owned).collect());
    }
    None
}

/// What the check did to a call that may go ahead: the words `gh` gets, and a warning to answer.
#[derive(Debug, PartialEq, Eq)]
pub(crate) struct Target {
    pub args: Vec<String>,
    pub warning: Option<String>,
}

/// Judge a `gh pr create|edit` call; any other call comes back as it is.
pub(crate) async fn check(args: &[String], cwd: Option<&str>) -> Result<Target, RpcError> {
    let keep = |warning: Option<String>| Target { args: args.to_vec(), warning };
    let found = words(args, &["-R", "--repo"]);
    let verb: Vec<&str> =
        found.iter().filter(|w| w.flag.is_none()).map(|w| w.value.as_str()).take(2).collect();
    let (create, takes) = match verb.as_slice() {
        ["pr", "create" | "new"] => (true, CREATE_VALUES),
        ["pr", "edit"] => (false, EDIT_VALUES),
        _ => return Ok(keep(None)),
    };
    let parsed = words(args, takes);
    let values: Vec<usize> =
        parsed.iter().filter(|w| w.flag.is_some() && !w.joined).map(|w| w.at).collect();
    let end = args
        .iter()
        .enumerate()
        .position(|(i, a)| a == "--" && !values.contains(&i))
        .unwrap_or(args.len());
    let acks: Vec<usize> = (0..end)
        .filter(|i| args.get(*i).map(String::as_str) == Some(ACK) && !values.contains(i))
        .collect();
    if acks.len() > 1 {
        return Err(refused(&format!("duplicate acknowledgement; next: supply {ACK} once")));
    }
    let ack = acks.first().copied();
    let flag = |names: [&str; 2]| {
        parsed
            .iter()
            .rfind(|w| w.flag.as_deref().is_some_and(|f| names.contains(&f)))
            .map(|w| w.value.clone())
    };
    let repo = match flag(["-R", "--repo"]) {
        Some(r) => Some(short(&r)),
        None => repo_of(cwd).await,
    };
    let without_ack = || {
        let mut a = args.to_vec();
        if let Some(i) = ack {
            a.remove(i);
        }
        a
    };
    if !repo.is_some_and(|r| r.eq_ignore_ascii_case(REPO)) {
        if ack.is_some() {
            return Err(refused(&format!(
                "acknowledgement is only for cmux main; next: remove {ACK}"
            )));
        }
        return Ok(keep(None));
    }
    if (0..end).any(|i| (args[i] == "--help" || args[i] == "-h") && !values.contains(&i)) {
        return Ok(Target { args: without_ack(), warning: None });
    }
    let needs_main = || {
        refused(&format!("acknowledgement requires main; next: remove {ACK} or use --base main"))
    };
    let Some(base) = flag(["-B", "--base"]) else {
        // An edit that changes only prose keeps its base.
        if !create {
            return Ok(Target { args: without_ack(), warning: None });
        }
        if ack.is_some() {
            return Err(needs_main());
        }
        let mut a = args.to_vec();
        let at = end.min(a.len());
        a.splice(at..at, ["--base".to_owned(), NEXT_BASE.to_owned()]);
        return Ok(Target { args: a, warning: None });
    };
    if base != "main" {
        if ack.is_some() {
            return Err(needs_main());
        }
        return Ok(keep(None));
    }
    let head = flag(["-H", "--head"]).unwrap_or_else(|| "HEAD".to_owned());
    let paths = if create { changed_paths(cwd, &head).await } else { None };
    let next_only = paths.as_ref().is_some_and(|p| {
        !p.is_empty() && p.iter().all(|p| NEXT_PATHS.iter().any(|n| p.starts_with(n)))
    });
    if next_only || paths.is_none() {
        let reason = if next_only {
            "changes only NEXT paths"
        } else {
            "has no locally verifiable changed-path list"
        };
        if ack.is_none() {
            return Err(refused(&format!(
                "main target {reason}; next: use --base {NEXT_BASE}, or add {ACK} for intentional main work"
            )));
        }
        return Ok(Target {
            args: without_ack(),
            warning: Some(format!(
                "cmux PR targeting main {reason}; NEXT work belongs on {NEXT_BASE}; explicit main intent \
                 acknowledged; all merge gates still apply"
            )),
        });
    }
    Ok(Target { args: without_ack(), warning: None })
}

#[cfg(all(test, acpmux_tests_server))]
#[path = "github_write_pr_target_tests.rs"]
mod tests;
