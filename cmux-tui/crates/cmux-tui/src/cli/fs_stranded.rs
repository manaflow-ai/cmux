//! `cmux fs stranded [--json]`: the work on this machine's disk that no other
//! tier holds, so deleting the machine would lose it (cmuxterm-hq RFD 0218,
//! rollout step 1: "cmux fs stranded and the never-reap rule"; Leo,
//! 2026-11-25: "what if data gets stranded?"; tracking cmuxterm-hq#39029).
//!
//! ```text
//! cmux fs stranded [--json]
//! ```
//!
//! Counted, the same way as the platform reaper's inline probe
//! (cmux-platform `src/server/machines/Stranded.ts` STRANDED_PROBE, which runs
//! this command first when the guest's CLI has it):
//! - git work no remote has: a repository (a `.git` directory at most 4 levels
//!   under /root, /home, /workspace or /srv) with commits on no remote branch
//!   (every commit when it has no remote) or uncommitted changes;
//! - agent session histories (`~/.claude/projects`, `~/.codex/sessions`,
//!   `~/.acpmux` of root and of each /home user) holding files written after the
//!   last verified copy-off receipt (`/var/lib/cmux/synced-at`, touched by what
//!   copied them off and read the copy back). With no receipt every file counts.
//!
//! `--json` prints one line `{count, git, histories, receipt, paths}`; `count`
//! is git repositories plus history files, `paths` names up to 50 of the
//! repositories and history folders. It reads only, and always exits 0 once it
//! answered: a reaper reads "no answer" as stranded (fail closed).

use cmux_process::Command;
use std::path::{Path, PathBuf};
use std::time::SystemTime;

use serde_json::json;

const RECEIPT: &str = "/var/lib/cmux/synced-at";
const ROOTS: [&str; 4] = ["/root", "/home", "/workspace", "/srv"];
/// `find ROOT -maxdepth 4 -name .git`: a `.git` at depth 4 or less.
const GIT_DEPTH: usize = 4;
const HISTORY_DIRS: [&str; 3] = [".claude/projects", ".codex/sessions", ".acpmux"];
const MAX_PATHS: usize = 50;

/// `cmux fs stranded …` from the full argv; `None` for any other command.
pub(super) fn run_if_requested(args: &[String]) -> Option<i32> {
    let (_global, command) = super::parse_globals(args).ok()?;
    let (scope, verb, rest) = match command.as_slice() {
        [scope, verb, rest @ ..] => (scope.as_str(), verb.as_str(), rest),
        _ => return None,
    };
    if scope != "fs" || verb != "stranded" {
        return None;
    }
    let mut as_json = false;
    for word in rest {
        match word.as_str() {
            "--json" => as_json = true,
            "-h" | "--help" => {
                println!(
                    "usage: cmux fs stranded [--json]\n\nThe git work and agent session histories on this machine that no other tier holds (RFD 0218)."
                );
                return Some(0);
            }
            other => {
                eprintln!("cmux fs stranded: unknown option {other}");
                return Some(2);
            }
        }
    }
    let report = Layout::machine().report();
    if as_json {
        println!("{}", report.to_json());
    } else {
        println!(
            "{} stranded ({} git repositories, {} history files; receipt {})",
            report.count(),
            report.git,
            report.histories,
            if report.receipt { "present" } else { "missing" }
        );
        for path in &report.paths {
            println!("  {path}");
        }
    }
    Some(0)
}

/// Where to look; the real machine's paths, or a test's.
struct Layout {
    roots: Vec<PathBuf>,
    /// The folders holding user homes besides root's own (`/home`).
    homes: Vec<PathBuf>,
    root_home: PathBuf,
    receipt: PathBuf,
}

#[derive(Debug, Default, PartialEq)]
struct Report {
    git: u64,
    histories: u64,
    receipt: bool,
    paths: Vec<String>,
}

impl Report {
    fn count(&self) -> u64 {
        self.git + self.histories
    }

    fn to_json(&self) -> String {
        json!({
            "count": self.count(),
            "git": self.git,
            "histories": self.histories,
            "receipt": self.receipt,
            "paths": self.paths.iter().take(MAX_PATHS).collect::<Vec<_>>(),
        })
        .to_string()
    }
}

impl Layout {
    fn machine() -> Self {
        Self {
            roots: ROOTS.iter().map(PathBuf::from).collect(),
            homes: vec![PathBuf::from("/home")],
            root_home: PathBuf::from("/root"),
            receipt: PathBuf::from(RECEIPT),
        }
    }

    fn report(&self) -> Report {
        let mut report = Report::default();
        let since = std::fs::metadata(&self.receipt).and_then(|m| m.modified()).ok();
        report.receipt = since.is_some();
        let mut repos = Vec::new();
        for root in &self.roots {
            find_git_dirs(root, 1, &mut repos);
        }
        repos.sort();
        repos.dedup();
        for repo in repos {
            if repo_has_unheld_work(&repo) {
                report.git += 1;
                report.paths.push(repo.display().to_string());
            }
        }
        for dir in self.history_dirs() {
            if !dir.is_dir() {
                continue;
            }
            let newer = count_files_newer(&dir, since);
            if newer > 0 {
                report.histories += newer;
                report.paths.push(dir.display().to_string());
            }
        }
        report
    }

    fn history_dirs(&self) -> Vec<PathBuf> {
        let mut homes = vec![self.root_home.clone()];
        for parent in &self.homes {
            if let Ok(entries) = std::fs::read_dir(parent) {
                let mut users: Vec<PathBuf> =
                    entries.flatten().map(|e| e.path()).filter(|p| p.is_dir()).collect();
                users.sort();
                homes.extend(users);
            }
        }
        homes.iter().flat_map(|home| HISTORY_DIRS.iter().map(move |d| home.join(d))).collect()
    }
}

/// Every repository whose `.git` directory sits at depth `GIT_DEPTH` or less
/// under `dir` (depth 1 is `dir`'s own children). Symlinks are not followed.
fn find_git_dirs(dir: &Path, depth: usize, out: &mut Vec<PathBuf>) {
    if depth > GIT_DEPTH {
        return;
    }
    let Ok(entries) = std::fs::read_dir(dir) else { return };
    for entry in entries.flatten() {
        let Ok(kind) = entry.file_type() else { continue };
        if !kind.is_dir() {
            continue;
        }
        let path = entry.path();
        if entry.file_name() == ".git" {
            out.push(dir.to_path_buf());
            continue;
        }
        find_git_dirs(&path, depth + 1, out);
    }
}

/// Commits on no remote branch (every commit without a remote), or uncommitted
/// changes. A git that cannot answer counts as unheld work (fail closed), as the
/// inline probe does.
fn repo_has_unheld_work(repo: &Path) -> bool {
    let git = |words: &[&str]| Command::new("git").arg("-C").arg(repo).args(words).output().ok();
    let has_remote =
        git(&["remote"]).is_some_and(|o| o.status.success() && !o.stdout.trim_ascii().is_empty());
    let unpushed = if has_remote {
        git(&["rev-list", "--count", "--branches", "--not", "--remotes"])
            .filter(|o| o.status.success())
            .and_then(|o| String::from_utf8_lossy(&o.stdout).trim().parse::<u64>().ok())
            .unwrap_or(1)
    } else {
        git(&["rev-list", "--count", "--all"])
            .filter(|o| o.status.success())
            .and_then(|o| String::from_utf8_lossy(&o.stdout).trim().parse::<u64>().ok())
            .unwrap_or(0)
    };
    let dirty = git(&["status", "--porcelain"])
        .filter(|o| o.status.success())
        .is_some_and(|o| !o.stdout.trim_ascii().is_empty());
    unpushed > 0 || dirty
}

/// Regular files under `dir` modified after `since` (every file with no receipt).
fn count_files_newer(dir: &Path, since: Option<SystemTime>) -> u64 {
    let Ok(entries) = std::fs::read_dir(dir) else { return 0 };
    let mut count = 0;
    for entry in entries.flatten() {
        let Ok(kind) = entry.file_type() else { continue };
        if kind.is_dir() {
            count += count_files_newer(&entry.path(), since);
        } else if kind.is_file() {
            let newer = match since {
                None => true,
                Some(t) => entry.metadata().and_then(|m| m.modified()).is_ok_and(|m| m > t),
            };
            count += u64::from(newer);
        }
    }
    count
}

#[cfg(test)]
#[path = "fs_stranded_tests.rs"]
mod tests;
