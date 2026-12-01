//! What a call is, for collation: [`classify`] over a program's argv.

use super::*;
use serde_json::json;

/// What one call is, for collation.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Intent {
    /// `git fetch` into the repository whose common git dir is `common`; `key` is what a shared
    /// result must match; `git_dir` is the caller's own git dir (where its `FETCH_HEAD` lives).
    Fetch { common: PathBuf, git_dir: PathBuf, key: String },
    /// `git ls-remote`; `key` is what a kept answer must match.
    LsRemote { key: String },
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
    while i < args.len() {
        let a = args[i].as_str();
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
            _ if a.starts_with("-c") && a.len() > 2 => {
                configs.push(a[2..].to_owned());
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
    let sub = args[at].as_str();
    let rest = &args[at + 1..];
    let repo = apply_dirs(cwd, &dirs);
    match sub {
        "fetch" => {
            if rest.iter().any(|a| unshared_option(a)) {
                return Intent::Pass;
            }
            let Some((git_dir, common)) = git_dirs(git, &repo) else { return Intent::Pass };
            let words: Vec<&str> =
                rest.iter().map(String::as_str).filter(|a| !noise_option(a)).collect();
            let key = json!({"common": common, "c": configs, "args": words}).to_string();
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
                json!({"c": configs, "args": words}).to_string()
            } else {
                let Some((_, common)) = git_dirs(git, &repo) else { return Intent::Pass };
                json!({"common": common, "c": configs, "args": words}).to_string()
            };
            Intent::LsRemote { key }
        }
        "log" | "rev-list" | "whatchanged" => {
            if history_scan(sub, rest) {
                Intent::Scan { what: "history" }
            } else {
                Intent::Pass
            }
        }
        _ => Intent::Pass,
    }
}

/// Whether `git SUB REST` walks much of history: all refs, a content search (`-S`, `-G`, `-L`,
/// `--find-object`), a rename-following or path history, with no small `-n` limit.
pub fn history_scan(sub: &str, rest: &[String]) -> bool {
    let mut limited = false;
    let mut walks = sub == "whatchanged";
    let mut i = 0;
    while i < rest.len() {
        let a = rest[i].as_str();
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
        } else if a.len() > 1 && a.starts_with('-') && a[1..].bytes().all(|b| b.is_ascii_digit()) {
            a[1..].parse().ok()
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
    while i < args.len() {
        let a = args[i].as_str();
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
    while i < args.len()
        && matches!(
            args[i].as_str(),
            "-H" | "-L" | "-P" | "-E" | "-X" | "-d" | "-s" | "-x" | "-O0" | "-O1" | "-O2" | "-O3"
        )
    {
        i += 1;
    }
    if args.get(i).is_some_and(|a| a == "-f") {
        return false;
    }
    let mut roots = Vec::new();
    while i < args.len() {
        let a = args[i].as_str();
        if a.starts_with('-') || a == "(" || a == "!" {
            break;
        }
        roots.push(a);
        i += 1;
    }
    let expr = &args[i..];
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
