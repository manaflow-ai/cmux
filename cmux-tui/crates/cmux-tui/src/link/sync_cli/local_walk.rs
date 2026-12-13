//! The plain walk of a folder outside git ([`walk_plain_in`]). Its folders are listed on several
//! threads at once, each opened by name through the folder that listed it (never through a
//! symlink), each entry read with one `fstatat` through that folder ([`place::Dir::entry_meta`]).
//! What each folder holds is then added to the listing in the order one thread would walk it, so
//! the listing, its named skips and where a cap stops it are the same as a walk on one thread.
//!
//! In a copy, a folder holding `.git` is a repository of its own. Its files go by its own ignore
//! rules (its `.gitignore` files and `.git/info/exclude`), not the outer folder's, as git reads
//! them. Its `.git` folder goes as a git copy's does ([`git_pick`]: the allow-listed state,
//! configs with only allow-listed settings, reflogs with no URL user info), so git works there on
//! the machine and a pull brings its commits back; its hooks, other worktrees' folders, LFS objects
//! and anything else kept in it (a checkout inside `.git`) stay here, never listed. A linked
//! worktree's `.git` file names a folder of this Mac: it stays, named ([`Why::NestedRepository`]).
//! Before, the walk sent a nested `.git` as plain files, hooks and unfiltered config included, and
//! spent most of a folder of checkouts' listing in it.

use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Condvar, Mutex, PoisonError};
use std::time::Instant;

use anyhow::Context as _;
use ignore::gitignore::Gitignore;

use super::{
    LocalFile, LocalSet, Rules, Source, Why, clean_config, git_state_path, git_text, holdable,
    ignored_by, permissions_of, place, read_gitignore, skips, swapped, without_user_info,
};

/// Most threads a walk lists on.
const MOST_THREADS: usize = 8;

/// Files the walk finds before it reads its time bound: the cap reads its clock once every
/// 1,024 files ([`super::super::size_cap::Cap::charge`]), so a listing that stops at its time
/// bound still holds a first pass of that many files, as a walk on one thread did.
const FILES_BEFORE_THE_CLOCK: u64 = 1024;

/// One entry of a listed folder, as it goes into the listing.
enum Item {
    File(String, LocalFile, u64),
    Link(String, super::super::Linked),
    Skip(String, Why),
    /// A folder `enter` refused: counted, never named.
    Refused,
    /// A folder whose own entries were listed on their own, added at this place.
    Dir(String),
}

/// How a queued folder is opened: the top is open already; any other by its name in its parent.
enum Open {
    Held(place::Dir),
    Child(Arc<place::Dir>, String),
}

/// The ignore rules a queued folder's entries go by.
enum Ignores {
    /// These, the folder's own `.gitignore` among them (the top's, read by the caller).
    These(Arc<Vec<Gitignore>>),
    /// Its parent's: the folder adds its own `.gitignore`, or starts over as a repository.
    Below(Arc<Vec<Gitignore>>),
}

struct Job {
    /// The folder, relative to the top ("" for the top itself).
    relative: String,
    path: PathBuf,
    open: Open,
    ignores: Ignores,
    /// Inside a repository's `.git` folder: that folder, relative to the top.
    git: Option<Arc<str>>,
}

#[derive(Default)]
struct Queue {
    jobs: Vec<Job>,
    /// Folders being listed now.
    busy: usize,
}

struct Walk<'a> {
    top: &'a Path,
    rules: Rules,
    enter: &'a (dyn Fn(&str) -> bool + Sync),
    /// The cap's bounds ([`super::super::size_cap::Cap::walk_bounds`]): past these many files, or
    /// at this time, the walk stops listing.
    most: Option<u64>,
    until: Option<Instant>,
    found: AtomicU64,
    stop: AtomicBool,
    timed_out: AtomicBool,
    error: Mutex<Option<anyhow::Error>>,
    listed: Mutex<HashMap<String, Vec<Item>>>,
    queue: Mutex<Queue>,
    ready: Condvar,
}

/// Adds every file below `dir` of the folder `top` (outside git), `handle` holding `dir` open and
/// `ignores` the `.gitignore` rules from `top` down to `dir` (a copy's; none for a share), by the
/// module doc of [`super`]. A folder `enter` refuses (by its path from `top`) is never entered and
/// counts once as skipped.
pub(in super::super) fn walk_plain_in(
    set: &mut LocalSet,
    rules: Rules,
    enter: &(dyn Fn(&str) -> bool + Sync),
    top: &Path,
    dir: &Path,
    handle: place::Dir,
    ignores: Vec<Gitignore>,
) -> anyhow::Result<()> {
    let Some(relative) = dir.strip_prefix(top).ok().and_then(Path::to_str) else { return Ok(()) };
    let relative = relative.to_owned();
    let (most, until) = match set.cap.as_ref().map(super::super::size_cap::Cap::walk_bounds) {
        Some((most, until)) => (Some(most), until),
        None => (None, None),
    };
    let walk = Walk {
        top,
        rules,
        enter,
        most,
        until,
        found: AtomicU64::new(0),
        stop: AtomicBool::new(false),
        timed_out: AtomicBool::new(false),
        error: Mutex::new(None),
        listed: Mutex::new(HashMap::new()),
        queue: Mutex::new(Queue::default()),
        ready: Condvar::new(),
    };
    walk.run(Job {
        relative: relative.clone(),
        path: dir.to_path_buf(),
        open: Open::Held(handle),
        ignores: Ignores::These(Arc::new(ignores)),
        git: None,
    });
    if let Some(error) = walk.error.into_inner().unwrap_or_else(PoisonError::into_inner) {
        return Err(error);
    }
    let timed_out = walk.timed_out.load(Ordering::Relaxed);
    let mut listed = walk.listed.into_inner().unwrap_or_else(PoisonError::into_inner);
    add_listed(set, &mut listed, &relative, timed_out)
}

/// Adds the entries listed of the folder `dir`, and of each folder in it at its place, in the
/// order they were listed: a cap's file limit stops the listing at the same file as a walk on
/// one thread. A folder the walk never reached (it stopped at the cap's bounds) ends the listing
/// there, as at the file limit.
fn add_listed(
    set: &mut LocalSet,
    listed: &mut HashMap<String, Vec<Item>>,
    dir: &str,
    timed_out: bool,
) -> anyhow::Result<()> {
    let Some(items) = listed.remove(dir) else {
        return match set.cap.as_mut() {
            Some(cap) => Err(cap.stop(timed_out).into()),
            None => Ok(()),
        };
    };
    for item in items {
        match item {
            Item::File(relative, file, bytes) => set.add(relative, file, bytes)?,
            Item::Link(relative, linked) => {
                set.links.insert(relative, linked);
            }
            Item::Skip(relative, why) => set.skips.note(&relative, why),
            Item::Refused => set.skipped = set.skipped.saturating_add(1),
            Item::Dir(relative) => add_listed(set, listed, &relative, timed_out)?,
        }
    }
    Ok(())
}

fn lock<T>(mutex: &Mutex<T>) -> std::sync::MutexGuard<'_, T> {
    mutex.lock().unwrap_or_else(PoisonError::into_inner)
}

impl Walk<'_> {
    fn run(&self, top: Job) {
        lock(&self.queue).jobs.push(top);
        let threads = std::thread::available_parallelism()
            .map_or(4, std::num::NonZero::get)
            .clamp(1, MOST_THREADS);
        std::thread::scope(|scope| {
            for _ in 0..threads {
                scope.spawn(|| self.work());
            }
        });
    }

    fn work(&self) {
        while let Some(job) = self.next() {
            let relative = job.relative.clone();
            match self.list(job) {
                Ok((items, jobs)) => {
                    lock(&self.listed).insert(relative, items);
                    self.done(jobs);
                }
                Err(error) => {
                    lock(&self.error).get_or_insert(error);
                    self.stop.store(true, Ordering::Relaxed);
                    self.done(Vec::new());
                }
            }
        }
    }

    /// The next folder to list; none once every folder is listed or the walk stopped.
    fn next(&self) -> Option<Job> {
        let mut queue = lock(&self.queue);
        loop {
            if self.found.load(Ordering::Relaxed) >= FILES_BEFORE_THE_CLOCK
                && self.until.is_some_and(|until| Instant::now() >= until)
            {
                self.timed_out.store(true, Ordering::Relaxed);
                self.stop.store(true, Ordering::Relaxed);
            }
            if self.stop.load(Ordering::Relaxed) {
                return None;
            }
            if let Some(job) = queue.jobs.pop() {
                queue.busy += 1;
                return Some(job);
            }
            if queue.busy == 0 {
                return None;
            }
            queue = self.ready.wait(queue).unwrap_or_else(PoisonError::into_inner);
        }
    }

    fn done(&self, jobs: Vec<Job>) {
        let mut queue = lock(&self.queue);
        // Last in, first out, so the folders in it are listed in the order the listing adds them
        // ([`add_listed`]): a walk stopped at its bounds then keeps the longest run of the listing.
        queue.jobs.extend(jobs.into_iter().rev());
        queue.busy = queue.busy.saturating_sub(1);
        drop(queue);
        self.ready.notify_all();
    }

    /// The entries of one folder, and the folders in it to list next.
    fn list(&self, job: Job) -> anyhow::Result<(Vec<Item>, Vec<Job>)> {
        let copy = self.rules == Rules::Copy;
        let handle = match job.open {
            Open::Held(handle) => handle,
            Open::Child(parent, name) => match parent.child(&name) {
                Ok(Some(child)) => child,
                Ok(None) => return Ok((Vec::new(), Vec::new())),
                // A symlink or file there since its parent listed it: as any entry, at its place.
                Err(error) if swapped(&error) => {
                    let (now, meta) = parent.entry_meta(&name)?;
                    if matches!(now, place::Entry::Dir) {
                        return Ok((Vec::new(), Vec::new()));
                    }
                    let item = self.entry(&job.relative, &job.path, &parent, &name, now, meta)?;
                    return Ok((item.into_iter().collect(), Vec::new()));
                }
                Err(error) => {
                    return Err(error)
                        .with_context(|| format!("cannot list {}", job.path.display()));
                }
            },
        };
        let names =
            handle.names().with_context(|| format!("cannot list {}", job.path.display()))?;
        if let Some(git) = job.git {
            return self.list_git(&job.path, &git, handle, names);
        }
        let ignores = match job.ignores {
            Ignores::These(these) => these,
            Ignores::Below(outer) if !copy => outer,
            Ignores::Below(outer) => {
                let repository = names
                    .iter()
                    .filter_map(|name| name.to_str())
                    .any(super::super::names::is_dotgit);
                let mut rules = if repository { Vec::new() } else { (*outer).clone() };
                if repository {
                    rules.extend(read_exclude(&job.path));
                }
                rules.extend(read_gitignore(&job.path));
                Arc::new(rules)
            }
        };
        let handle = Arc::new(handle);
        let mut items = Vec::with_capacity(names.len());
        let mut jobs = Vec::new();
        for name in names {
            let path = job.path.join(&name);
            let Ok(relative) = path.strip_prefix(self.top) else { continue };
            let Some(relative) = relative.to_str() else {
                items.push(Item::Skip(relative.to_string_lossy().into_owned(), Why::NameNotUtf8));
                continue;
            };
            if crate::link::sync_cli::names::local_only(&relative) {
                continue;
            }
            let name = relative.rsplit('/').next().unwrap_or(relative);
            let (entry, meta) = handle
                .entry_meta(name)
                .with_context(|| format!("cannot read {}", path.display()))?;
            if copy && super::super::names::is_dotgit(name) {
                match entry {
                    place::Entry::Missing => {}
                    place::Entry::Dir => {
                        items.push(Item::Dir(relative.to_owned()));
                        jobs.push(Job {
                            relative: relative.to_owned(),
                            path: path.clone(),
                            open: Open::Child(Arc::clone(&handle), name.to_owned()),
                            ignores: Ignores::Below(Arc::clone(&ignores)),
                            git: Some(Arc::from(relative)),
                        });
                    }
                    _ => items.push(Item::Skip(relative.to_owned(), Why::NestedRepository)),
                }
                continue;
            }
            match entry {
                place::Entry::Missing => {}
                place::Entry::Dir => {
                    if let Some(why) = skips::credential(relative, true).filter(|_| copy) {
                        items.push(Item::Skip(format!("{relative}/"), why));
                    } else if copy && skips::heavy(&job.path, name) {
                        items.push(Item::Skip(format!("{relative}/"), Why::Heavy));
                    } else if copy && ignored_by(&ignores, &path, true) {
                        items.push(Item::Skip(format!("{relative}/"), Why::Ignored));
                    } else if !(self.enter)(relative) {
                        items.push(Item::Refused);
                    } else {
                        items.push(Item::Dir(relative.to_owned()));
                        jobs.push(Job {
                            relative: relative.to_owned(),
                            path: path.clone(),
                            open: Open::Child(Arc::clone(&handle), name.to_owned()),
                            ignores: Ignores::Below(Arc::clone(&ignores)),
                            git: None,
                        });
                    }
                }
                other => {
                    // A secret keeps its own reason; any other ignored file stays as ignored.
                    if copy
                        && ignored_by(&ignores, &path, false)
                        && skips::secret_at(self.top, relative)
                            .or_else(|| skips::credential(relative, false))
                            .is_none()
                    {
                        items.push(Item::Skip(relative.to_owned(), Why::Ignored));
                    } else {
                        items.extend(self.entry(relative, &path, &handle, name, other, meta)?);
                    }
                }
            }
        }
        self.count(&items);
        Ok((items, jobs))
    }

    /// Counts the files of a listed folder: past the cap's most, the walk stops.
    fn count(&self, items: &[Item]) {
        let files = items.iter().filter(|item| matches!(item, Item::File(..))).count() as u64;
        let found = self.found.fetch_add(files, Ordering::Relaxed).saturating_add(files);
        if self.most.is_some_and(|most| found > most) {
            self.stop.store(true, Ordering::Relaxed);
        }
    }

    /// The entries of a folder in the `.git` folder `git` of a repository inside the copy, by a
    /// git copy's rules ([`git_pick`]); a folder whose files could never go is not entered.
    fn list_git(
        &self,
        path: &Path,
        git: &Arc<str>,
        handle: place::Dir,
        names: Vec<std::ffi::OsString>,
    ) -> anyhow::Result<(Vec<Item>, Vec<Job>)> {
        let handle = Arc::new(handle);
        let mut items = Vec::new();
        let mut jobs = Vec::new();
        for name in names {
            let path = path.join(&name);
            let Some(relative) = path.strip_prefix(self.top).ok().and_then(Path::to_str) else {
                continue;
            };
            let Some(inside) =
                relative.strip_prefix(&**git).and_then(|rest| rest.strip_prefix('/'))
            else {
                continue;
            };
            let name = relative.rsplit('/').next().unwrap_or(relative);
            let (entry, meta) = handle
                .entry_meta(name)
                .with_context(|| format!("cannot read {}", path.display()))?;
            match entry {
                place::Entry::Missing => {}
                place::Entry::Dir if git_state_path(inside) => {
                    items.push(Item::Dir(relative.to_owned()));
                    jobs.push(Job {
                        relative: relative.to_owned(),
                        path: path.clone(),
                        open: Open::Child(Arc::clone(&handle), name.to_owned()),
                        ignores: Ignores::These(Arc::new(Vec::new())),
                        git: Some(Arc::clone(git)),
                    });
                }
                place::Entry::Dir => {}
                other => match git_pick(inside, &path, &handle, name, &other)? {
                    GitPick::Leave => {}
                    GitPick::Bytes(bytes) => {
                        let size = bytes.len() as u64;
                        let file = LocalFile {
                            source: Source::Bytes(bytes),
                            permissions: 0o644,
                            id: None,
                        };
                        items.push(Item::File(relative.to_owned(), file, size));
                    }
                    GitPick::AsIs => {
                        items.extend(self.as_is(relative, &path, &handle, name, other, meta)?);
                    }
                },
            }
        }
        self.count(&items);
        Ok((items, jobs))
    }

    /// The entry `name` (not a folder) of the folder `dir` holds open, as `entry` (and `meta`,
    /// a regular file's) found it: a secret or credential file of a copy is left out, a regular
    /// file and a symlink go, anything else is named skipped.
    fn entry(
        &self,
        relative: &str,
        path: &Path,
        dir: &place::Dir,
        name: &str,
        entry: place::Entry,
        meta: Option<place::Meta>,
    ) -> anyhow::Result<Option<Item>> {
        if self.rules == Rules::Copy
            && let Some(why) =
                skips::secret_at(self.top, relative).or_else(|| skips::credential(relative, false))
        {
            return Ok(Some(Item::Skip(relative.to_owned(), why)));
        }
        self.as_is(relative, path, dir, name, entry, meta)
    }

    /// The entry `name` (not a folder) of the folder `dir` holds open, with no rule of a copy's
    /// on its name: a regular file and a symlink go, anything else is named skipped.
    fn as_is(
        &self,
        relative: &str,
        path: &Path,
        dir: &place::Dir,
        name: &str,
        entry: place::Entry,
        meta: Option<place::Meta>,
    ) -> anyhow::Result<Option<Item>> {
        Ok(match entry {
            place::Entry::File { .. } if !holdable(relative) => {
                Some(Item::Skip(relative.to_owned(), skips::unholdable(relative)))
            }
            place::Entry::File { mode } => meta.map(|meta| {
                let file = LocalFile {
                    source: Source::File(path.to_path_buf()),
                    permissions: permissions_of(mode),
                    id: Some(meta.id),
                };
                Item::File(relative.to_owned(), file, meta.size)
            }),
            place::Entry::Link => {
                super::super::listed::link_at(self.top, relative, path, dir, name)?.map(|link| {
                    match link {
                        Ok(kept) => Item::Link(relative.to_owned(), kept),
                        Err(why) => Item::Skip(relative.to_owned(), why),
                    }
                })
            }
            place::Entry::Other => Some(Item::Skip(relative.to_owned(), Why::Special)),
            place::Entry::Missing | place::Entry::Dir => None,
        })
    }
}

/// The `.git/info/exclude` rules of the repository at `dir`, when its `.git` is a folder and the
/// file a regular one of a sane size (a worktree's `.git` file names its repository elsewhere).
pub(in super::super) fn read_exclude(dir: &Path) -> Option<Gitignore> {
    let file = dir.join(".git").join("info").join("exclude");
    let meta = std::fs::symlink_metadata(&file).ok()?;
    if !meta.file_type().is_file() || meta.len() > 1 << 20 {
        return None;
    }
    let mut builder = ignore::gitignore::GitignoreBuilder::new(dir);
    builder.add(&file);
    builder.build().ok()
}

/// What goes of the file at `relative` of a git folder.
pub(in super::super) enum GitPick {
    /// It stays here.
    Leave,
    /// These bytes go in its place (a config with only allow-listed settings, a reflog with no
    /// URL user info).
    Bytes(Vec<u8>),
    /// It goes as the entry it is.
    AsIs,
}

/// What goes of the file at `relative` of a git folder (`name` in `dir`, at `path`, as `entry`
/// found it), by the rules in the module doc: a repository's own, or one inside a plain copy.
pub(in super::super) fn git_pick(
    relative: &str,
    path: &Path,
    dir: &place::Dir,
    name: &str,
    entry: &place::Entry,
) -> anyhow::Result<GitPick> {
    let parts: Vec<&str> = relative.split('/').collect();
    if !git_state_path(relative) || relative.ends_with(".lock") {
        return Ok(GitPick::Leave);
    }
    // Paths of this Mac: the borrowed objects go instead ([`super::collect`]).
    if matches!(relative, "objects/info/alternates" | "objects/info/http-alternates") {
        return Ok(GitPick::Leave);
    }
    // Below refs/, logs/ and objects/ names are refs and hashes, never
    // hooks or config files, so a branch called `hooks` still goes.
    let data_at = parts.iter().position(|part| matches!(*part, "refs" | "logs" | "objects"));
    let read = || git_text(dir, name, entry, path);
    if data_at.is_none() && matches!(name, "config" | "config.worktree") {
        let Some(bytes) = read()? else { return Ok(GitPick::Leave) };
        let text = String::from_utf8_lossy(&bytes).into_owned();
        return Ok(GitPick::Bytes(clean_config(&text).into_bytes()));
    }
    if data_at.and_then(|index| parts.get(index)) == Some(&"logs") {
        let Some(bytes) = read()? else { return Ok(GitPick::Leave) };
        let text = String::from_utf8_lossy(&bytes).into_owned();
        let cleaned: String = text.split_inclusive('\n').map(without_user_info).collect();
        return Ok(GitPick::Bytes(cleaned.into_bytes()));
    }
    Ok(GitPick::AsIs)
}

#[cfg(test)]
#[path = "local_walk_tests.rs"]
mod tests;
