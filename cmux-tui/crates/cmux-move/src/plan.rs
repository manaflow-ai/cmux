//! What a live mount swap will do, worked out from the mount table alone (pure).
//!
//! The volume at `mount` is swapped for the filesystem staged at `new`. Every mount directly on the
//! volume (a FUSE checkout, say) is carried to the same relative path on the new filesystem with
//! `MS_MOVE`; a mount nested inside one of those rides along with its parent (`MS_MOVE` moves a whole
//! subtree), so nesting needs no special handling. What cannot be carried is refused up front, before
//! anything changes.

use std::path::{Path, PathBuf};

use crate::mountinfo::{Mount, Propagation};

#[derive(Clone, Debug, Default)]
pub struct SwapRequest {
    /// The live volume, e.g. `/mnt/lane-data`.
    pub mount: PathBuf,
    /// Where the new filesystem is mounted, staged (private, not under `mount`).
    pub new: PathBuf,
    /// The source the live volume must have (e.g. `/dev/loop0`), as a guard against the wrong disk.
    pub expect_source: Option<String>,
    /// Only carry mounts whose fstype starts with one of these (e.g. `fuse`); empty: any.
    pub allow_fstypes: Vec<String>,
    /// Make a carried mount's mount point on the new filesystem when it is missing (else refuse).
    pub create_mountpoints: bool,
    /// Refuse, by name, a mount that keeps files on the old volume (an overlay whose upper, work or
    /// lower dir is on it). Default: carry it pinned (see [`Plan::pinned`]).
    pub refuse_pinned: bool,
}

/// One mount to carry: `from` on the live volume to `to` on the new filesystem.
#[derive(Clone, Debug, PartialEq, Eq, serde::Serialize)]
pub struct Carry {
    pub from: PathBuf,
    pub to: PathBuf,
    pub fstype: String,
    /// It keeps files on the old volume (an overlay's upper/work/lower dir): it is carried and keeps
    /// working, and the detached old volume stays alive (its space held) until it unmounts.
    pub pins_old_fs: bool,
    /// Mounts nested inside this one; they move with it.
    pub riders: usize,
}

#[derive(Clone, Debug, PartialEq, Eq, serde::Serialize)]
pub struct Plan {
    pub mount: PathBuf,
    pub new: PathBuf,
    pub old_source: String,
    pub new_source: String,
    pub old_fstype: String,
    pub new_fstype: String,
    /// The live volume was shared; the new one is made shared again after the swap.
    pub restore_shared: bool,
    pub carry: Vec<Carry>,
    /// Carried mounts' mount points that do not exist on the new filesystem yet.
    pub missing: Vec<PathBuf>,
    /// Carried mounts that pin the old volume (see [`Carry::pins_old_fs`]).
    pub pinned: Vec<PathBuf>,
    /// Lower mounts stacked under the live one at `mount` (left in place; the new filesystem goes on top).
    pub stacked_under: usize,
    /// Mounts hanging from a stacked-under mount: hidden already, left where they are.
    pub shadowed: Vec<PathBuf>,
    /// What a pre-copy must not enter: every carried mount point (never stat'ed: root cannot stat a
    /// FUSE mount without allow_other) and the upper/work dirs of pinned overlays (they stay in use
    /// on the old volume; a copy would be stale and unused).
    pub copy_skip: Vec<PathBuf>,
    /// Why the swap cannot run. Empty: it can.
    pub refusals: Vec<String>,
}

impl Plan {
    pub fn ok(&self) -> bool {
        self.refusals.is_empty()
    }

    pub fn riders(&self) -> usize {
        self.carry.iter().map(|c| c.riders).sum()
    }
}

fn topmost<'a>(mounts: &'a [Mount], at: &Path) -> (Option<&'a Mount>, usize) {
    let all: Vec<&Mount> = mounts.iter().filter(|m| m.mount_point == at).collect();
    (all.last().copied(), all.len())
}

/// `is_dir` answers whether a path on the new filesystem is a directory (the real one stats it).
pub fn plan(mounts: &[Mount], req: &SwapRequest, is_dir: &dyn Fn(&Path) -> bool) -> Plan {
    let mut refusals = Vec::new();
    let (top, top_n) = topmost(mounts, &req.mount);
    let (new, new_n) = topmost(mounts, &req.new);
    let mut out = Plan {
        mount: req.mount.clone(),
        new: req.new.clone(),
        old_source: top.map(|m| m.source.clone()).unwrap_or_default(),
        new_source: new.map(|m| m.source.clone()).unwrap_or_default(),
        old_fstype: top.map(|m| m.fstype.clone()).unwrap_or_default(),
        new_fstype: new.map(|m| m.fstype.clone()).unwrap_or_default(),
        restore_shared: top.is_some_and(|m| m.propagation == Propagation::Shared),
        carry: Vec::new(),
        missing: Vec::new(),
        pinned: Vec::new(),
        stacked_under: top_n.saturating_sub(1),
        shadowed: Vec::new(),
        copy_skip: Vec::new(),
        refusals: Vec::new(),
    };
    let (Some(top), Some(new)) = (top, new) else {
        if top.is_none() {
            refusals.push(format!("nothing is mounted at {}", req.mount.display()));
        }
        if new.is_none() {
            refusals.push(format!(
                "nothing is mounted at {} (stage the new filesystem there first)",
                req.new.display()
            ));
        }
        out.refusals = refusals;
        return out;
    };
    // Mounts stacked at `mount` below the live (topmost) one.
    let lower: std::collections::BTreeSet<u64> = mounts
        .iter()
        .filter(|m| m.mount_point == req.mount && m.id != top.id)
        .map(|m| m.id)
        .collect();
    if new_n > 1 {
        refusals.push(format!("{} mounts are stacked at {}", new_n, req.new.display()));
    }
    if let Some(want) = &req.expect_source {
        if &top.source != want {
            refusals.push(format!(
                "{} is {}, not the expected {want}",
                req.mount.display(),
                top.source
            ));
        }
    }
    if req.new.starts_with(&req.mount) || req.mount.starts_with(&req.new) {
        refusals.push(format!(
            "{} and {} nest; the new filesystem must be staged outside the volume",
            req.new.display(),
            req.mount.display()
        ));
    }
    if new.propagation == Propagation::Shared {
        refusals.push(format!(
            "{} is shared; make it private first (mount --make-private): carried mounts would propagate",
            req.new.display()
        ));
    }
    if let Some(p) = mounts.iter().find(|m| m.id == new.parent) {
        if p.propagation == Propagation::Shared {
            refusals.push(format!(
                "the mount holding {} ({}) is shared, so the new filesystem cannot be moved out of it (EINVAL); stage it under a private mount",
                req.new.display(),
                p.mount_point.display()
            ));
        }
    }

    // Mounts below the volume: direct children are carried; the rest must descend from one.
    let below: Vec<&Mount> = mounts
        .iter()
        .filter(|m| {
            m.id != top.id
                && !lower.contains(&m.id)
                && m.mount_point.starts_with(&req.mount)
                && m.mount_point != req.mount
        })
        .collect();
    let by_id = |id: u64| mounts.iter().find(|m| m.id == id);
    let mut seen = std::collections::BTreeSet::new();
    for m in below.iter().filter(|m| m.parent == top.id) {
        if !seen.insert(m.mount_point.clone()) {
            refusals
                .push(format!("mounts are stacked at {}; not handled", m.mount_point.display()));
            continue;
        }
        if !req.allow_fstypes.is_empty()
            && !req.allow_fstypes.iter().any(|t| m.fstype.starts_with(t.as_str()))
        {
            refusals.push(format!(
                "{} is {}, not one of {:?}",
                m.mount_point.display(),
                m.fstype,
                req.allow_fstypes
            ));
        }
        let on_old: Vec<(&str, PathBuf)> =
            m.overlay_dirs().into_iter().filter(|(_, d)| d.starts_with(&req.mount)).collect();
        let pins_old_fs = !on_old.is_empty();
        out.copy_skip.push(m.mount_point.clone());
        out.copy_skip.extend(on_old.into_iter().filter(|(k, _)| *k != "lowerdir").map(|(_, d)| d));
        if pins_old_fs {
            if req.refuse_pinned {
                refusals.push(format!(
                    "{} ({}) keeps files on the old volume; refused (--refuse-pinned)",
                    m.mount_point.display(),
                    m.fstype
                ));
            }
            out.pinned.push(m.mount_point.clone());
        }
        let rel = m.mount_point.strip_prefix(&req.mount).unwrap_or(&m.mount_point);
        let to = req.new.join(rel);
        if !is_dir(&to) {
            out.missing.push(to.clone());
        }
        out.carry.push(Carry {
            from: m.mount_point.clone(),
            to,
            fstype: m.fstype.clone(),
            pins_old_fs,
            riders: 0,
        });
    }
    for m in below.iter().filter(|m| m.parent != top.id) {
        // Walk up to the direct child it hangs from.
        let mut cur = by_id(m.parent);
        let mut hops = 0;
        while let Some(c) = cur {
            if lower.contains(&c.id) {
                break;
            }
            if c.parent == top.id || hops > 64 {
                break;
            }
            cur = by_id(c.parent);
            hops += 1;
        }
        if cur.is_some_and(|c| lower.contains(&c.id)) {
            out.shadowed.push(m.mount_point.clone());
            continue;
        }
        match cur
            .filter(|c| c.parent == top.id)
            .and_then(|c| out.carry.iter_mut().find(|k| k.from == c.mount_point))
        {
            Some(k) => k.riders += 1,
            None => refusals.push(format!(
                "{} is under {} but not mounted on it (another tree); not handled",
                m.mount_point.display(),
                req.mount.display()
            )),
        }
    }
    if !out.missing.is_empty() && !req.create_mountpoints {
        refusals.push(format!(
            "{} mount points are missing on the new filesystem (first: {}); copy the tree first or pass --create-mountpoints",
            out.missing.len(),
            out.missing.first().map(|p| p.display().to_string()).unwrap_or_default()
        ));
    }
    out.refusals = refusals;
    out
}

#[cfg(test)]
#[path = "plan_tests.rs"]
mod tests;
