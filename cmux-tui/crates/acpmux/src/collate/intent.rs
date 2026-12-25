//! What a call is, for collation: [`classify`] over a program's argv.

use super::*;
use serde_json::{Value, json};

/// What one call is, for collation.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Intent {
    /// `git fetch` into the repository whose common git dir is `common`; `key` is what a shared
    /// result must match; `git_dir` is the caller's own git dir (where its `FETCH_HEAD` lives).
    Fetch { common: PathBuf, git_dir: PathBuf, key: String },
    /// `git ls-remote`; `key` is what a kept answer must match.
    LsRemote { key: String },
    /// A history walk whose answer is keyed by the repository's current ref tips.
    /// The key stays valid while those tips stay unchanged, so completed walks can be replayed.
    HistoryScan { common: PathBuf, key: String },
    /// A whole-tree search or a history scan: it takes a slot. `what` says which, for the ledger.
    Scan { what: &'static str },
    /// A `gh` read (`gh api` GET, `gh pr view`, ...): one in flight answers every identical one;
    /// `revalidate`: a plain `gh api` GET, asked again with its `ETag` (slice 2, `gh.rs`).
    GhRead { key: String, revalidate: bool },
    /// Anything else: run as asked.
    Pass,
}

/// The `git` options before its subcommand: the dirs `-C` names (in order), the `-c` settings,
/// the subcommand's index in `args`. `None` for an option it does not know.
fn git_globals(args: &[String]) -> Option<(Vec<String>, Vec<String>, usize)> {
    let (mut dirs, mut configs) = (Vec::new(), Vec::new());
    let mut i = 0;
    while let Some(a) = args.get(i) {
        let a = a.as_str();
        match a {
            "-C" => {
                dirs.push(args.get(i + 1)?.clone());
                i += 2;
            }
            "-c" => {
                configs.push(args.get(i + 1)?.clone());
                i += 2;
            }
            "--no-pager"
            | "-P"
            | "--no-replace-objects"
            | "--literal-pathspecs"
            | "--no-optional-locks"
            | "--no-lazy-fetch" => i += 1,
            _ if a.strip_prefix("-c").is_some_and(|c| !c.is_empty()) => {
                configs.push(a.strip_prefix("-c").unwrap_or_default().to_owned());
                i += 1;
            }
            _ if a.starts_with('-') => return None,
            _ => return Some((dirs, configs, i)),
        }
    }
    None
}

/// `cwd` with each `-C` applied, as git applies them.
fn apply_dirs(cwd: &Path, dirs: &[String]) -> PathBuf {
    dirs.iter().fold(cwd.to_path_buf(), |at, d| if d.is_empty() { at } else { at.join(d) })
}

/// Options that make a fetch or list not one to share: it reads stdin, changes the clone's
/// shape, runs a program it names, or prints help.
fn unshared_option(a: &str) -> bool {
    const EXACT: &[&str] = &[
        "--stdin",
        "--unshallow",
        "--refetch",
        "--dry-run",
        "-h",
        "--help",
        "--get-url",
        "--write-fetch-head",
        "--no-write-fetch-head",
    ];
    const PREFIX: &[&str] =
        &["--depth", "--deepen", "--shallow", "--upload-pack", "--exec", "--server-option", "-o"];
    EXACT.contains(&a) || PREFIX.iter().any(|p| a.starts_with(p))
}

/// Options that change only what a fetch or list prints about itself, not what it does.
fn noise_option(a: &str) -> bool {
    matches!(a, "-q" | "--quiet" | "-v" | "--verbose" | "--progress" | "--no-progress")
}

/// Fetch options that take their value as the next word.
fn fetch_value_option(a: &str) -> bool {
    matches!(a, "-j" | "--jobs" | "--negotiation-tip" | "--recurse-submodules-default" | "--filter")
}

/// Whether a fetch's words (`git fetch` aside) name a refspec after the remote: then what it
/// takes and writes to `FETCH_HEAD` is the same from any worktree. `--all` and `--multiple`
/// name remotes, not refspecs.
pub fn fetch_names_refspec(words: &[&str]) -> bool {
    let mut positional = 0;
    let mut i = 0;
    while let Some(&a) = words.get(i) {
        if a == "--all" || a == "--multiple" {
            return false;
        }
        if a == "--" {
            positional += words.len() - i - 1;
            break;
        }
        if fetch_value_option(a) {
            i += 2;
            continue;
        }
        if !a.starts_with('-') {
            positional += 1;
        }
        i += 1;
    }
    positional >= 2
}

/// What decides a bare fetch's merge marks for the worktree at `repo`: its branch's
/// `branch.X.remote` and `branch.X.merge` (none when detached or with no upstream), or, when they
/// cannot be read, the git dir itself, so the fetch is shared with no other worktree.
fn upstream_of(git: &str, repo: &Path, git_dir: &Path) -> Value {
    let head = std::fs::read_to_string(git_dir.join("HEAD")).unwrap_or_default();
    let Some(branch) = head.trim().strip_prefix("ref: refs/heads/") else {
        return json!({"detached": true});
    };
    let escaped: String = branch
        .chars()
        .map(|c| {
            if c.is_ascii_alphanumeric() || c == '/' || c == '-' || c == '_' {
                c.to_string()
            } else {
                format!("\\{c}")
            }
        })
        .collect();
    let out = cmux_process::Command::new(git)
        .arg("-C")
        .arg(repo)
        .args(["config", "--get-regexp"])
        .arg(format!("^branch\\.{escaped}\\.(remote|merge)$"))
        .env(DONE_ENV, "1")
        .stdin(cmux_process::Stdio::null())
        .stderr(cmux_process::Stdio::null())
        .output();
    match out {
        // 0: found; 1: no such keys (no upstream). Anything else: unknown, so not shared.
        // Only what the upstream is goes in the key, never the branch's own name: git prints
        // `branch.agent3.merge refs/heads/main`, and ten agents' branches tracking one upstream
        // (`git worktree add -b agentN ... origin/main`) write the same FETCH_HEAD, so they must
        // share one fetch. With the name in the key each had its own and every fetch ran, one at
        // a time under the repository's lock (80 of 80 reads, ten deep in a queue, at 75 ms RTT).
        Ok(o) if o.status.code() == Some(0) || o.status.code() == Some(1) => {
            let mut lines: Vec<String> = String::from_utf8_lossy(&o.stdout)
                .lines()
                .map(|l| match l.split_once(' ') {
                    Some((k, v)) => format!("{} {v}", k.rsplit('.').next().unwrap_or(k)),
                    None => l.rsplit('.').next().unwrap_or(l).to_owned(),
                })
                .collect();
            lines.sort();
            json!(lines)
        }
        _ => json!({"gitDir": git_dir}),
    }
}

/// What `git` at `repo` says its git dir and common git dir are, absolute.
fn git_dirs(git: &str, repo: &Path) -> Option<(PathBuf, PathBuf)> {
    let out = cmux_process::Command::new(git)
        .arg("-C")
        .arg(repo)
        .args(["rev-parse", "--git-dir", "--git-common-dir"])
        .env(DONE_ENV, "1")
        .stdin(cmux_process::Stdio::null())
        .stderr(cmux_process::Stdio::null())
        .output()
        .ok()?;
    if !out.status.success() {
        return None;
    }
    let text = String::from_utf8(out.stdout).ok()?;
    let mut lines = text.lines().map(|l| {
        let p = PathBuf::from(l);
        if p.is_absolute() { p } else { repo.join(p) }
    });
    let git_dir = lines.next()?;
    let common = lines.next()?;
    Some((canon(&git_dir), canon(&common)))
}

fn canon(p: &Path) -> PathBuf {
    std::fs::canonicalize(p).unwrap_or_else(|_| p.to_path_buf())
}

/// Whether `word` names a repository by URL (not a remote's name or a local path).
fn is_url(word: &str) -> bool {
    word.contains("://") || (word.contains('@') && word.contains(':'))
}

/// The intent of `program args` run in `cwd`; `git` is the real git to ask about a repository.
pub fn classify(program: &str, args: &[String], cwd: &Path, git: &str) -> Intent {
    match program {
        "git" => classify_git(args, cwd, git),
        "rg" | "ugrep" | "ug" => {
            if search_walks_tree(program, args, cwd) {
                Intent::Scan { what: "search" }
            } else {
                Intent::Pass
            }
        }
        "find" => {
            if find_walks_tree(args, cwd) {
                Intent::Scan { what: "search" }
            } else {
                Intent::Pass
            }
        }
        _ => Intent::Pass,
    }
}

fn classify_git(args: &[String], cwd: &Path, git: &str) -> Intent {
    let Some((dirs, configs, at)) = git_globals(args) else { return Intent::Pass };
    let Some(sub) = args.get(at) else { return Intent::Pass };
    let sub = sub.as_str();
    let rest = args.get(at + 1..).unwrap_or_default();
    let repo = apply_dirs(cwd, &dirs);
    match sub {
        "fetch" => {
            if rest.iter().any(|a| unshared_option(a)) {
                return Intent::Pass;
            }
            let Some((git_dir, common)) = git_dirs(git, &repo) else { return Intent::Pass };
            let words: Vec<&str> =
                rest.iter().map(String::as_str).filter(|a| !noise_option(a)).collect();
            // With no refspec of its own, which `FETCH_HEAD` lines a fetch marks for merge follow
            // the checked-out branch's upstream (`branch.X.remote`, `branch.X.merge`): such a
            // fetch is shared only by callers whose branches have the same upstream (or none).
            let key = if fetch_names_refspec(&words) {
                json!({"common": common, "c": configs, "args": words}).to_string()
            } else {
                let upstream = upstream_of(git, &repo, &git_dir);
                json!({"common": common, "upstream": upstream, "c": configs, "args": words})
                    .to_string()
            };
            Intent::Fetch { common, git_dir, key }
        }
        "ls-remote" => {
            if rest.iter().any(|a| unshared_option(a)) {
                return Intent::Pass;
            }
            let words: Vec<&str> =
                rest.iter().map(String::as_str).filter(|a| !noise_option(a)).collect();
            let first = words.iter().find(|a| !a.starts_with('-'));
            let key = if first.is_some_and(|w| is_url(w)) {
                // A URL's answer can still follow the repository's own config (`insteadOf`,
                // credentials): inside a repository, its common dir is part of the key.
                let common = git_dirs(git, &repo).map(|(_, c)| c);
                json!({"common": common, "c": configs, "args": words}).to_string()
            } else {
                let Some((_, common)) = git_dirs(git, &repo) else { return Intent::Pass };
                json!({"common": common, "c": configs, "args": words}).to_string()
            };
            Intent::LsRemote { key }
        }
        "log" | "rev-list" | "whatchanged" => {
            if history_scan(sub, rest) {
                let Some((_, common)) = git_dirs(git, &repo) else { return Intent::Pass };
                let Some(key) = history_key(git, &repo, &common, &configs, rest) else {
                    return Intent::Pass;
                };
                Intent::HistoryScan { common, key }
            } else {
                Intent::Pass
            }
        }
        _ => Intent::Pass,
    }
}

/// A stable key for a history walk. Git history output depends on the arguments, repository
/// configuration and the tips it can reach. Including every ref tip is conservative and avoids
/// replaying a result after any branch or tag moved, while still letting repeated polls reuse a
/// completed walk indefinitely.
fn history_key(
    git: &str,
    repo: &Path,
    common: &Path,
    configs: &[String],
    rest: &[String],
) -> Option<String> {
    // Reflog walks depend on the append-only logs/ files, which are not represented by ref tips.
    // Leave those calls untouched until their reflog state has a similarly cheap key.
    if rest.iter().any(|arg| arg == "--reflog") {
        return None;
    }
    let refs = ref_tips(git, repo)?;
    let config = git_config_key(git, repo)?;
    Some(
        json!({
            "common": common,
            "refs": refs,
            "config": config,
            "configs": configs,
            "args": rest,
            "env": history_env_key(),
        })
        .to_string(),
    )
}

/// Hash the effective Git configuration without putting values such as credentials in the key.
fn git_config_key(git: &str, repo: &Path) -> Option<String> {
    let out = cmux_process::Command::new(git)
        .arg("-C")
        .arg(repo)
        .args(["config", "--null", "--list"])
        .env(DONE_ENV, "1")
        .stdin(cmux_process::Stdio::null())
        .stderr(cmux_process::Stdio::null())
        .output()
        .ok()?;
    out.status.success().then(|| crate::sha256::sha256_hex(&out.stdout))
}

/// The reachable ref tips, plus HEAD when it is detached. `for-each-ref` is local and does not
/// invoke a remote, so asking for the key cannot add network work to the collated command.
fn ref_tips(git: &str, repo: &Path) -> Option<Vec<String>> {
    let out = cmux_process::Command::new(git)
        .arg("-C")
        .arg(repo)
        .args(["for-each-ref", "--format=%(refname) %(objectname)"])
        .env(DONE_ENV, "1")
        .stdin(cmux_process::Stdio::null())
        .stderr(cmux_process::Stdio::null())
        .output()
        .ok()?;
    if !out.status.success() {
        return None;
    }
    let mut refs: Vec<String> =
        String::from_utf8(out.stdout).ok()?.lines().map(str::to_owned).collect();
    let head = cmux_process::Command::new(git)
        .arg("-C")
        .arg(repo)
        .args(["rev-parse", "--verify", "HEAD"])
        .env(DONE_ENV, "1")
        .stdin(cmux_process::Stdio::null())
        .stderr(cmux_process::Stdio::null())
        .output()
        .ok()?;
    if head.status.success() {
        if let Ok(head) = String::from_utf8(head.stdout) {
            if let Some(tip) = head.lines().next() {
                if !refs.iter().any(|r| r.ends_with(&format!(" {tip}"))) {
                    refs.push(format!("HEAD {tip}"));
                }
            }
        }
    }
    refs.sort_unstable();
    Some(refs)
}

/// Hash output-affecting environment knobs rather than placing their values in the on-disk key.
fn history_env_key() -> String {
    let mut env: Vec<(String, String)> = std::env::vars()
        .filter(|(name, _)| {
            name.starts_with("GIT_")
                || name.starts_with("LC_")
                || matches!(name.as_str(), "LANG" | "TZ" | "COLUMNS" | "LINES" | "PAGER")
        })
        .collect();
    env.sort_unstable();
    crate::sha256::sha256_hex(serde_json::to_string(&env).unwrap_or_default().as_bytes())
}

/// Whether `git SUB REST` walks much of history: all refs, a content search (`-S`, `-G`, `-L`,
/// `--find-object`), a rename-following or path history, with no small `-n` limit.
pub fn history_scan(sub: &str, rest: &[String]) -> bool {
    let mut limited = false;
    let mut walks = sub == "whatchanged";
    let mut i = 0;
    while let Some(a) = rest.get(i) {
        let a = a.as_str();
        if a == "--" {
            if i + 1 < rest.len() {
                walks = true;
            }
            break;
        }
        let limit = if a == "-n" || a == "--max-count" {
            rest.get(i + 1).and_then(|v| v.parse::<u64>().ok())
        } else if let Some(v) = a.strip_prefix("--max-count=") {
            v.parse().ok()
        } else if let Some(v) = a.strip_prefix("-n").filter(|v| !v.is_empty()) {
            v.parse().ok()
        } else if let Some(v) =
            a.strip_prefix('-').filter(|v| !v.is_empty() && v.bytes().all(|b| b.is_ascii_digit()))
        {
            v.parse().ok()
        } else {
            None
        };
        if let Some(n) = limit {
            limited = n <= SHORT_LOG;
        }
        if matches!(a, "--all" | "--follow" | "--branches" | "--remotes" | "--reflog")
            || a.starts_with("--find-object")
            || a.starts_with("--pickaxe")
            || (a.starts_with("-S") || a.starts_with("-G") || a.starts_with("-L")) && a.len() > 2
            || matches!(a, "-S" | "-G" | "-L")
        {
            walks = true;
        }
        i += 1;
    }
    walks && !limited
}

/// Whether `dir` is a whole tree an agent should not walk alongside others: the root, a home or
/// what holds homes, a folder directly under a home, or the top of a checkout.
pub fn big_root(dir: &Path) -> bool {
    let dir = canon(dir);
    if dir.parent().is_none() {
        return true;
    }
    let home = std::env::var_os("HOME").map(PathBuf::from).map(|h| canon(&h));
    if let Some(home) = &home
        && (dir == *home || home.starts_with(&dir) || dir.parent() == Some(home.as_path()))
    {
        return true;
    }
    if matches!(dir.to_str(), Some("/Users" | "/home" | "/private" | "/tmp" | "/private/tmp")) {
        return true;
    }
    dir.join(".git").exists()
}

/// The value of a depth option (`--max-depth N`, `--max-depth=N`, `-d N`; `-dN` for ugrep).
fn depth_of(a: &str, next: Option<&String>, short_d: bool) -> Option<Option<u64>> {
    if a == "--max-depth" || a == "--maxdepth" || (short_d && a == "-d") {
        return Some(next.and_then(|v| v.parse().ok()));
    }
    if let Some(v) = a.strip_prefix("--max-depth=").or_else(|| a.strip_prefix("--maxdepth=")) {
        return Some(v.parse().ok());
    }
    if short_d
        && let Some(v) =
            a.strip_prefix("-d").filter(|v| v.bytes().all(|b| b.is_ascii_digit()) && !v.is_empty())
    {
        return Some(v.parse().ok());
    }
    None
}

/// Whether an `rg`/`ugrep` call walks a whole tree: no shallow depth limit, and a directory it
/// searches (one it names, or the working directory when it names none) is a [`big_root`].
/// `ugrep` without `-r`/`-R` (or its recursive aliases) reads only the files it names.
pub fn search_walks_tree(program: &str, args: &[String], cwd: &Path) -> bool {
    let ugrep = program != "rg";
    // rg options that take a value as the next word.
    const RG_VALUED: &[&str] = &[
        "-e",
        "-f",
        "-g",
        "-t",
        "-T",
        "-A",
        "-B",
        "-C",
        "-m",
        "-j",
        "-M",
        "-E",
        "-r",
        "--regexp",
        "--file",
        "--glob",
        "--iglob",
        "--type",
        "--type-not",
        "--after-context",
        "--before-context",
        "--context",
        "--max-count",
        "--threads",
        "--max-columns",
        "--encoding",
        "--replace",
        "--type-add",
        "--max-filesize",
        "--sort",
        "--sortr",
        "--color",
        "--colors",
        "--pre",
        "--pre-glob",
        "--ignore-file",
        "--path-separator",
        "--context-separator",
        "--field-match-separator",
        "--field-context-separator",
    ];
    const UG_VALUED: &[&str] = &[
        "-e",
        "-f",
        "-g",
        "-t",
        "-A",
        "-B",
        "-C",
        "-m",
        "-J",
        "-M",
        "-O",
        "-K",
        "-N",
        "--regexp",
        "--file",
        "--glob",
        "--iglob",
        "--file-type",
        "--after-context",
        "--before-context",
        "--context",
        "--max-count",
        "--jobs",
        "--file-magic",
        "--file-extension",
        "--range",
        "--encoding",
        "--format",
        "--include",
        "--exclude",
        "--include-dir",
        "--exclude-dir",
        "--sort",
        "--color",
        "--colors",
    ];
    let valued = if ugrep { UG_VALUED } else { RG_VALUED };
    let mut positionals: Vec<&str> = Vec::new();
    let mut pattern_given = false;
    let mut files_mode = false;
    let mut recursive = !ugrep;
    let mut i = 0;
    let mut after_dashes = false;
    while let Some(a) = args.get(i) {
        let a = a.as_str();
        if after_dashes || !a.starts_with('-') || a == "-" {
            positionals.push(a);
            i += 1;
            continue;
        }
        if a == "--" {
            after_dashes = true;
            i += 1;
            continue;
        }
        if let Some(depth) = depth_of(a, args.get(i + 1), ugrep) {
            if depth.is_some_and(|d| d <= SHALLOW_DEPTH) {
                return false;
            }
            i += if a.contains('=') || (ugrep && a.len() > 2 && a.starts_with("-d")) {
                1
            } else {
                2
            };
            continue;
        }
        if matches!(a, "-e" | "--regexp" | "-f" | "--file")
            || a.starts_with("--regexp=")
            || a.starts_with("--file=")
        {
            pattern_given = true;
        }
        if a == "--files" || a == "--type-list" {
            files_mode = a == "--files";
        }
        if ugrep
            && (matches!(a, "-r" | "-R" | "--recursive" | "--dereference-recursive")
                || (!a.starts_with("--") && (a.contains('r') || a.contains('R'))))
        {
            recursive = true;
        }
        i += if valued.contains(&a) { 2 } else { 1 };
    }
    if !recursive {
        return false;
    }
    let paths: &[&str] = if pattern_given || files_mode {
        &positionals
    } else {
        positionals.get(1..).unwrap_or_default()
    };
    if paths.is_empty() {
        // With no path, a search whose stdin is a pipe or a file reads that, not the tree.
        return !stdin_is_data() && big_root(cwd);
    }
    paths.iter().any(|p| {
        let p = cwd.join(p);
        p.is_dir() && big_root(&p)
    })
}

/// Whether this process's stdin is a pipe or a regular file (what `rg` with no path reads).
pub(super) fn stdin_is_data() -> bool {
    #[cfg(unix)]
    {
        let mut st: libc::stat = unsafe { std::mem::zeroed() };
        // SAFETY: fstat on fd 0 into a zeroed struct this function owns.
        if unsafe { libc::fstat(0, &mut st) } != 0 {
            return false;
        }
        let kind = st.st_mode & libc::S_IFMT;
        kind == libc::S_IFIFO || kind == libc::S_IFREG || kind == libc::S_IFSOCK
    }
    #[cfg(not(unix))]
    {
        false
    }
}

/// Whether a `find` call walks a whole tree: no shallow `-maxdepth`, and a starting point (or
/// `.` when it names none) is a [`big_root`].
pub fn find_walks_tree(args: &[String], cwd: &Path) -> bool {
    let mut i = 0;
    // BSD and GNU options before the starting points.
    while args.get(i).is_some_and(|a| {
        matches!(
            a.as_str(),
            "-H" | "-L" | "-P" | "-E" | "-X" | "-d" | "-s" | "-x" | "-O0" | "-O1" | "-O2" | "-O3"
        )
    }) {
        i += 1;
    }
    if args.get(i).is_some_and(|a| a == "-f") {
        return false;
    }
    let mut roots = Vec::new();
    while let Some(a) = args.get(i) {
        let a = a.as_str();
        if a.starts_with('-') || a == "(" || a == "!" {
            break;
        }
        roots.push(a);
        i += 1;
    }
    let expr = args.get(i..).unwrap_or_default();
    for (j, a) in expr.iter().enumerate() {
        if a == "-maxdepth"
            && expr
                .get(j + 1)
                .and_then(|v| v.parse::<u64>().ok())
                .is_some_and(|d| d <= SHALLOW_DEPTH)
        {
            return false;
        }
    }
    if roots.is_empty() {
        return big_root(cwd);
    }
    roots.iter().any(|r| big_root(&cwd.join(r)))
}
