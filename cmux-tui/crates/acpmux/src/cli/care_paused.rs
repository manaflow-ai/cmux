//! `cmux care paused-clean ROOT`: the runner for RFD 0144 piece 10's paused-disk auto-clean
//! (`cmux_worktree_care::paused_clean_apply`). Whoever holds a paused agent machine's disk runs
//! it there, so the clean costs no awake time.
//!
//! Off by default: without `--apply` it prints the plan (what would go, the disk against its
//! 20 GiB included and 64 GiB cap) and removes nothing. With `--apply` it removes the plan's
//! build output and stale caches, each re-checked first (links, folder bounds, the machine's
//! never-delete list), and prints the one notice row the chat shows for it. Never the checkout's
//! tracked or untracked files.

use std::path::{Path, PathBuf};

use anyhow::{Result, anyhow};
use cmux_worktree_care::never_delete::NeverDelete;
use cmux_worktree_care::paused_clean::Options;
use cmux_worktree_care::paused_clean_apply::{Applied, ApplyOptions, apply};

use crate::cli::output::print_json;

/// The paused-clean run for `root`: the plan, or (with `apply_on`) the plan applied.
pub fn run_at(
    root: &Path,
    caches: Vec<PathBuf>,
    home: &Path,
    never_delete: NeverDelete,
    apply_on: bool,
    ended_worktrees: bool,
) -> Applied {
    let options = Options { cache_roots: caches, ended_worktrees, ..Options::default() };
    let apply_options = ApplyOptions { enabled: apply_on, home: home.to_path_buf(), never_delete };
    apply(root, &options, &apply_options)
}

pub fn run(
    root: PathBuf,
    caches: Vec<PathBuf>,
    apply_on: bool,
    ended_worktrees: bool,
    json_out: bool,
) -> Result<()> {
    let home = dirs::home_dir().ok_or_else(|| anyhow!("no home folder"))?;
    let cwd = std::env::current_dir()?;
    let absolute = |p: PathBuf| if p.is_absolute() { p } else { cwd.join(p) };
    let root = absolute(root);
    if !root.is_dir() {
        return Err(anyhow!("{} is not a folder", root.display()));
    }
    let caches: Vec<PathBuf> = caches.into_iter().map(absolute).collect();
    let (never_delete, problems) = NeverDelete::load(&home);
    if apply_on && !problems.is_empty() {
        // An unreadable never-delete file could hide a rule: remove nothing.
        return Err(anyhow!(
            "never-delete list unreadable, nothing removed: {}",
            problems.join("; ")
        ));
    }
    let applied = run_at(&root, caches, &home, never_delete, apply_on, ended_worktrees);
    if json_out {
        print_json(&serde_json::json!(applied));
    } else {
        for line in lines(&applied) {
            println!("{line}");
        }
    }
    Ok(())
}

fn gib(bytes: u64) -> String {
    format!("{:.1} GiB", bytes as f64 / f64::from(1u32 << 30))
}

/// The human output: one line per planned item, then the totals and the notice.
pub fn lines(applied: &Applied) -> Vec<String> {
    let plan = &applied.plan;
    let mut out = Vec::new();
    for item in &plan.items {
        let state = if !applied.enabled {
            "would remove"
        } else if applied.removed.iter().any(|r| r.path == item.path) {
            "removed"
        } else {
            "kept"
        };
        out.push(format!("{state:<12} {:>9}  {}", gib(item.bytes), item.path.display()));
    }
    for kept in &applied.kept {
        out.push(format!("kept         {}: {}", kept.path.display(), kept.why));
    }
    out.push(format!(
        "checkout {} of {} included ({} cap); {} past included after the clean{}",
        gib(plan.checkout_bytes),
        gib(plan.included_bytes),
        gib(plan.cap_bytes),
        gib(plan.over_included_after),
        if plan.partial { " (partial walk: a lower bound)" } else { "" }
    ));
    if let Some(skipped) = plan.build_output_skipped {
        out.push(format!("build output not planned: {skipped}"));
    }
    if applied.enabled {
        out.push(format!("freed {}", gib(applied.freed_bytes)));
        if let Some(notice) = &applied.notice {
            out.push(format!("notice: {notice}"));
        }
    } else {
        out.push(format!("would free {} (plan only; --apply removes it)", gib(plan.reclaim_bytes)));
    }
    out
}

#[cfg(all(test, acpmux_tests_cli, unix))]
#[path = "care_paused_tests.rs"]
mod tests;
