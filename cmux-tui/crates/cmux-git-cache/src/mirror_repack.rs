//! Mirror pack selection and maintenance intervals. The caller holds the mirror lock.

use std::path::Path;
use std::time::{Duration, SystemTime};

/// Incremental fetches leave separate packs because the cache disables automatic GC.
/// A full rewrite also removes duplicate objects from overlapping packs.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) enum Consolidate {
    None,
    /// Roll up packs by object count (`repack --geometric=2`).
    Geometric,
    /// One pack with a bitmap (`repack -a -d`): drops what several packs hold twice.
    Full,
    /// Every pack but the largest rolled into one (`repack -a -d --keep-pack=LARGEST`): what a
    /// `Full` the disk floor refuses becomes, so the increments never pile up for want of room for
    /// a second copy of the base pack.
    Increments,
}

/// Increment packs a mirror keeps before they are rolled up.
const MAX_PACKS: usize = 16;

/// What a mirror whose unkept packs are `sizes` bytes needs: `Full` once the packs beside the
/// largest hold a quarter of its size (a second copy of the repository, or a day of increments),
/// `Geometric` past `MAX_PACKS` packs, else nothing.
pub(super) fn consolidation(sizes: &[u64]) -> Consolidate {
    let largest = sizes.iter().copied().max().unwrap_or(0);
    let rest = sizes.iter().sum::<u64>().saturating_sub(largest);
    if sizes.len() >= 2 && rest > largest / 4 {
        Consolidate::Full
    } else if sizes.len() > MAX_PACKS {
        Consolidate::Geometric
    } else {
        Consolidate::None
    }
}

/// A new increment can trigger another rewrite long before the last one has paid off.
/// The mirror lock serializes attempts. Persist the start time across cache restarts.
pub(super) const LAST_REPACK: &str = "cmux-last-repack";
const REPACK_INTERVAL: Duration = Duration::from_secs(60 * 60);

pub(super) fn claim_repack(dir: &Path, now: SystemTime) -> bool {
    let marker = dir.join(LAST_REPACK);
    if let Ok(previous) = std::fs::metadata(&marker).and_then(|m| m.modified())
        && let Ok(age) = now.duration_since(previous)
        && age < REPACK_INTERVAL
    {
        return false;
    }
    if let Err(e) = std::fs::write(marker, b"") {
        eprintln!("git-cache: cannot record repack for {}: {e}", dir.display());
        return false;
    }
    true
}

/// Geometric repacks choose packs by object count, so even a roll-up can rewrite the base.
pub(super) fn after_fill(fresh: bool, host: &crate::quiet::Host, sizes: &[u64]) -> Consolidate {
    if host.quiet().is_err() {
        Consolidate::None
    } else if fresh && !host.interactive {
        Consolidate::Full
    } else {
        consolidation(sizes)
    }
}

/// What a `Full` repack of packs `sizes` becomes when only `room` more bytes fit above the cache's
/// floor: itself when its new pack (`total`, a whole second copy) fits, else `Increments` when the
/// packs beside the largest fit and there are at least two of them to roll up, else nothing.
///
/// cmux-mac-mini, 2026-12-14: the cmuxterm-hq mirror held a 7.9 GB base and nine fill increments
/// (6.8 GB more, grown ~3 GB/day). Every fill's Full repack logged `repack not started: 13442 MiB
/// more would leave 27696 MiB ... under the cache's 32768 MiB floor`, so no roll-up ever ran and
/// each fill only added a pack: the cache grew without bound while its own floor refused the
/// one step that shrinks it.
pub(super) fn fit_full(sizes: &[u64], total: u64, room: Option<u64>) -> Consolidate {
    let Some(room) = room else { return Consolidate::Full };
    if total < room {
        return Consolidate::Full;
    }
    let largest = sizes.iter().copied().max().unwrap_or(0);
    let rest = sizes.iter().sum::<u64>().saturating_sub(largest);
    if sizes.len() >= 3 && rest < room { Consolidate::Increments } else { Consolidate::None }
}

/// The file name of the largest `objects/pack/*.pack` git may rewrite (`--keep-pack` takes it).
pub(super) fn largest_pack(dir: &Path) -> Option<String> {
    let entries = std::fs::read_dir(dir.join("objects").join("pack")).ok()?;
    entries
        .flatten()
        .filter_map(|e| {
            let path = e.path();
            let name = path.file_name()?.to_str()?.to_owned();
            (name.starts_with("pack-")
                && name.ends_with(".pack")
                && !path.with_extension("keep").exists())
            .then(|| e.metadata().ok().map(|m| (m.len(), name)))
            .flatten()
        })
        .max()
        .map(|(_, name)| name)
}

/// Sizes of the mirror's `objects/pack/*.pack` files git may rewrite (no `.keep` beside them).
pub(super) fn pack_sizes(dir: &Path) -> Vec<u64> {
    let pack = dir.join("objects").join("pack");
    let Ok(entries) = std::fs::read_dir(&pack) else { return vec![] };
    entries
        .flatten()
        .filter_map(|e| {
            let path = e.path();
            let name = path.file_name()?.to_str()?;
            (name.starts_with("pack-")
                && name.ends_with(".pack")
                && !path.with_extension("keep").exists())
            .then(|| e.metadata().ok().map(|m| m.len()))
            .flatten()
        })
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    const G: u64 = 1 << 30;

    /// The cmux-mac-mini layout: a Full the floor refuses rolls the increments up instead.
    #[test]
    fn a_full_repack_the_floor_refuses_rolls_up_the_increments() {
        let sizes = [7 * G + G / 2, 2 * G, 3 * G / 4, 3 * G / 4, 3 * G / 4, G / 2, G / 2, G / 4];
        let total: u64 = sizes.iter().sum();
        // 40 GiB free over a 32 GiB floor: 8 GiB of room, no second copy of 13 GiB.
        assert_eq!(fit_full(&sizes, total, Some(8 * G)), Consolidate::Increments);
        assert_eq!(fit_full(&sizes, total, Some(20 * G)), Consolidate::Full);
        assert_eq!(fit_full(&sizes, total, None), Consolidate::Full);
        // Not even the increments fit: nothing starts.
        assert_eq!(fit_full(&sizes, total, Some(2 * G)), Consolidate::None);
        // One pack beside the base is already rolled up: no rewrite of it every fill.
        assert_eq!(fit_full(&[8 * G, 3 * G], 11 * G, Some(5 * G)), Consolidate::None);
    }

    #[test]
    fn the_largest_unkept_pack_is_named() -> std::io::Result<()> {
        let dir = tempfile::tempdir()?;
        let pack = dir.path().join("objects/pack");
        std::fs::create_dir_all(&pack)?;
        std::fs::write(pack.join("pack-a.pack"), vec![0u8; 10])?;
        std::fs::write(pack.join("pack-b.pack"), vec![0u8; 30])?;
        std::fs::write(pack.join("pack-c.pack"), vec![0u8; 50])?;
        std::fs::write(pack.join("pack-c.keep"), b"")?;
        assert_eq!(largest_pack(dir.path()).as_deref(), Some("pack-b.pack"));
        Ok(())
    }

    #[test]
    fn repack_attempts_are_spaced_per_mirror_across_fills() -> std::io::Result<()> {
        let first = tempfile::tempdir()?;
        let other = tempfile::tempdir()?;
        assert!(claim_repack(first.path(), SystemTime::now()));
        let at = std::fs::metadata(first.path().join(LAST_REPACK))?.modified()?;
        assert!(claim_repack(other.path(), at));
        assert!(!claim_repack(first.path(), at));
        assert!(!claim_repack(first.path(), at + REPACK_INTERVAL - Duration::from_secs(1)));
        assert!(claim_repack(first.path(), at + REPACK_INTERVAL));
        Ok(())
    }

    /// F2: a busy or in-use interactive host defers every consolidation; a quiet server still packs.
    #[test]
    fn a_repack_defers_on_a_busy_mac_and_runs_on_a_quiet_server() {
        use crate::quiet::Host;
        let busy_mac = Host {
            interactive: true,
            user_idle: Some(Duration::from_secs(3600)),
            cpu_pct: Some(97.0),
            cpus: 8,
            free_memory_pct: Some(80),
        };
        let sizes = [1u64 << 30, 1 << 20];
        assert!(matches!(after_fill(true, &busy_mac, &sizes), Consolidate::None));
        assert!(matches!(after_fill(false, &busy_mac, &sizes), Consolidate::None));
        assert!(matches!(after_fill(true, &Host::SERVER, &sizes), Consolidate::Full));
    }
}
