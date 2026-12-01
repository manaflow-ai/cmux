//! `acpmux session move-leftovers`: the copies of a checkout that earlier versions of `session
//! move` left beside a folder (`NAME.moved.XXXXXX`, one per move into a folder that already held
//! anything, never removed; `session_move_unbundle.rs` no longer makes them). Lists them, and
//! with `--remove` removes the ones that lose nothing:
//!
//! - a git checkout (a folder of plain files may be the only copy of them: kept),
//! - no chat on this machine runs in it (the daemon's list; it must answer),
//! - nothing uncommitted, untracked or stashed in it,
//! - its commits are elsewhere: the chat that ran in it moved on (a move carries every branch),
//!   or every branch's commit is in the folder it sits beside or in a copy kept by this pass.
//!
//! Where it looks: beside every folder a chat on this machine runs or ran in, and its parents,
//! plus each `--in` folder.

use super::*;
use std::collections::BTreeSet;

/// One copy found, and whether it can go (`Err`: why it stays).
#[derive(Debug)]
pub(crate) struct Leftover {
    pub(crate) path: PathBuf,
    pub(crate) verdict: std::result::Result<(), String>,
    pub(crate) removed: bool,
}

/// A copy's name: `NAME.moved.` and mktemp's six characters.
pub(crate) fn is_leftover_name(name: &str) -> bool {
    name.rsplit_once(".moved.").is_some_and(|(stem, tail)| {
        !stem.is_empty() && tail.len() == 6 && tail.bytes().all(|b| b.is_ascii_alphanumeric())
    })
}

/// The folder a copy sits beside: its name without `.moved.XXXXXX`.
fn original_of(copy: &Path) -> Option<PathBuf> {
    let name = copy.file_name()?.to_str()?;
    let (stem, _) = name.rsplit_once(".moved.")?;
    Some(copy.with_file_name(stem))
}

/// The copies in each folder of `parents`, newest first (the newest is the one kept when
/// copies hold the same commits).
pub(crate) fn find_leftovers(parents: &BTreeSet<PathBuf>) -> Vec<PathBuf> {
    let mut found: Vec<(std::time::SystemTime, PathBuf)> = Vec::new();
    for parent in parents {
        let Ok(entries) = std::fs::read_dir(parent) else { continue };
        for entry in entries.flatten() {
            let name = entry.file_name();
            let is_dir = entry.file_type().is_ok_and(|t| t.is_dir());
            if is_dir && name.to_str().is_some_and(is_leftover_name) {
                let at =
                    entry.metadata().and_then(|m| m.modified()).unwrap_or(std::time::UNIX_EPOCH);
                found.push((at, entry.path()));
            }
        }
    }
    found.sort_by(|a, b| b.0.cmp(&a.0).then_with(|| a.1.cmp(&b.1)));
    found.dedup_by(|a, b| a.1 == b.1);
    found.into_iter().map(|(_, p)| p).collect()
}

/// Where to look: the folder each chat's `cwd` is in, and the parents of its folders up to the
/// root (not the root itself), plus `extra`.
pub(crate) fn search_parents(cwds: &[String], extra: &[PathBuf]) -> BTreeSet<PathBuf> {
    let mut parents: BTreeSet<PathBuf> = extra.iter().cloned().collect();
    for cwd in cwds {
        for dir in Path::new(cwd).ancestors().skip(1) {
            if dir.parent().is_none() {
                break;
            }
            parents.insert(dir.to_path_buf());
        }
    }
    parents
}

fn git_out(dir: &Path, args: &[&str]) -> Option<String> {
    let out = StdCommand::new("git")
        .args(["-c", "core.fsmonitor=false", "-C"])
        .arg(dir)
        .args(args)
        .stdin(std::process::Stdio::null())
        .output()
        .ok()?;
    out.status.success().then(|| String::from_utf8_lossy(&out.stdout).trim().to_owned())
}

fn is_top(dir: &Path) -> bool {
    let (Some(top), Ok(real)) =
        (git_out(dir, &["rev-parse", "--show-toplevel"]), dir.canonicalize())
    else {
        return false;
    };
    Path::new(&top).canonicalize().is_ok_and(|t| t == real)
}

fn has_commit(repo: &Path, sha: &str) -> bool {
    is_top(repo) && git_out(repo, &["cat-file", "-e", &format!("{sha}^{{commit}}")]).is_some()
}

/// Whether `copy` can go. `busy`: folders chats here run in; `moved_away`: folders chats ran in
/// before they moved on; `keepers`: copies already kept this pass.
pub(crate) fn judge(
    copy: &Path,
    busy: &[String],
    moved_away: &[String],
    keepers: &[PathBuf],
) -> std::result::Result<(), String> {
    let real = copy.canonicalize().unwrap_or_else(|_| copy.to_path_buf());
    let inside = |cwd: &String| {
        let cwd = Path::new(cwd);
        cwd.starts_with(copy) || cwd.starts_with(&real)
    };
    if let Some(cwd) = busy.iter().find(|c| inside(c)) {
        return Err(format!("a chat here runs in {cwd}"));
    }
    if !is_top(copy) {
        return Err("not a git checkout: its files may be the only copy".into());
    }
    match git_out(copy, &["status", "--porcelain", "--ignore-submodules=none"]) {
        Some(s) if s.is_empty() => {}
        Some(_) => return Err("it holds uncommitted or untracked work".into()),
        None => return Err("git status failed in it".into()),
    }
    match git_out(copy, &["stash", "list"]) {
        Some(s) if s.is_empty() => {}
        _ => return Err("it holds stashed work".into()),
    }
    if moved_away.iter().any(inside) {
        return Ok(());
    }
    let tips = git_out(copy, &["for-each-ref", "--format=%(objectname)", "refs/heads"])
        .ok_or_else(|| "its branches could not be read".to_owned())?;
    let elsewhere: Vec<PathBuf> =
        original_of(copy).into_iter().chain(keepers.iter().cloned()).collect();
    for tip in tips.lines().filter(|l| !l.is_empty()) {
        if !elsewhere.iter().any(|repo| has_commit(repo, tip)) {
            let short = tip.get(..12).unwrap_or(tip);
            return Err(format!("its commit {short} is in no folder beside it"));
        }
    }
    Ok(())
}

/// Judges each of `found` in order (newest first), removing the ones that can go when `remove`.
pub(crate) fn sweep(
    found: Vec<PathBuf>,
    busy: &[String],
    moved_away: &[String],
    remove: bool,
) -> Vec<Leftover> {
    let mut keepers: Vec<PathBuf> = Vec::new();
    let mut out = Vec::new();
    for path in found {
        let verdict = judge(&path, busy, moved_away, &keepers);
        let mut removed = false;
        match &verdict {
            Err(_) => keepers.push(path.clone()),
            Ok(()) if remove => match std::fs::remove_dir_all(&path) {
                Ok(()) => removed = true,
                Err(e) => {
                    out.push(Leftover {
                        path: path.clone(),
                        verdict: Err(format!("removing it failed: {e}")),
                        removed: false,
                    });
                    keepers.push(path);
                    continue;
                }
            },
            Ok(()) => {}
        }
        out.push(Leftover { path, verdict, removed });
    }
    out
}

pub(crate) async fn run(
    parsed: crate::cli::command::MoveLeftoversArgs,
    json_out: bool,
) -> Result<()> {
    let crate::cli::command::MoveLeftoversArgs { remove, dirs: extra } = parsed;
    let client = connect(true).await?;
    let list = client.whole_list(method::MUX_SESSIONS, json!({})).await?;
    let rows = list.get("sessions").and_then(Value::as_array).cloned().unwrap_or_default();
    let busy = super::unbundle::busy_in(&rows);
    let local = rows.iter().filter(|s| s.get("peer").is_none_or(Value::is_null));
    let cwds: Vec<String> = local
        .clone()
        .filter_map(|s| s.get("cwd").and_then(Value::as_str).map(str::to_owned))
        .collect();
    let moved_away: Vec<String> = local
        .filter(|s| s.get("movedTo").is_some_and(|m| !m.is_null()))
        .filter_map(|s| s.get("cwd").and_then(Value::as_str).map(str::to_owned))
        .collect();
    let found = find_leftovers(&search_parents(&cwds, &extra));
    let swept = tokio::task::spawn_blocking({
        let (busy, moved_away) = (busy.clone(), moved_away.clone());
        move || sweep(found, &busy, &moved_away, remove)
    })
    .await?;
    if json_out {
        let rows: Vec<Value> = swept
            .iter()
            .map(|l| {
                json!({"path": l.path, "removable": l.verdict.is_ok(),
                       "kept": l.verdict.as_ref().err(), "removed": l.removed})
            })
            .collect();
        print_json(&json!({"leftovers": rows}));
        return Ok(());
    }
    {
        if swept.is_empty() {
            println!("no copies left by earlier moves");
        }
        for l in &swept {
            match (&l.verdict, l.removed) {
                (Ok(()), true) => println!("removed {}", l.path.display()),
                (Ok(()), false) => println!("can go: {}", l.path.display()),
                (Err(why), _) => println!("kept: {} ({why})", l.path.display()),
            }
        }
        let can_go = swept.iter().filter(|l| l.verdict.is_ok() && !l.removed).count();
        if can_go > 0 {
            println!("{can_go} can go: run again with --remove to remove them");
        }
    }
    Ok(())
}

#[cfg(test)]
#[path = "session_move_leftovers_tests.rs"]
mod tests;
