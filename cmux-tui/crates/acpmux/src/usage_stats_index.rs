//! Bounded, non-blocking directory listing cache for `usage_stats::locate`.
//!
//! `TranscriptIndex::lookup` drops the global mutex while walking the filesystem (`read_dir`) so
//! concurrent usage trackers never stall behind one slow home scan, prunes expired roots on every
//! refresh and on idle eviction sweeps (`prune_transcript_index`), and caps cached roots.

use cmux_tui_util::sort::SliceSortErased as _;
use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::{Arc, LazyLock, Mutex, PoisonError};

/// How long one listing of a harness home answers `locate`'s "any folder" lookups.
pub(super) const INDEX_TTL_MS: u64 = 60_000;

/// Maximum distinct `(root, kind)` listings retained at once.
const MAX_INDEX_ROOTS: usize = 16;

#[derive(Clone, Copy, PartialEq, Eq, Hash, Debug)]
pub(super) enum IndexKind {
    Claude,
    Codex,
}

/// One listing of a harness home, shared by every tracker (`locate`).
#[derive(Default)]
pub(super) struct TranscriptIndex {
    built_at: u64,
    /// Claude: `<sid>.jsonl` / `<sid>.jsonl.zst` file name to its path, from every project folder.
    pub(super) claude: HashMap<String, PathBuf>,
    /// Codex: every `rollout-*` file name and path, newest day first.
    pub(super) codex: Vec<(String, PathBuf)>,
}

static TRANSCRIPT_INDEX: LazyLock<Mutex<HashMap<(PathBuf, IndexKind), Arc<TranscriptIndex>>>> =
    LazyLock::new(Default::default);

fn is_fresh(entry: &TranscriptIndex, now: u64) -> bool {
    entry.built_at <= now && now < entry.built_at.saturating_add(INDEX_TTL_MS)
}

/// Drops expired harness home listings from `TRANSCRIPT_INDEX` so idle daemons release their
/// `PathBuf` tables promptly instead of holding them until the next usage scan.
pub(crate) fn prune_transcript_index(now_ms: u64) {
    let mut all = TRANSCRIPT_INDEX.lock().unwrap_or_else(PoisonError::into_inner);
    all.retain(|_, entry| is_fresh(entry, now_ms));
}

impl TranscriptIndex {
    /// `find` over `root`'s listing, made again when older than [`INDEX_TTL_MS`] at `now` (or
    /// made at a later `now`, a clock that went back). Releases the global lock during `read_dir`.
    pub(super) fn lookup<T>(
        root: &Path,
        now: u64,
        kind: IndexKind,
        find: impl FnOnce(&Self) -> T,
    ) -> T {
        let key = (root.to_path_buf(), kind);
        let hit = {
            let all = TRANSCRIPT_INDEX.lock().unwrap_or_else(PoisonError::into_inner);
            all.get(&key).filter(|entry| is_fresh(entry, now)).cloned()
        };
        if let Some(entry) = hit {
            return find(&entry);
        }
        // Build outside the global mutex so concurrent readers and other roots never block on I/O.
        let built = Arc::new(Self::build(root, now, kind));
        let entry = {
            let mut all = TRANSCRIPT_INDEX.lock().unwrap_or_else(PoisonError::into_inner);
            all.retain(|_, e| is_fresh(e, now));
            if let Some(existing) = all.get(&key).filter(|e| is_fresh(e, now)).cloned() {
                existing
            } else {
                while all.len() >= MAX_INDEX_ROOTS {
                    let Some(oldest) =
                        all.iter().min_by_key(|(_, e)| e.built_at).map(|(k, _)| k.clone())
                    else {
                        break;
                    };
                    all.remove(&oldest);
                }
                all.insert(key, Arc::clone(&built));
                built
            }
        };
        find(&entry)
    }

    /// One `read_dir` per folder, no `stat`: `locate` checks the one path it takes.
    fn build(root: &Path, now: u64, kind: IndexKind) -> Self {
        let mut index = Self { built_at: now, ..Self::default() };
        let list = |dir: &Path| -> Vec<std::fs::DirEntry> {
            std::fs::read_dir(dir).map(|d| d.flatten().collect()).unwrap_or_default()
        };
        match kind {
            IndexKind::Claude => {
                for project in list(root) {
                    for entry in list(&project.path()) {
                        let Ok(name) = entry.file_name().into_string() else { continue };
                        if name.ends_with(".jsonl") || name.ends_with(".jsonl.zst") {
                            index.claude.entry(name).or_insert_with(|| entry.path());
                        }
                    }
                }
            }
            IndexKind::Codex => {
                let mut days = Vec::new();
                for y in list(root) {
                    for m in list(&y.path()) {
                        days.extend(list(&m.path()).into_iter().map(|d| d.path()));
                    }
                }
                days.sort_by_erased(|a, b| b.cmp(a));
                for day in days {
                    for entry in list(&day) {
                        let Ok(name) = entry.file_name().into_string() else { continue };
                        if name.starts_with("rollout-") {
                            index.codex.push((name, entry.path()));
                        }
                    }
                }
            }
        }
        index
    }
}

#[cfg(all(test, acpmux_tests_rest))]
mod tests {
    use super::*;

    #[test]
    fn transcript_index_prunes_expired_entries_and_caps_roots() {
        let base = std::env::temp_dir().join(format!("acpmux-idx-{}", std::process::id()));
        let now = 10_000_000u64;
        for i in 0..(MAX_INDEX_ROOTS + 8) {
            let root = base.join(format!("r-{i}"));
            TranscriptIndex::lookup(&root, now + i as u64, IndexKind::Claude, |_| ());
        }
        let len_after_insert = TRANSCRIPT_INDEX.lock().unwrap_or_else(|e| e.into_inner()).len();
        assert!(
            len_after_insert <= MAX_INDEX_ROOTS,
            "expected <= {MAX_INDEX_ROOTS}, got {len_after_insert}"
        );

        prune_transcript_index(now + INDEX_TTL_MS + 1_000);
        let len_after_prune = TRANSCRIPT_INDEX.lock().unwrap_or_else(|e| e.into_inner()).len();
        assert_eq!(len_after_prune, 0, "all expired entries should be pruned");
    }

    #[test]
    fn lookup_does_not_hold_global_lock_during_find_and_separates_kinds() {
        let root = std::env::temp_dir().join(format!("acpmux-idx-kind-{}", std::process::id()));
        let now = 20_000_000u64;
        TranscriptIndex::lookup(&root, now, IndexKind::Claude, |_| {
            assert!(
                TRANSCRIPT_INDEX.try_lock().is_ok(),
                "global lock must be released during find"
            );
        });
        TranscriptIndex::lookup(&root, now, IndexKind::Codex, |_| {
            assert!(
                TRANSCRIPT_INDEX.try_lock().is_ok(),
                "global lock must be released during find"
            );
        });
        let map = TRANSCRIPT_INDEX.lock().unwrap_or_else(|e| e.into_inner());
        assert!(map.contains_key(&(root.clone(), IndexKind::Claude)));
        assert!(map.contains_key(&(root, IndexKind::Codex)));
    }
}
