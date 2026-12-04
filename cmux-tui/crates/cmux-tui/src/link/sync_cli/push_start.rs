//! What a push does before it sends ([`super::push_inner`]): it lists the folder once (only the
//! folders a held copy's head can be in), and asks the machine what it has while the files hash.

use std::collections::BTreeSet;
use std::path::Path;

use super::remote::Remote;
use super::{Listings, Manifest, Pushed, estimate, fresh, local, plain_relative, size_cap, store};

/// What the machine has for a push, asked before it sends.
pub(super) struct Asked {
    pub remote: Remote,
    pub fresh: fresh::Fresh,
    pub left: store::Left,
    pub fetch_served: bool,
    pub previous: Manifest,
    pub listings: Listings,
}

/// The folder `local` listed by `rules` for a push, and the files its head links end at (none
/// without a head). A fresh chat copy (`fresh_copy`) lists no longer than its start did.
pub(super) fn list(
    local: &Path,
    rules: local::Rules,
    fresh_copy: bool,
    head_links: Option<&(dyn Fn(&str) -> bool + Sync)>,
) -> anyhow::Result<(local::LocalSet, BTreeSet<String>)> {
    // A chat's copy stops at its limits before it sends anything, unless `--allow-large` said so;
    // a fresh one its start made a first pass lists no longer than the start did (estimate.rs).
    let allowed = size_cap::allowed(local);
    let cap = || {
        (rules == local::Rules::Copy && !allowed)
            .then(|| if fresh_copy { estimate::copy_cap(local) } else { size_cap::Cap::new() })
    };
    // A head lists only the folders its files can be in: a file of one would be in the head.
    let head_dirs = |dir: &str| head_links.is_some_and(|head| head(&format!("{dir}/-")));
    let mut set = if head_links.is_some() {
        local::collect_within(local, rules, cap(), &head_dirs)?
    } else {
        local::collect(local, rules, cap())?
    };
    // A head link's file goes with it: the machine makes no link to nothing (`CLAUDE.md` to
    // a `docs/` file not sent yet). Its folders are listed too when the head's were not
    // enough. One that still lands short is counted ([`Summary`]).
    let targets = match head_links {
        Some(head) => {
            let away = link_targets_away(local, &set, head);
            if !away.is_empty() {
                let on_the_way = |dir: &str| {
                    head_dirs(dir)
                        || away.iter().any(|target| {
                            target.strip_prefix(dir).is_some_and(|rest| rest.starts_with('/'))
                        })
                };
                set = local::collect_within(local, rules, cap(), &on_the_way)?;
            }
            link_targets(local, &set, head)
        }
        None => BTreeSet::new(),
    };
    Ok((set, targets))
}

/// Connects to the machine at `socket`, fences an earlier store fetch, and reads the record the
/// last push left at `manifest_path` in `remote_root`.
pub(super) fn ask(socket: &Path, remote_root: &str, manifest_path: &str) -> anyhow::Result<Asked> {
    let mut remote = Remote::connect_negotiated(socket)?;
    let fresh = fresh::Fresh::make_root(&mut remote, remote_root)?;
    // A store fetch of an earlier push may still be running there: it stops
    // before this push deletes or writes anything.
    let served = store::fetch_served(socket);
    let left = match served {
        Some(true) => store::fence(&mut remote, remote_root)?,
        Some(false) => store::Left::default(),
        None => store::fence_unknown(&mut remote, remote_root)?,
    };
    let fetch_served = served == Some(true);
    let mut previous: Manifest = remote
        .read(manifest_path)?
        .and_then(|bytes| serde_json::from_slice(&bytes).ok())
        .unwrap_or_default();
    // A key that is not a plain relative path (empty, absolute, `.` or `..`
    // parts) names nothing this push made: it is dropped, never deleted.
    previous.files.retain(|relative, _| plain_relative(relative));
    previous.links.retain(|relative, _| plain_relative(relative));
    let mut listings = Listings::default();
    // A file an earlier store fetch wrote may be in no manifest (its push
    // failed after the fetch wrote). One the machine still has as that fetch
    // left it counts as this push's, so one gone from the tree is deleted
    // below and one still in it is rewritten. One the manifest has at a
    // revision a fetch left is already recorded; one changed since (a later
    // link write, or the machine's own edit) is not taken over.
    let prefix = format!("{remote_root}/");
    for (path, revisions) in &left.written {
        let Some(relative) = path.strip_prefix(&prefix) else { continue };
        if !plain_relative(relative)
            || previous
                .files
                .get(relative)
                .is_some_and(|pushed| revisions.contains(&pushed.revision))
        {
            continue;
        }
        let Some(current) = listings.revision(&mut remote, path)? else { continue };
        if revisions.contains(&current) {
            previous.files.insert(
                relative.to_owned(),
                Pushed { sha256: String::new(), permissions: 0, revision: current },
            );
        }
    }
    Ok(Asked { remote, fresh, left, fetch_served, previous, listings })
}

/// The files the head links (`head`) of the folder `top` end at, read through every link
/// on the way on this disk: what the machine must have before it makes them.
fn link_targets(
    top: &Path,
    set: &local::LocalSet,
    head: &dyn Fn(&str) -> bool,
) -> BTreeSet<String> {
    set.links
        .keys()
        .filter(|path| head(path))
        .filter_map(|path| {
            let real = std::fs::canonicalize(top.join(path)).ok()?;
            let relative = real.strip_prefix(top).ok()?.to_str()?.to_owned();
            set.files.contains_key(&relative).then_some(relative)
        })
        .collect()
}

/// The targets of the head links (`head`) of the folder `top`, as paths in it, that its listing
/// `set` does not hold: the folders on their way are listed for the head too.
fn link_targets_away(
    top: &Path,
    set: &local::LocalSet,
    head: &dyn Fn(&str) -> bool,
) -> Vec<String> {
    set.links
        .keys()
        .filter(|path| head(path))
        .filter_map(|path| {
            let real = std::fs::canonicalize(top.join(path)).ok()?;
            let relative = real.strip_prefix(top).ok()?.to_str()?.to_owned();
            (!relative.is_empty() && !set.files.contains_key(&relative)).then_some(relative)
        })
        .collect()
}
