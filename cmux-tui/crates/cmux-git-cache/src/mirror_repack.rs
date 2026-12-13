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
