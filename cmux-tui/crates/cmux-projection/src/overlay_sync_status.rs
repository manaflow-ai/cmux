//! The overlay's side of the sync status ([`crate::sync_status`]): one walk of the listing that
//! counts, for every file, whether this machine holds its bytes, and which files are the working
//! set. Metadata only: no byte is read or fetched. The cache index is asked first (in memory);
//! the content store, the whiteouts and the upper layer only for a file the cache lacks, and the
//! upper layer only under a folder it has.

use super::*;
use crate::sync_status::{self as status, Counts, TreeStatus};

/// A folder still to walk.
struct Folder {
    id: u32,
    path: String,
    /// Under a rebuildable folder.
    rebuildable: bool,
    /// The upper layer has this folder (so it may hold copied-up files under it).
    in_upper: bool,
    /// Deleted (whited out), or under a deleted folder.
    hidden: bool,
}

impl Overlay {
    /// This tree's sync status, with `selected` (paths relative to the folder, `""` for all of it)
    /// added to its working set. The name and mount point are the caller's to fill in.
    #[must_use]
    pub fn sync_status(&self, selected: &[String]) -> TreeStatus {
        let working = self.working_files(selected);
        let cached = self.fetch.cache();
        let whiteouts = !self.lock().whiteouts.is_empty();
        let hidden_at = |path: &str| whiteouts && Self::hidden(&self.lock(), path);
        let (mut working_set, mut full) = (Counts::default(), Counts::default());
        let (mut rebuildable_bytes, mut missing_rebuildable) = (0u64, 0u64);
        let mut stack = vec![Folder {
            id: ROOT,
            path: String::new(),
            rebuildable: false,
            in_upper: true,
            hidden: false,
        }];
        while let Some(folder) = stack.pop() {
            for (id, entry) in self.manifest.children(folder.id) {
                match entry.kind {
                    Kind::Dir => {
                        let path = join(&folder.path, &entry.name);
                        let hidden = folder.hidden || hidden_at(&path);
                        let in_upper = folder.in_upper && !hidden && self.upper.stat(&path).is_ok();
                        stack.push(Folder {
                            id,
                            rebuildable: folder.rebuildable || status::is_rebuildable(&entry.name),
                            path,
                            in_upper,
                            hidden,
                        });
                    }
                    Kind::File => {
                        // The Mac keeps it to itself: it never comes, so it is not waited for.
                        if self.manifest.kept(id).is_some() {
                            continue;
                        }
                        let size = entry.size;
                        let held = !cached
                            || folder.hidden
                            || self.held_here(id, size)
                            || {
                                let path = join(&folder.path, &entry.name);
                                hidden_at(&path)
                                    || (folder.in_upper && self.upper.stat(&path).is_ok())
                            };
                        if folder.rebuildable {
                            rebuildable_bytes = rebuildable_bytes.saturating_add(size);
                            if !held {
                                missing_rebuildable = missing_rebuildable.saturating_add(size);
                            }
                            continue;
                        }
                        full.add(size, held);
                        if working.contains(&id) {
                            working_set.add(size, held);
                        }
                    }
                    Kind::Link => {}
                }
            }
        }
        let remaining = full.missing_bytes().saturating_add(missing_rebuildable);
        let budget = self.bulk_progress.budget();
        // The copy stops at its budget of cached bytes (`bulk_copy`): a tree whose missing bytes
        // would take the cache past it never completes.
        let over = budget > 0 && self.cache_bytes().saturating_add(remaining) > budget;
        let copy = self.bulk_progress.state(remaining, over);
        TreeStatus::of(working_set, full, rebuildable_bytes, &copy)
    }

    /// Bytes the bulk copy moved since this overlay opened.
    #[must_use]
    pub fn bulk_moved_bytes(&self) -> u64 {
        self.bulk_progress.moved_bytes()
    }

    /// Whether the cache or the content store holds every blob of file `id` of `size` bytes.
    fn held_here(&self, id: u32, size: u64) -> bool {
        Self::keys_of(id, size).all(|key| self.cache_lock().has(key) || self.in_content(key))
    }

    /// The working set: pins, the Mac's warm set, the replay list and this mount's reads, and
    /// every file at or under `selected`.
    fn working_files(&self, selected: &[String]) -> HashSet<u32> {
        let (mut files, _) = self.pinned_files();
        files.extend(self.warmed.lock().unwrap_or_else(PoisonError::into_inner).iter().copied());
        files.extend(self.replay_files());
        for path in selected {
            if let Ok(path) = pin::normalize(path)
                && let Ok((under, _)) = self.files_under(&path)
            {
                files.extend(under);
            }
        }
        files
    }
}
