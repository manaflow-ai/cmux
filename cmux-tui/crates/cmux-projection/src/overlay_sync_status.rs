//! The overlay's side of the sync status ([`crate::sync_status`]): one walk of the listing that
//! counts, for every file, whether this machine holds its bytes, and which files are the working
//! set. Metadata only: no byte is read or fetched. The cache index is asked first (in memory);
//! the content store, the whiteouts and the upper layer only for a file the cache lacks, and the
//! upper layer only under a folder it has. A folder's `.gitignore` is read only when this machine
//! holds it (cache, content store or upper layer): the status never fetches.

use super::*;
use crate::sync_status::{self as status, Counts, TreeStatus};
use ignore::Match;
use ignore::gitignore::{Gitignore, GitignoreBuilder};
use std::rc::Rc;

/// The largest `.gitignore` read for the status.
const MAX_GITIGNORE: u64 = 1 << 20;

/// The `.gitignore` rules in force in a folder, its own last (deepest wins).
type Rules = Rc<Vec<Rc<Gitignore>>>;

/// Whether `rules` ignore the tree path `path` (deepest `.gitignore` first, as git reads them).
fn ignored_by(rules: &Rules, path: &str, is_dir: bool) -> bool {
    let at = Path::new("/").join(path);
    for rules in rules.iter().rev() {
        match rules.matched(&at, is_dir) {
            Match::Ignore(_) => return true,
            Match::Whitelist(_) => return false,
            Match::None => {}
        }
    }
    false
}

/// `rules` with the `.gitignore` text of folder `path` added (unchanged when it has no rule).
fn with_gitignore(rules: &Rules, path: &str, text: &[u8]) -> Rules {
    let mut builder = GitignoreBuilder::new(Path::new("/").join(path));
    for line in String::from_utf8_lossy(text).lines() {
        // A bad line is skipped, as git skips it.
        let _ = builder.add_line(None, line);
    }
    match builder.build() {
        Ok(gitignore) if !gitignore.is_empty() => {
            let mut all = rules.as_ref().clone();
            all.push(Rc::new(gitignore));
            Rc::new(all)
        }
        _ => Rc::clone(rules),
    }
}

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
    /// Ignored by a `.gitignore` above it (a file under an ignored folder can not be let back in).
    ignored: bool,
    /// The `.gitignore` rules above this folder.
    rules: Rules,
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
        let (mut ignored_bytes, mut missing_ignored) = (0u64, 0u64);
        let mut stack = vec![Folder {
            id: ROOT,
            path: String::new(),
            rebuildable: false,
            in_upper: true,
            hidden: false,
            ignored: false,
            rules: Rules::default(),
        }];
        while let Some(folder) = stack.pop() {
            let rules = if folder.ignored || folder.rebuildable || folder.hidden {
                Rc::clone(&folder.rules)
            } else {
                match self.held_gitignore(&folder) {
                    Some(text) => with_gitignore(&folder.rules, &folder.path, &text),
                    None => Rc::clone(&folder.rules),
                }
            };
            for (id, entry) in self.manifest.children(folder.id) {
                match entry.kind {
                    Kind::Dir => {
                        let path = join(&folder.path, &entry.name);
                        let hidden = folder.hidden || hidden_at(&path);
                        let in_upper = folder.in_upper && !hidden && self.upper.stat(&path).is_ok();
                        let ignored = folder.ignored || ignored_by(&rules, &path, true);
                        stack.push(Folder {
                            id,
                            rebuildable: folder.rebuildable || status::is_rebuildable(&entry.name),
                            path,
                            in_upper,
                            hidden,
                            ignored,
                            rules: Rc::clone(&rules),
                        });
                    }
                    Kind::File => {
                        // The Mac keeps it to itself: it never comes, so it is not waited for.
                        if self.manifest.kept(id).is_some() {
                            continue;
                        }
                        let size = entry.size;
                        let held = !cached || folder.hidden || self.held_here(id, size) || {
                            let path = join(&folder.path, &entry.name);
                            hidden_at(&path) || (folder.in_upper && self.upper.stat(&path).is_ok())
                        };
                        if folder.rebuildable {
                            rebuildable_bytes = rebuildable_bytes.saturating_add(size);
                            if !held {
                                missing_rebuildable = missing_rebuildable.saturating_add(size);
                            }
                            continue;
                        }
                        if folder.ignored
                            || (!rules.is_empty()
                                && ignored_by(&rules, &join(&folder.path, &entry.name), false))
                        {
                            ignored_bytes = ignored_bytes.saturating_add(size);
                            if !held {
                                missing_ignored = missing_ignored.saturating_add(size);
                            }
                            // A file the chat named is waited for, ignored or not (a local `.env`).
                            if working.contains(&id) {
                                working_set.add(size, held);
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
        let remaining = full
            .missing_bytes()
            .saturating_add(missing_rebuildable)
            .saturating_add(missing_ignored);
        let budget = self.sync.bulk.budget();
        // The copy stops at its budget (`bulk_copy`: the content store's room on the disk, or the
        // cache's share without one): a tree whose missing bytes would pass it never completes.
        let over = budget > 0 && self.bulk_held().saturating_add(remaining) > budget;
        let copy = self.sync.bulk.state(remaining, over);
        TreeStatus { ignored_bytes, ..TreeStatus::of(working_set, full, rebuildable_bytes, &copy) }
    }

    /// `folder`'s `.gitignore` when this machine holds its bytes: copied up into the upper layer,
    /// or in the cache or the content store. Never a fetch.
    fn held_gitignore(&self, folder: &Folder) -> Option<Vec<u8>> {
        let path = join(&folder.path, ".gitignore");
        if Self::hidden(&self.lock(), &path) {
            return None;
        }
        if folder.in_upper
            && let Ok(stat) = self.upper.stat(&path)
        {
            if stat.is_dir() || stat.size > MAX_GITIGNORE {
                return None;
            }
            let file = self.upper.open_existing(&path, libc::O_RDONLY).ok()?;
            return read_range(&file, 0, usize::try_from(stat.size).ok()?);
        }
        let id = self.manifest.lookup(folder.id, ".gitignore")?;
        let entry = self.manifest.entry(id)?;
        if entry.kind != Kind::File
            || entry.size > MAX_GITIGNORE
            || self.manifest.kept(id).is_some()
        {
            return None;
        }
        if !self.held_here(id, entry.size) {
            return None;
        }
        self.cached_of((id, WHOLE), entry.size)
    }

    /// SHA-256 of the bytes this machine holds of the Mac's file at `path` (the listing's
    /// version, or the one the Mac re-listed): what the machine's edit started from. None when
    /// `path` is no file of the listing or the cache and content store do not hold all of it.
    /// Never triggers a remote fetch: Bring Back asks this for files whose change time moved on
    /// the Mac while their size and modification time stayed (`projection.bases`), and to verify
    /// three-way git merge bases.
    #[must_use]
    pub fn base_digest(&self, path: &str) -> Option<[u8; 32]> {
        use sha2::Digest as _;
        let id = self.manifest.resolve(path)?;
        if self.manifest.entry(id)?.kind != Kind::File {
            return None;
        }
        let (stat, _) = self.stat_of(id)?;
        if !self.held_here(id, stat.size) {
            return None;
        }
        let mut hasher = sha2::Sha256::new();
        let mut total = 0u64;
        for key in Self::keys_of(id, stat.size) {
            let bytes = self.cached(key)?;
            total = total.saturating_add(bytes.len() as u64);
            hasher.update(&bytes);
        }
        (total == stat.size).then(|| hasher.finalize().into())
    }

    /// Bytes the bulk copy moved since this overlay opened.
    #[must_use]
    pub fn bulk_moved_bytes(&self) -> u64 {
        self.sync.bulk.moved_bytes()
    }

    /// Whether the cache or the content store holds every blob of file `id` of `size` bytes.
    fn held_here(&self, id: u32, size: u64) -> bool {
        Self::keys_of(id, size).all(|key| self.cache_lock().has(key) || self.in_content(key))
    }

    /// The working set: pins, the Mac's warm set, the replay list and this mount's reads, and
    /// every file at or under `selected`.
    fn working_files(&self, selected: &[String]) -> HashSet<u32> {
        let (mut files, _) = self.pinned_files();
        files.extend(
            self.sync.warmed.lock().unwrap_or_else(PoisonError::into_inner).iter().copied(),
        );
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
