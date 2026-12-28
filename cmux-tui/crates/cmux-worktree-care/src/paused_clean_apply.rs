//! Applying a paused-disk auto-clean plan (cmuxterm-hq RFD 0144 piece 10), off by default.
//!
//! [`apply`] makes a fresh [`plan`](crate::paused_clean::plan) and, only when
//! [`ApplyOptions::enabled`] is set, removes its items. Before each removal it checks again:
//! the item is still there and is not a link, it lies inside the checkout or one of the cache
//! folders the plan was given, and nothing under it is held by the never-delete rules
//! ([`NeverDelete::holds_tree`]; an inspection that runs out keeps the item). What it frees
//! comes back as one notice row for the chat, in place of an ask (RFD 0144: notice rows, not
//! asks). Off, it returns the same plan and removes nothing, which is the shadow step.

use crate::never_delete::NeverDelete;
use crate::paused_clean::{Item, Options, Plan, Why, plan};
use serde::Serialize;
use std::path::{Path, PathBuf};

#[derive(Debug, Clone, Default)]
pub struct ApplyOptions {
    /// Off by default: nothing is removed until a caller turns this on.
    pub enabled: bool,
    /// The home folder the never-delete globs are relative to.
    pub home: PathBuf,
    pub never_delete: NeverDelete,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Kept {
    pub path: PathBuf,
    pub why: String,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Applied {
    pub enabled: bool,
    pub plan: Plan,
    pub removed: Vec<Item>,
    pub kept: Vec<Kept>,
    pub freed_bytes: u64,
    /// The chat's notice row, when anything was freed.
    pub notice: Option<String>,
}

/// Plans the checkout at `root` and, when enabled, removes what the plan names. Blocking.
pub fn apply(root: &Path, options: &Options, apply: &ApplyOptions) -> Applied {
    let plan = plan(root, options);
    let mut removed = Vec::new();
    let mut kept = Vec::new();
    if apply.enabled {
        for item in &plan.items {
            match check(root, options, apply, item) {
                Err(why) => kept.push(Kept { path: item.path.clone(), why }),
                Ok(is_dir) => {
                    let gone = if item.why == Why::EndedWorktree {
                        crate::paused_clean_worktrees::remove(root, &item.path)
                    } else if is_dir {
                        std::fs::remove_dir_all(&item.path)
                    } else {
                        std::fs::remove_file(&item.path)
                    };
                    match gone {
                        Ok(()) => removed.push(item.clone()),
                        Err(e) => kept.push(Kept { path: item.path.clone(), why: e.to_string() }),
                    }
                }
            }
        }
    }
    let freed_bytes = removed.iter().map(|i| i.bytes).sum();
    let notice = notice(&removed, freed_bytes, &plan);
    Applied { enabled: apply.enabled, plan, removed, kept, freed_bytes, notice }
}

/// Whether `item` may go now, and whether it is a folder.
fn check(
    root: &Path,
    options: &Options,
    apply: &ApplyOptions,
    item: &Item,
) -> Result<bool, String> {
    let meta = std::fs::symlink_metadata(&item.path).map_err(|_| "gone".to_owned())?;
    if meta.file_type().is_symlink() {
        return Err("a link".to_owned());
    }
    let inside = match item.why {
        Why::BuildOutput => {
            let inside = item.path.starts_with(root) && item.path != root;
            if inside {
                crate::delete_guard::check_delete(&item.path, root, false)?;
            }
            inside
        }
        Why::StaleCache => {
            let cache = options.cache_roots.iter().find(|cache| {
                item.path.parent() == Some(cache.as_path())
                    && crate::paused_clean::separate_cache(root, cache)
            });
            match cache {
                Some(cache) => {
                    crate::delete_guard::check_delete(&item.path, cache, false)?;
                    true
                }
                None => false,
            }
        }
        Why::EndedWorktree => {
            crate::paused_clean_worktrees::recheck(root, options, &item.path)?;
            crate::delete_guard::check_worktree(&item.path)?;
            true
        }
    };
    if !inside {
        return Err("outside the folders it was planned in".to_owned());
    }
    if let Some(why) = apply.never_delete.holds_tree(&apply.home, &item.path) {
        return Err(format!("never-delete: {why}"));
    }
    if item.why == Why::BuildOutput {
        if !meta.is_dir() {
            return Err("build folder replaced".into());
        }
        let deadline = crate::inventory_fs::deadline_after(crate::inventory::DATA_WALK);
        crate::repository_boundary::check(root, &item.path, deadline)?;
    }
    Ok(meta.is_dir())
}

fn gib(bytes: u64) -> String {
    format!("{:.1} GiB", bytes as f64 / f64::from(1u32 << 30))
}

fn count(n: usize, one: &str, many: &str) -> String {
    format!("{n} {}", if n == 1 { one } else { many })
}

/// One line for the chat: what auto-clean freed, and where the disk stands against its limit.
fn notice(removed: &[Item], freed: u64, plan: &Plan) -> Option<String> {
    if removed.is_empty() {
        return None;
    }
    let builds = removed.iter().filter(|i| i.why == Why::BuildOutput).count();
    let caches = removed.iter().filter(|i| i.why == Why::StaleCache).count();
    let worktrees = removed.iter().filter(|i| i.why == Why::EndedWorktree).count();
    let mut parts = Vec::new();
    if builds > 0 {
        parts.push(count(builds, "build folder", "build folders"));
    }
    if caches > 0 {
        parts.push(count(caches, "cache unused for a week", "caches unused for a week"));
    }
    if worktrees > 0 {
        parts.push(count(worktrees, "unused worktree", "unused worktrees"));
    }
    let mut line = format!(
        "Auto-clean freed {} on the paused disk ({}); the checkout was not touched.",
        gib(freed),
        parts.join(", ")
    );
    if plan.over_included_after > 0 {
        line.push_str(&format!(
            " It still uses {} past the {} included.",
            gib(plan.over_included_after),
            gib(plan.included_bytes)
        ));
    }
    Some(line)
}

#[cfg(all(test, unix))]
#[path = "paused_clean_apply_tests.rs"]
mod tests;
