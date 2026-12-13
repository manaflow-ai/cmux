//! Streaming filesystem and Git discovery for Cloud folder projections.
//!
//! Feeds discovered entries straight into [`super::sort::RunSorter`] without buffering a full
//! `LocalSet` in memory, using a single `fstatat` per entry (`place::Dir::entry_meta`).

use std::collections::{BTreeSet, HashSet};
use std::path::Path;

use anyhow::Context as _;

use super::super::listed::link_at;
use super::super::local::{
    GitDirs, GitPick, borrowed_object, borrowed_objects, borrowed_skipped, checked_out_submodules,
    git_listing, git_pick, git_state_path, heavy_folder, holdable, is_per_worktree, permissions_of,
    swapped, worktree_root,
};
use super::super::place;
use super::super::skips;
use super::plain::discover_plain;
use super::sort::{
    ORIGIN_ALT, ORIGIN_MADE, ORIGIN_NONE, ORIGIN_ROOT, PRIO_BORROWED, PRIO_CARRY,
    PRIO_EXPLICIT_DIR, PRIO_GIT_COMMON, PRIO_GIT_OWN, PRIO_REAL, PRIO_UNTRACKED, REC_DIR, REC_FILE,
    REC_LINK, RunSorter, SortedRuns, StagedRecord,
};
use super::{CarryFiles, mtime_ns};

/// Output of streaming discovery: replayable sorted runs plus explicit root/harness folders when
/// `head_only` ran.
pub(super) struct Discovered {
    pub runs: SortedRuns,
    pub dirs: Vec<String>,
    /// The folders `skip` named that the walk met and left unwalked (a plain folder's only).
    pub skipped: Vec<String>,
}

/// Discovers `folder` directly into a bounded-memory external sorter. A plain folder's whole
/// listing walks no folder `skip` names ([`super::fit_hint`]); a repository's ignores `skip`.
pub(super) fn discover(
    folder: &Path,
    head_only: bool,
    extra_dirs: &[String],
    carry: Option<&CarryFiles>,
    skip: &HashSet<String>,
) -> anyhow::Result<Discovered> {
    let mut sorter = RunSorter::new()?;
    let mut head_dirs = Vec::new();
    let mut skipped = Vec::new();
    if let Some(git_dirs) = GitDirs::of(folder)? {
        discover_git(folder, &git_dirs, head_only, carry, &mut sorter, &mut head_dirs)?;
    } else {
        discover_plain(folder, head_only, skip, &mut sorter, &mut head_dirs, &mut skipped)?;
    }
    for dir in extra_dirs {
        push_explicit_dir(&mut sorter, dir)?;
    }
    if head_only {
        for dir in &head_dirs {
            push_explicit_dir(&mut sorter, dir)?;
        }
    }
    let runs = sorter.finish()?;
    Ok(Discovered { runs, dirs: head_dirs, skipped })
}

fn push_explicit_dir(sorter: &mut RunSorter, dir: &str) -> anyhow::Result<()> {
    if dir.is_empty() {
        return Ok(());
    }
    sorter.push(StagedRecord {
        nul_key: StagedRecord::key_bytes(dir),
        priority: PRIO_EXPLICIT_DIR,
        rec_kind: REC_DIR,
        origin_kind: ORIGIN_NONE,
        has_id: false,
        mode: 0o755,
        size: 0,
        mtime_ns: 0,
        dev: 0,
        ino: 0,
        aux_a: 0,
        aux_b: 0,
        text_a: Vec::new(),
        text_b: Vec::new(),
    })
}

fn discover_git(
    folder: &Path,
    git: &GitDirs,
    head_only: bool,
    carry: Option<&CarryFiles>,
    sorter: &mut RunSorter,
    head_dirs: &mut Vec<String>,
) -> anyhow::Result<()> {
    let top = place::Dir::open(folder)?;
    let mut chain = place::Chain::default();
    if head_only {
        let (paths, root_dirs) = worktree_root(folder)?;
        *head_dirs = root_dirs;
        for chunk in paths.chunks(256) {
            let specs: Vec<&str> = chunk.iter().map(String::as_str).collect();
            stream_git_worktree(folder, &top, &mut chain, &specs, sorter)?;
        }
    } else {
        stream_git_worktree(folder, &top, &mut chain, &[], sorter)?;
    }
    stream_git_state(folder, git, sorter)?;
    if !head_only
        && let Some(carry) = carry
        && !git.own.join("cmux-carry.base").exists()
        && !git.own.join("cmux-carry.pack").exists()
        && !git.common.join("cmux-carry.base").exists()
        && !git.common.join("cmux-carry.pack").exists()
    {
        let carry_root_id = sorter.register_alt_root(carry.folder.clone())?;
        for (target, sub_name, path) in [
            (".git/cmux-carry.base", "carry.base", &carry.base_path),
            (".git/cmux-carry.pack", "carry.pack", &carry.pack_path),
        ] {
            if let Ok(meta) = std::fs::symlink_metadata(path)
                && meta.is_file()
            {
                sorter.push(StagedRecord {
                    nul_key: StagedRecord::key_bytes(target),
                    priority: PRIO_CARRY,
                    rec_kind: REC_FILE,
                    origin_kind: ORIGIN_ALT,
                    has_id: false,
                    mode: 0o600,
                    size: meta.len(),
                    mtime_ns: mtime_ns(&meta),
                    dev: 0,
                    ino: 0,
                    aux_a: u64::from(carry_root_id),
                    aux_b: 0,
                    text_a: sub_name.as_bytes().to_vec(),
                    text_b: Vec::new(),
                })?;
            }
        }
    }
    Ok(())
}

fn stream_git_worktree(
    folder: &Path,
    top: &place::Dir,
    chain: &mut place::Chain,
    pathspec: &[&str],
    sorter: &mut RunSorter,
) -> anyhow::Result<()> {
    stream_git_worktree_inner(folder, folder, top, chain, pathspec, "", sorter)
}

fn stream_git_worktree_inner(
    root: &Path,
    repo_dir: &Path,
    top: &place::Dir,
    chain: &mut place::Chain,
    pathspec: &[&str],
    prefix: &str,
    sorter: &mut RunSorter,
) -> anyhow::Result<()> {
    let submodules = checked_out_submodules(repo_dir);
    let mut inside: Vec<String> = Vec::new();
    let mut last_cached: Option<String> = None;

    let run_listing = |options: &[&str],
                       emit: &mut dyn FnMut(Vec<u8>) -> anyhow::Result<()>|
     -> anyhow::Result<()> {
        let mut args = vec!["--literal-pathspecs", "ls-files", "-z"];
        args.extend_from_slice(options);
        args.push("--");
        args.extend_from_slice(pathspec);
        git_listing(repo_dir, &args, emit)
    };

    // `--cached` arrives in sorted index order; deduplicate conflicted stages with one string.
    run_listing(&["--cached"], &mut |raw| {
        let Ok(path) = String::from_utf8(raw) else {
            return Ok(());
        };
        if last_cached.as_deref() == Some(path.as_str()) {
            return Ok(());
        }
        last_cached = Some(path.clone());
        if submodules.contains(&path) {
            inside.push(path);
            return Ok(());
        }
        let full_rel = if prefix.is_empty() { path } else { format!("{prefix}{path}") };
        stage_working_entry(root, top, chain, &full_rel, false, sorter)
    })?;

    for submodule in inside {
        let sub_prefix = format!("{prefix}{submodule}/");
        stream_git_worktree_inner(
            root,
            &repo_dir.join(&submodule),
            top,
            chain,
            &[],
            &sub_prefix,
            sorter,
        )?;
        let dotgit = format!("{sub_prefix}.git");
        stage_working_entry(root, top, chain, &dotgit, false, sorter)?;
    }

    let mut heavy_seen: BTreeSet<String> = BTreeSet::new();
    run_listing(&["--others", "--exclude-standard"], &mut |raw| {
        let Ok(path) = String::from_utf8(raw) else {
            return Ok(());
        };
        let full_rel = if prefix.is_empty() { path } else { format!("{prefix}{path}") };
        if let Some(heavy) = heavy_folder(root, &full_rel) {
            heavy_seen.insert(heavy.to_owned());
            return Ok(());
        }
        if skips::secret_at(root, &full_rel)
            .or_else(|| skips::credential(&full_rel, false))
            .is_some()
        {
            return Ok(());
        }
        stage_working_entry(root, top, chain, &full_rel, true, sorter)
    })?;
    let _ = heavy_seen;
    Ok(())
}

fn stage_working_entry(
    root: &Path,
    top: &place::Dir,
    chain: &mut place::Chain,
    relative: &str,
    untracked: bool,
    sorter: &mut RunSorter,
) -> anyhow::Result<()> {
    if !holdable(relative) {
        return Ok(());
    }
    let priority = if untracked { PRIO_UNTRACKED } else { PRIO_REAL };
    match chain.parent_of(top, relative) {
        Ok(Some((dir, name))) => {
            let (entry, meta) = dir.entry_meta(name)?;
            match entry {
                place::Entry::File { mode } => {
                    let Some(meta) = meta else {
                        return Ok(());
                    };
                    sorter.push(StagedRecord {
                        nul_key: StagedRecord::key_bytes(relative),
                        priority,
                        rec_kind: REC_FILE,
                        origin_kind: ORIGIN_ROOT,
                        has_id: true,
                        mode: permissions_of(mode),
                        size: meta.size,
                        mtime_ns: meta.mtime_ns,
                        dev: meta.id.0,
                        ino: meta.id.1,
                        aux_a: 0,
                        aux_b: 0,
                        text_a: Vec::new(),
                        text_b: Vec::new(),
                    })
                }
                place::Entry::Link => {
                    let full_path = root.join(relative);
                    let mtime_ns = meta.map_or(0, |m| m.mtime_ns);
                    if let Some(Ok(kept)) = link_at(root, relative, &full_path, dir, name)? {
                        sorter.push(StagedRecord {
                            nul_key: StagedRecord::key_bytes(relative),
                            priority,
                            rec_kind: REC_LINK,
                            origin_kind: ORIGIN_NONE,
                            has_id: false,
                            mode: 0o777,
                            size: kept.target.len() as u64,
                            mtime_ns,
                            dev: 0,
                            ino: 0,
                            aux_a: 0,
                            aux_b: 0,
                            text_a: kept.target.into_bytes(),
                            text_b: kept.here.map(String::into_bytes).unwrap_or_default(),
                        })?;
                    }
                    Ok(())
                }
                place::Entry::Missing | place::Entry::Dir | place::Entry::Other => Ok(()),
            }
        }
        Ok(None) => Ok(()),
        Err(error) if swapped(&error) => Ok(()),
        Err(error) => Err(error).with_context(|| format!("cannot read {relative}")),
    }
}

fn stream_git_state(folder: &Path, git: &GitDirs, sorter: &mut RunSorter) -> anyhow::Result<()> {
    let linked = git.own != git.common;
    let common_root_id = sorter.register_alt_root(git.common.clone())?;
    let common_dir = place::Dir::open(&git.common)?;
    walk_git_dir(
        folder,
        &common_dir,
        &git.common,
        "",
        common_root_id,
        PRIO_GIT_COMMON,
        &|rel| !linked || !is_per_worktree(rel),
        sorter,
    )?;
    if linked {
        let own_root_id = sorter.register_alt_root(git.own.clone())?;
        let own_dir = place::Dir::open(&git.own)?;
        walk_git_dir(
            folder,
            &own_dir,
            &git.own,
            "",
            own_root_id,
            PRIO_GIT_OWN,
            &|rel| rel != "commondir" && rel != "gitdir",
            sorter,
        )?;
    }
    for borrowed in borrowed_objects(&git.common.join("objects"))? {
        let borrowed_id = sorter.register_alt_root(borrowed.clone())?;
        let handle = place::Dir::open(&borrowed)?;
        walk_borrowed_objects(folder, &handle, &borrowed, "", borrowed_id, sorter)?;
    }
    Ok(())
}

#[allow(clippy::too_many_arguments, reason = "recursive git-state walker passes immutable context")]
fn walk_git_dir(
    top: &Path,
    dir: &place::Dir,
    root: &Path,
    prefix: &str,
    alt_root_id: u32,
    priority: u8,
    allow_file: &dyn Fn(&str) -> bool,
    sorter: &mut RunSorter,
) -> anyhow::Result<()> {
    let mut subdirs: Vec<(String, String)> = Vec::new();
    let mut visit_err: Option<anyhow::Error> = None;
    dir.for_each_name(|raw| {
        if visit_err.is_some() {
            return Ok(());
        }
        let Ok(name) = std::str::from_utf8(raw) else {
            return Ok(());
        };
        let relative = if prefix.is_empty() { name.to_owned() } else { format!("{prefix}/{name}") };
        if crate::link::sync_cli::names::local_only(&relative) {
            return Ok(());
        }
        let (entry, meta) = match dir.entry_meta(name) {
            Ok(found) => found,
            Err(error) => {
                visit_err = Some(error.into());
                return Ok(());
            }
        };
        match entry {
            place::Entry::Missing => {}
            place::Entry::Dir => {
                if git_state_path(&relative) {
                    subdirs.push((name.to_owned(), relative));
                }
            }
            other => {
                if !allow_file(&relative) {
                    return Ok(());
                }
                let path = root.join(&relative);
                let target = format!(".git/{relative}");
                if !holdable(&target) {
                    return Ok(());
                }
                match git_pick(&relative, &path, dir, name, &other) {
                    Ok(GitPick::Leave) => {}
                    Ok(GitPick::Bytes(bytes)) => {
                        let staged = sorter.append_made_bytes(&bytes).and_then(|(off, len)| {
                            sorter.push(StagedRecord {
                                nul_key: StagedRecord::key_bytes(&target),
                                priority,
                                rec_kind: REC_FILE,
                                origin_kind: ORIGIN_MADE,
                                has_id: false,
                                mode: 0o644,
                                size: len,
                                mtime_ns: 0,
                                dev: 0,
                                ino: 0,
                                aux_a: off,
                                aux_b: len,
                                text_a: Vec::new(),
                                text_b: Vec::new(),
                            })
                        });
                        if let Err(error) = staged {
                            visit_err = Some(error);
                        }
                    }
                    Ok(GitPick::AsIs) => {
                        if let Err(error) = stage_alt_entry(
                            top,
                            root,
                            dir,
                            name,
                            &target,
                            &relative,
                            alt_root_id,
                            priority,
                            other,
                            meta,
                            sorter,
                        ) {
                            visit_err = Some(error);
                        }
                    }
                    Err(error) => visit_err = Some(error),
                }
            }
        }
        Ok(())
    })?;
    if let Some(error) = visit_err {
        return Err(error);
    }
    for (name, relative) in subdirs {
        match dir.child(&name) {
            Ok(Some(child)) => walk_git_dir(
                top,
                &child,
                root,
                &relative,
                alt_root_id,
                priority,
                allow_file,
                sorter,
            )?,
            Ok(None) => {}
            Err(error) if swapped(&error) => {}
            Err(error) => return Err(error.into()),
        }
    }
    Ok(())
}

fn walk_borrowed_objects(
    top: &Path,
    dir: &place::Dir,
    root: &Path,
    prefix: &str,
    alt_root_id: u32,
    sorter: &mut RunSorter,
) -> anyhow::Result<()> {
    let mut subdirs: Vec<(String, String)> = Vec::new();
    let mut visit_err: Option<anyhow::Error> = None;
    dir.for_each_name(|raw| {
        if visit_err.is_some() {
            return Ok(());
        }
        let Ok(name) = std::str::from_utf8(raw) else {
            return Ok(());
        };
        let relative = if prefix.is_empty() { name.to_owned() } else { format!("{prefix}/{name}") };
        if crate::link::sync_cli::names::local_only(&relative) {
            return Ok(());
        }
        let (entry, meta) = match dir.entry_meta(name) {
            Ok(found) => found,
            Err(error) => {
                visit_err = Some(error.into());
                return Ok(());
            }
        };
        match entry {
            place::Entry::Missing => {}
            place::Entry::Dir => subdirs.push((name.to_owned(), relative)),
            other => {
                if borrowed_skipped(&relative) || !borrowed_object(&relative) {
                    return Ok(());
                }
                let target = format!(".git/objects/{relative}");
                if !holdable(&target) {
                    return Ok(());
                }
                if let Err(error) = stage_alt_entry(
                    top,
                    root,
                    dir,
                    name,
                    &target,
                    &relative,
                    alt_root_id,
                    PRIO_BORROWED,
                    other,
                    meta,
                    sorter,
                ) {
                    visit_err = Some(error);
                }
            }
        }
        Ok(())
    })?;
    if let Some(error) = visit_err {
        return Err(error);
    }
    for (name, relative) in subdirs {
        match dir.child(&name) {
            Ok(Some(child)) => {
                walk_borrowed_objects(top, &child, root, &relative, alt_root_id, sorter)?;
            }
            Ok(None) => {}
            Err(error) if swapped(&error) => {}
            Err(error) => return Err(error.into()),
        }
    }
    Ok(())
}

#[allow(clippy::too_many_arguments, reason = "stages an alternate-root entry cleanly")]
fn stage_alt_entry(
    top: &Path,
    alt_root: &Path,
    dir: &place::Dir,
    name: &str,
    target: &str,
    sub_path: &str,
    alt_root_id: u32,
    priority: u8,
    entry: place::Entry,
    meta: Option<place::Meta>,
    sorter: &mut RunSorter,
) -> anyhow::Result<()> {
    match entry {
        place::Entry::File { mode } => {
            let Some(meta) = meta else {
                return Ok(());
            };
            sorter.push(StagedRecord {
                nul_key: StagedRecord::key_bytes(target),
                priority,
                rec_kind: REC_FILE,
                origin_kind: ORIGIN_ALT,
                has_id: true,
                mode: permissions_of(mode),
                size: meta.size,
                mtime_ns: meta.mtime_ns,
                dev: meta.id.0,
                ino: meta.id.1,
                aux_a: u64::from(alt_root_id),
                aux_b: 0,
                text_a: sub_path.as_bytes().to_vec(),
                text_b: Vec::new(),
            })
        }
        place::Entry::Link => {
            let full = alt_root.join(sub_path);
            let mtime_ns = meta.map_or(0, |m| m.mtime_ns);
            if let Some(Ok(kept)) = link_at(top, target, &full, dir, name)? {
                sorter.push(StagedRecord {
                    nul_key: StagedRecord::key_bytes(target),
                    priority,
                    rec_kind: REC_LINK,
                    origin_kind: ORIGIN_NONE,
                    has_id: false,
                    mode: 0o777,
                    size: kept.target.len() as u64,
                    mtime_ns,
                    dev: 0,
                    ino: 0,
                    aux_a: 0,
                    aux_b: 0,
                    text_a: kept.target.into_bytes(),
                    text_b: kept.here.map(String::into_bytes).unwrap_or_default(),
                })?;
            }
            Ok(())
        }
        place::Entry::Missing | place::Entry::Dir | place::Entry::Other => Ok(()),
    }
}
