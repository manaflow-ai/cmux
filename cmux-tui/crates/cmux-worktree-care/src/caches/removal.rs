//! What still stands between an entry that may go and its removal: the
//! checkouts an automatic pass keeps, the last-moment checks, the archive of
//! unique data, then the removal itself.

use std::path::{Path, PathBuf};
use std::time::Instant;

use super::{
    BUILD_NAMES, Family, Kind, MEASURE, Options, Outcome, Source, build_activity, bytes_of,
    cargo_busy, cargo_target, clone_activity, decide, holds_socket, is_plain_clone, is_special,
    last_activity, mine, modified_ms, projected_activity, projected_reals, real_dir,
    really_under_home, verdict,
};
use crate::policy::{Action, Verdict};
use crate::procs;

/// Why a pass nobody asked for keeps `path`: it is a git checkout, or a
/// `/tmp` folder that has or may have one somewhere in it. Nothing records
/// who made a clone (one cmux made for a chat is the person's working copy
/// too), so none is known to be cmux's to remove (cmux#85944).
pub(super) fn kept_checkout(options: &Options, family: &Family, path: &Path) -> Option<Verdict> {
    let kept = options.automatic
        && match family.source {
            Source::Clones { .. } => true,
            Source::TmpEntries => {
                may_hold_checkout(path, crate::inventory_fs::deadline_after(MEASURE))
            }
            _ => false,
        };
    kept.then(|| verdict(Action::Keep, "a git checkout not known to be made by cmux"))
}

/// Whether the folder `path` is a git checkout (a clone's `.git` folder or a
/// linked worktree's `.git` file) or has one at any depth, links not
/// followed. One that cannot be read whole by `deadline` may have one.
pub(super) fn may_hold_checkout(path: &Path, deadline: Instant) -> bool {
    real_dir(path) && crate::repository_boundary::inspect(path, deadline).is_err()
}

/// Whether `path` is an entry the family could have produced (several
/// families share a name).
pub(super) fn same_root(family: &Family, path: &Path) -> bool {
    match &family.source {
        Source::Fixed
        | Source::ReportOnly
        | Source::TmpEntries
        | Source::Transcripts { .. }
        | Source::Vms { .. } => path == family.root || path.starts_with(&family.root),
        Source::BuildDirs { .. } | Source::ProjectedBuilds { .. } => path.starts_with(&family.root),
        Source::Clones { roots } => roots.iter().any(|r| path.starts_with(r)),
        Source::Docker | Source::Simulators => path == family.root,
    }
}

/// The folder whose use matters for `path`.
pub(super) fn guard_of(family: &Family, path: &Path) -> PathBuf {
    match family.source {
        Source::BuildDirs { .. } => {
            path.parent().map(Path::to_path_buf).unwrap_or_else(|| path.to_path_buf())
        }
        Source::ProjectedBuilds { .. } => projected_checkout(path),
        _ => path.to_path_buf(),
    }
}

/// The projected checkout a target folder in its `real` belongs to: the
/// folder holding the nearest `real` above it.
fn projected_checkout(path: &Path) -> PathBuf {
    path.ancestors()
        .find(|a| a.file_name().is_some_and(|n| n == "real"))
        .and_then(Path::parent)
        .map(Path::to_path_buf)
        .unwrap_or_else(|| path.to_path_buf())
}

/// The checks that the path is still what the family listed.
pub(super) fn still_an_entry(
    options: &Options,
    family: &Family,
    path: &Path,
) -> Result<(), Verdict> {
    let gone = || verdict(Action::Keep, "no longer a real entry of its family");
    // A command family's one entry is its name (`docker:images`), not a
    // folder: there is nothing on disk to check.
    if matches!(family.source, Source::Docker | Source::Simulators) {
        return if path == family.root { Ok(()) } else { Err(gone()) };
    }
    let Ok(meta) = std::fs::symlink_metadata(path) else { return Err(gone()) };
    if meta.file_type().is_symlink() {
        return Err(gone());
    }
    match &family.source {
        Source::Fixed => {
            let inside = if family.per_child {
                path.parent() == Some(family.root.as_path())
            } else {
                path == family.root
            };
            if !inside || !meta.is_dir() || !path.starts_with(options.home) {
                return Err(gone());
            }
        }
        Source::TmpEntries => {
            let direct = path.parent() == Some(family.root.as_path());
            if !direct || !mine(&meta) || is_special(&meta) || !(meta.is_dir() || meta.is_file()) {
                return Err(gone());
            }
            if meta.is_dir() && holds_socket(path) {
                return Err(verdict(Action::Keep, "a socket in it: a live service's"));
            }
        }
        Source::BuildDirs { exclude, .. } => {
            let name =
                path.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default();
            let marker = BUILD_NAMES.iter().find(|(dir, _)| *dir == name).map(|(_, m)| *m);
            let checkout = path.parent();
            let ok = meta.is_dir()
                && path.starts_with(options.home)
                && marker.is_some_and(|m| {
                    checkout.is_some_and(|c| c.join(m).is_file() && c.join(".git").exists())
                })
                && !exclude.iter().any(|root| path.starts_with(root));
            if !ok {
                return Err(gone());
            }
        }
        Source::ProjectedBuilds { roots } => {
            let inside = projected_reals(roots).iter().any(|real| path.starts_with(real));
            if !inside || !path.starts_with(options.home) || !cargo_target(path) {
                return Err(gone());
            }
            if let Some(profile) = cargo_busy(path) {
                return Err(verdict(
                    Action::Keep,
                    format!("a cargo build holds its lock ({profile}/.cargo-lock)"),
                ));
            }
        }
        Source::Clones { roots } => {
            if !roots.iter().any(|r| path.starts_with(r))
                || !is_plain_clone(path)
                || !path.starts_with(options.home)
                || !really_under_home(options.home, path)
            {
                return Err(gone());
            }
        }
        Source::Docker
        | Source::Simulators
        | Source::ReportOnly
        | Source::Transcripts { .. }
        | Source::Vms { .. } => {}
    }
    Ok(())
}

/// The last-moment checks, then the removal. `Err` is the keep verdict a
/// check turned up; `Ok(None)` means nothing was tried.
pub(super) fn remove(
    options: &Options,
    family: &Family,
    path: &Path,
    bytes: u64,
) -> Result<Option<Outcome>, Verdict> {
    match family.source {
        // Their own checks: one open-file answer per root, archives of their own.
        Source::Transcripts { .. } => return crate::transcripts::remove(options, family, path),
        Source::Vms { .. } => return crate::vm_images::remove(options, family, path, bytes),
        _ => {}
    }
    if let Some(glob) = options.never.holds(options.home, path) {
        return Err(verdict(Action::Keep, format!("never-delete: {glob}")));
    }
    still_an_entry(options, family, path)?;
    if let Some(kept) = kept_checkout(options, family, path) {
        return Err(kept);
    }
    let command = matches!(family.source, Source::Docker | Source::Simulators);
    if !command {
        let root = match &family.source {
            Source::Clones { roots } => roots
                .iter()
                .find(|root| path.starts_with(root))
                .cloned()
                .unwrap_or_else(|| family.root.clone()),
            _ => family.root.clone(),
        };
        if let Err(why) = crate::delete_guard::check_delete(path, &root, false) {
            return Err(verdict(Action::Keep, why));
        }
    }
    let again = if command {
        verdict(Action::Reclaim, "a command, not a folder")
    } else {
        let fresh = match &family.source {
            Source::BuildDirs { .. } => build_activity(&guard_of(family, path), path),
            Source::ProjectedBuilds { .. } => projected_activity(&guard_of(family, path), path),
            Source::Clones { .. } => clone_activity(path),
            _ if std::fs::symlink_metadata(path).is_ok_and(|m| m.is_file()) => {
                std::fs::symlink_metadata(path).ok().and_then(|m| modified_ms(&m))
            }
            Source::TmpEntries => {
                if holds_socket(path) {
                    None
                } else {
                    last_activity(path)
                }
            }
            _ => last_activity(path),
        };
        decide(family, fresh, options.pressure, crate::inventory::now_ms())
    };
    if again.action != Action::Reclaim {
        return Err(again);
    }
    if !command {
        let guard = guard_of(family, path);
        match (options.uses)() {
            Ok(processes) => {
                if let Some(process) = procs::inside(&processes, &guard) {
                    return Err(verdict(Action::Keep, format!("in use by pid {}", process.pid)));
                }
            }
            Err(error) => {
                return Err(verdict(Action::Keep, format!("could not check its users: {error}")));
            }
        }
        // A folder is checked through its guard; a lone file by itself.
        let target = if real_dir(path) { guard } else { path.to_path_buf() };
        match (options.open)(&target) {
            Ok(Some(pid)) => return Err(verdict(Action::Keep, format!("open in pid {pid}"))),
            Ok(None) => {}
            Err(error) => {
                return Err(verdict(Action::Keep, format!("could not check open files: {error}")));
            }
        }
    }
    let mut archived = None;
    let mut clone_refs = None;
    if family.kind == Kind::Unique {
        let Some(store) = options.store else {
            return Err(verdict(Action::Keep, "no archive store: unique data stays"));
        };
        clone_refs = Some(crate::clones::references(path).map_err(|error| {
            verdict(Action::Keep, format!("cannot read clone references: {error}"))
        })?);
        match crate::clones::archive(path, store, crate::inventory::now_ms()) {
            Ok(id) => archived = id,
            Err(error) => return Err(verdict(Action::Keep, format!("not archived: {error}"))),
        }
    }
    if !command && let Some(why) = options.never.holds_tree(options.home, path) {
        return Err(verdict(Action::Keep, format!("never-delete: {why}")));
    }
    if let Some(before) = clone_refs {
        crate::clones::work(path)
            .map_err(|error| verdict(Action::Keep, format!("clone changed: {error}")))?;
        let after = crate::clones::references(path).map_err(|error| {
            verdict(Action::Keep, format!("cannot recheck clone references: {error}"))
        })?;
        if before != after {
            return Err(verdict(Action::Keep, "clone references changed during archival"));
        }
    }
    let result = match &family.source {
        Source::Docker => crate::external::docker_prune(options.pressure).map(|freed| (freed, 0u8)),
        Source::Simulators => crate::external::simulators_prune().map(|freed| (freed, 0u8)),
        _ if std::fs::symlink_metadata(path).is_ok_and(|m| m.is_file()) => {
            std::fs::remove_file(path).map(|()| (bytes, 0u8)).map_err(|e| e.to_string())
        }
        _ => match std::fs::remove_dir_all(path) {
            Ok(()) => Ok((bytes, 0u8)),
            Err(error) => {
                // A partial removal frees part of it; the rest goes next pass.
                let left = if path.exists() { bytes_of(path).unwrap_or(bytes) } else { 0 };
                Err(format!("{error}\u{0}{}", bytes.saturating_sub(left)))
            }
        },
    };
    Ok(Some(match result {
        Ok((freed, _)) => Outcome { ok: true, freed, archive: archived, error: None },
        Err(message) => {
            let (error, freed) = match message.split_once('\u{0}') {
                Some((error, freed)) => (error.to_string(), freed.parse().unwrap_or(0)),
                None => (message, 0),
            };
            Outcome { ok: false, freed, archive: archived, error: Some(error) }
        }
    }))
}
