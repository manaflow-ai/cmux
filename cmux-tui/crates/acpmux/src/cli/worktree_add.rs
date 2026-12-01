//! `acpmux worktree add NAME` (`cmux worktree add`): a second checkout of this folder's
//! repository in seconds, so an agent fans out branches on one machine instead of cloning.
//!
//! - The checkout is `subsession_worktree::ensure_worktree`'s: a git worktree at
//!   `~/.cmux/worktrees/<project>/<name>` on its own branch, sharing the repository's objects
//!   (no fetch, no second copy of history). Running it again with the same name gives the same
//!   worktree, and `worktree list|clean|restore` care for it like any other.
//! - Installed dependencies follow: each folder in [`SHARED`] the source checkout has and git
//!   ignores (`node_modules`, `.venv`, `target`) is cloned copy-on-write into the new worktree
//!   (`cp --reflink=always`; `cp -c` on macOS), so it costs no disk until a file changes and the
//!   new checkout builds without a reinstall. A disk that cannot clone shares nothing and says
//!   so: a byte copy of gigabytes is the wait this command exists to remove.
//!
//! The clone is a snapshot, never a link: a write in one checkout is never seen in the other.

use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::time::Instant;

use anyhow::{Result, anyhow};
use serde_json::json;

use crate::cli::output::print_json;
use crate::subsession_worktree::{ensure_worktree, ensure_worktree_with_branch};

/// The folder names shared by default.
pub const SHARED: &[&str] = &["node_modules", ".venv", "target"];
/// How deep under the checkout a shared folder is looked for (a monorepo's packages).
const DEPTH: usize = 3;
/// The most folders one add shares.
const MAX_SHARED: usize = 64;

#[derive(clap::Args, Debug, PartialEq, Eq)]
pub struct AddArgs {
    /// The worktree's name: its folder, and `cmux/<name>` is its branch unless --branch.
    pub name: String,
    /// The ref or commit a new branch starts at (default: the current branch).
    #[arg(long)]
    pub base: Option<String>,
    /// The branch name, instead of `cmux/<name>`.
    #[arg(long)]
    pub branch: Option<String>,
    /// A folder of the repository (default: this folder).
    #[arg(long)]
    pub repo: Option<PathBuf>,
    /// Share these folder names instead of node_modules, .venv and target (repeatable).
    #[arg(long = "share")]
    pub share: Vec<String>,
    /// Share nothing: only the checkout.
    #[arg(long)]
    pub no_share: bool,
}

/// One folder a new worktree got, or why not.
#[derive(Debug, PartialEq, Eq)]
pub struct Shared {
    /// Relative to the checkout's top.
    pub path: PathBuf,
    pub ok: bool,
}

fn git(dir: &Path, args: &[&str]) -> Option<String> {
    let out = Command::new("git")
        .arg("-C")
        .arg(dir)
        .args(args)
        .stdin(Stdio::null())
        .stderr(Stdio::null())
        .output()
        .ok()?;
    out.status.success().then(|| String::from_utf8_lossy(&out.stdout).trim().to_owned())
}

/// The folders named in `names` under `top`, at most [`DEPTH`] deep, never inside one another,
/// a hidden folder or a nested repository; relative to `top`, sorted.
pub fn candidates(top: &Path, names: &[String]) -> Vec<PathBuf> {
    fn walk(dir: &Path, rel: &Path, depth: usize, names: &[String], out: &mut Vec<PathBuf>) {
        let Ok(entries) = std::fs::read_dir(dir) else { return };
        let mut entries: Vec<_> = entries.flatten().collect();
        entries.sort_by_key(std::fs::DirEntry::file_name);
        for entry in entries {
            let name = entry.file_name().to_string_lossy().into_owned();
            // A real folder: a link is never followed out of the checkout.
            if !entry.file_type().is_ok_and(|t| t.is_dir()) {
                continue;
            }
            if names.contains(&name) {
                out.push(rel.join(&name));
            } else if depth < DEPTH && !name.starts_with('.') && !entry.path().join(".git").exists()
            {
                walk(&entry.path(), &rel.join(&name), depth.saturating_add(1), names, out);
            }
        }
    }
    let mut out = Vec::new();
    walk(top, Path::new(""), 1, names, &mut out);
    out.truncate(MAX_SHARED);
    out
}

/// Clones `from` to the new path `to` copy-on-write; false when the disk cannot (nothing is left).
fn clone_tree(from: &Path, to: &Path) -> bool {
    let mut cp = Command::new("cp");
    if cfg!(target_os = "macos") {
        cp.args(["-c", "-R", "-p"]);
    } else {
        cp.args(["-a", "--reflink=always"]);
    }
    let done = cp
        .arg(from)
        .arg(to)
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .status()
        .is_ok_and(|s| s.success());
    if !done {
        // What a refused clone left: this command's own new folder, never the source.
        let _ = std::fs::remove_dir_all(to);
    }
    done
}

/// Whether a file clones from `from`'s disk into `to`'s: one empty probe, removed.
fn can_clone(from: &Path, to: &Path) -> bool {
    let probe = from.join(format!(".cmux-clone-probe-{}", std::process::id()));
    let landed = to.join(format!(".cmux-clone-probe-{}", std::process::id()));
    let ok = std::fs::write(&probe, b"probe").is_ok() && {
        let mut cp = Command::new("cp");
        if cfg!(target_os = "macos") {
            cp.arg("-c");
        } else {
            cp.arg("--reflink=always");
        }
        cp.arg(&probe).arg(&landed).stderr(Stdio::null()).status().is_ok_and(|s| s.success())
    };
    let _ = std::fs::remove_file(&probe);
    let _ = std::fs::remove_file(&landed);
    ok
}

/// Shares `source`'s ignored dependency folders into the worktree at `root`. `Err` names why
/// nothing was shared.
pub fn share(source: &Path, root: &Path, names: &[String]) -> Result<Vec<Shared>, String> {
    let found: Vec<PathBuf> = candidates(source, names)
        .into_iter()
        // Only what git ignores: a tracked folder is already checked out.
        .filter(|rel| git(source, &["check-ignore", "-q", "--", &rel.to_string_lossy()]).is_some())
        .filter(|rel| !root.join(rel).exists())
        .collect();
    if found.is_empty() {
        return Ok(Vec::new());
    }
    if !can_clone(source, root) {
        return Err("this disk cannot share files between checkouts (no copy-on-write), so \
installed dependencies were not carried over: run the project's install here"
            .into());
    }
    Ok(found
        .into_iter()
        .map(|rel| {
            let to = root.join(&rel);
            let ok = to.parent().is_some_and(|p| std::fs::create_dir_all(p).is_ok())
                && clone_tree(&source.join(&rel), &to);
            Shared { path: rel, ok }
        })
        .collect())
}

/// What an add made, for the CLI and the `worktree_add` tool.
pub struct Made {
    pub ensured: crate::subsession_worktree::Ensured,
    pub shared: Vec<Shared>,
    pub note: Option<String>,
    pub checkout_secs: f64,
    pub secs: f64,
}

impl Made {
    pub fn json(&self) -> serde_json::Value {
        let paths = |ok: bool| -> Vec<&PathBuf> {
            self.shared.iter().filter(|s| s.ok == ok).map(|s| &s.path).collect()
        };
        let w = &self.ensured.worktree;
        json!({
            "path": w.root, "cwd": w.cwd, "branch": w.branch, "base": w.base,
            "reused": self.ensured.reused, "shared": paths(true), "notShared": paths(false),
            "note": self.note, "checkoutSecs": self.checkout_secs, "secs": self.secs,
        })
    }

    pub fn text(&self) -> String {
        let w = &self.ensured.worktree;
        let how = match self.ensured.reused {
            Some("worktree") => "already there",
            Some(_) => "new folder on its existing branch",
            None => "new",
        };
        let mut lines =
            vec![format!("{} on {} ({how}, {:.1}s)", w.cwd.display(), w.branch, self.secs)];
        let carried: Vec<String> =
            self.shared.iter().filter(|s| s.ok).map(|s| s.path.display().to_string()).collect();
        if !carried.is_empty() {
            lines.push(format!("  shared copy-on-write: {}", carried.join(", ")));
        }
        for missed in self.shared.iter().filter(|s| !s.ok) {
            lines.push(format!("  not shared: {}", missed.path.display()));
        }
        if let Some(note) = &self.note {
            lines.push(format!("  note: {note}"));
        }
        lines.join("\n")
    }
}

/// The add itself, from `folder` when `--repo` names none.
pub fn make(args: AddArgs, folder: PathBuf) -> Result<Made> {
    let started = Instant::now();
    let folder = args.repo.unwrap_or(folder);
    let source = git(&folder, &["rev-parse", "--show-toplevel"])
        .map(PathBuf::from)
        .ok_or_else(|| anyhow!("{} is not in a git repository", folder.display()))?;
    let ensured = match args.branch.as_deref() {
        Some(branch) => {
            ensure_worktree_with_branch(&folder, &args.name, args.base.as_deref(), branch)
        }
        None => ensure_worktree(&folder, &args.name, args.base.as_deref()),
    }
    .map_err(|e| anyhow!(e))?;
    let checkout_secs = started.elapsed().as_secs_f64();
    let names: Vec<String> = if args.share.is_empty() {
        SHARED.iter().map(|s| (*s).to_owned()).collect()
    } else {
        args.share
    };
    let (shared, note) = if args.no_share || ensured.reused == Some("worktree") {
        (Vec::new(), None)
    } else {
        match share(&source, &ensured.worktree.root, &names) {
            Ok(shared) => (shared, None),
            Err(why) => (Vec::new(), Some(why)),
        }
    };
    Ok(Made { ensured, shared, note, checkout_secs, secs: started.elapsed().as_secs_f64() })
}

pub fn run(args: AddArgs, json_out: bool) -> Result<()> {
    let made = make(args, std::env::current_dir()?)?;
    if json_out {
        print_json(&made.json());
    } else {
        println!("{}", made.text());
    }
    Ok(())
}

#[cfg(all(test, acpmux_tests_cli))]
#[path = "worktree_add_tests.rs"]
mod tests;
