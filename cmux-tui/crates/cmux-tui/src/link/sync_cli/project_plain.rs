//! Streaming plain-folder and nested-repository discovery for Cloud folder projections.
//!
//! Walks directories in parallel across a bounded worker pool and streams discovered entries into
//! [`super::sort::RunSorter`] without retaining a full `HashMap<String, Vec<Item>>` or `LocalSet`.

use std::collections::HashSet;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::mpsc::{SyncSender, sync_channel};
use std::sync::{Arc, Condvar, Mutex, PoisonError};

use anyhow::Context as _;
use ignore::gitignore::Gitignore;

use super::super::listed::link_at;
use super::super::local::{
    self, GitPick, git_listing, git_pick, git_state_path, harness, holdable, ignored_by,
    permissions_of, plain_ignores, read_exclude, read_gitignore, swapped,
};
use super::super::names;
use super::super::place;
use super::super::project_kept::{stat_beneath, why_kept};
use super::super::skips;
use super::sort::{
    ORIGIN_MADE, ORIGIN_NONE, ORIGIN_ROOT, PRIO_KEPT, PRIO_REAL, REC_FILE, REC_KEPT_FILE, REC_LINK,
    RunSorter, StagedRecord,
};

const MOST_THREADS: usize = 8;
const CHANNEL_DEPTH: usize = 128;
const BATCH_CAP: usize = 256;

enum PlainEvent {
    Record(StagedRecord),
    MadeFile {
        relative: String,
        bytes: Vec<u8>,
    },
    NestedRepo(String),
    HeadDir(String),
    /// A folder `skip` named, left unwalked.
    Skipped(String),
}

enum Open {
    Held(place::Dir),
    Child(Arc<place::Dir>, String),
}

enum Ignores {
    These(Arc<Vec<Gitignore>>),
    Below(Arc<Vec<Gitignore>>),
}

struct PlainJob {
    relative: String,
    path: PathBuf,
    open: Open,
    ignores: Ignores,
    git: Option<Arc<str>>,
}

#[derive(Default)]
struct PlainQueue {
    jobs: Vec<PlainJob>,
    busy: usize,
}

struct PlainWalk<'a> {
    top: &'a Path,
    head_only: bool,
    /// Folders (paths from the top) a whole listing does not walk: the last listing left them on
    /// this Mac ([`super::fit_hint`]).
    skip: &'a HashSet<String>,
    stop: AtomicBool,
    error: Mutex<Option<anyhow::Error>>,
    queue: Mutex<PlainQueue>,
    ready: Condvar,
}

fn lock<T>(mutex: &Mutex<T>) -> std::sync::MutexGuard<'_, T> {
    mutex.lock().unwrap_or_else(PoisonError::into_inner)
}

/// Lists `folder` into `sorter`. A whole listing (`!head_only`) walks no folder `skip` names:
/// each one it met in place of a walk goes in `skipped`.
pub(super) fn discover_plain(
    folder: &Path,
    head_only: bool,
    skip: &HashSet<String>,
    sorter: &mut RunSorter,
    head_dirs: &mut Vec<String>,
    skipped: &mut Vec<String>,
) -> anyhow::Result<()> {
    let handle =
        place::Dir::open(folder).with_context(|| format!("cannot list {}", folder.display()))?;
    let ignores = plain_ignores(folder, folder);
    let walk = PlainWalk {
        top: folder,
        head_only,
        skip,
        stop: AtomicBool::new(false),
        error: Mutex::new(None),
        queue: Mutex::new(PlainQueue::default()),
        ready: Condvar::new(),
    };
    lock(&walk.queue).jobs.push(PlainJob {
        relative: String::new(),
        path: folder.to_path_buf(),
        open: Open::Held(handle),
        ignores: Ignores::These(Arc::new(ignores)),
        git: None,
    });
    let threads = std::thread::available_parallelism()
        .map_or(4, std::num::NonZero::get)
        .clamp(1, MOST_THREADS);
    let (tx, rx) = sync_channel::<Vec<PlainEvent>>(CHANNEL_DEPTH);
    let mut nested_repos: Vec<String> = Vec::new();
    let mut collector_error: Option<anyhow::Error> = None;

    std::thread::scope(|scope| {
        for _ in 0..threads {
            let tx = tx.clone();
            let walk_ref = &walk;
            scope.spawn(move || walk_ref.work(tx));
        }
        drop(tx);
        for batch in rx {
            for event in batch {
                let res = match event {
                    PlainEvent::Record(rec) => sorter.push(rec),
                    PlainEvent::MadeFile { relative, bytes } => {
                        sorter.append_made_bytes(&bytes).and_then(|(off, len)| {
                            sorter.push(StagedRecord {
                                nul_key: StagedRecord::key_bytes(&relative),
                                priority: PRIO_REAL,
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
                        })
                    }
                    PlainEvent::NestedRepo(repo) => {
                        nested_repos.push(repo);
                        Ok(())
                    }
                    PlainEvent::HeadDir(dir) => {
                        head_dirs.push(dir);
                        Ok(())
                    }
                    PlainEvent::Skipped(dir) => {
                        skipped.push(dir);
                        Ok(())
                    }
                };
                if let Err(err) = res {
                    walk.stop.store(true, Ordering::Relaxed);
                    collector_error.get_or_insert(err);
                    break;
                }
            }
        }
    });

    if let Some(error) = walk.error.into_inner().unwrap_or_else(PoisonError::into_inner) {
        return Err(error);
    }
    if let Some(error) = collector_error {
        return Err(error);
    }
    head_dirs.sort();
    head_dirs.dedup();
    skipped.sort();
    skipped.dedup();

    if !head_only {
        nested_repos.sort();
        nested_repos.dedup();
        stream_tracked_kept(folder, &nested_repos, sorter)?;
    }
    Ok(())
}

impl PlainWalk<'_> {
    fn work(&self, tx: SyncSender<Vec<PlainEvent>>) {
        let mut batch = Vec::with_capacity(BATCH_CAP);
        while let Some(job) = self.next() {
            match self.list(job, &mut batch, &tx) {
                Ok(jobs) => self.done(jobs),
                Err(error) => {
                    lock(&self.error).get_or_insert(error);
                    self.stop.store(true, Ordering::Relaxed);
                    self.done(Vec::new());
                }
            }
        }
        if !batch.is_empty() {
            let _ = tx.send(batch);
        }
    }

    fn next(&self) -> Option<PlainJob> {
        let mut queue = lock(&self.queue);
        loop {
            if self.stop.load(Ordering::Relaxed) {
                return None;
            }
            if let Some(job) = queue.jobs.pop() {
                queue.busy = queue.busy.saturating_add(1);
                return Some(job);
            }
            if queue.busy == 0 {
                return None;
            }
            queue = self.ready.wait(queue).unwrap_or_else(PoisonError::into_inner);
        }
    }

    fn done(&self, jobs: Vec<PlainJob>) {
        let mut queue = lock(&self.queue);
        queue.jobs.extend(jobs);
        queue.busy = queue.busy.saturating_sub(1);
        drop(queue);
        self.ready.notify_all();
    }

    fn emit(
        &self,
        event: PlainEvent,
        batch: &mut Vec<PlainEvent>,
        tx: &SyncSender<Vec<PlainEvent>>,
    ) {
        batch.push(event);
        if batch.len() >= BATCH_CAP {
            let full = std::mem::replace(batch, Vec::with_capacity(BATCH_CAP));
            if tx.send(full).is_err() {
                self.stop.store(true, Ordering::Relaxed);
            }
        }
    }

    fn list(
        &self,
        job: PlainJob,
        batch: &mut Vec<PlainEvent>,
        tx: &SyncSender<Vec<PlainEvent>>,
    ) -> anyhow::Result<Vec<PlainJob>> {
        let handle = match job.open {
            Open::Held(handle) => handle,
            Open::Child(parent, name) => match parent.child(&name) {
                Ok(Some(child)) => child,
                Ok(None) => return Ok(Vec::new()),
                Err(error) if swapped(&error) => {
                    let (now, meta) = parent.entry_meta(&name)?;
                    if !matches!(now, place::Entry::Dir) {
                        self.emit_entry(
                            &job.relative,
                            &job.path,
                            &parent,
                            &name,
                            now,
                            meta,
                            batch,
                            tx,
                        )?;
                    }
                    return Ok(Vec::new());
                }
                Err(error) => {
                    return Err(error)
                        .with_context(|| format!("cannot list {}", job.path.display()));
                }
            },
        };
        if let Some(git) = job.git {
            return self.list_git(&job.path, &git, handle, batch, tx);
        }
        let ignores = match job.ignores {
            Ignores::These(these) => these,
            Ignores::Below(outer) => {
                let repository =
                    handle.entry(".git").is_ok_and(|e| !matches!(e, place::Entry::Missing))
                        || handle.entry(".GIT").is_ok_and(|e| !matches!(e, place::Entry::Missing));
                if repository {
                    let mut rules = Vec::new();
                    rules.extend(read_exclude(&job.path));
                    rules.extend(read_gitignore(&job.path));
                    Arc::new(rules)
                } else if let Some(local_ignore) = read_gitignore(&job.path) {
                    let mut rules = (*outer).clone();
                    rules.push(local_ignore);
                    Arc::new(rules)
                } else {
                    outer
                }
            }
        };
        let handle = Arc::new(handle);
        let mut jobs = Vec::new();
        let mut visit_err: Option<anyhow::Error> = None;
        handle
            .for_each_name(|raw| {
                if self.stop.load(Ordering::Relaxed) || visit_err.is_some() {
                    return Ok(());
                }
                let Ok(name) = std::str::from_utf8(raw) else {
                    return Ok(());
                };
                let relative = if job.relative.is_empty() {
                    name.to_owned()
                } else {
                    format!("{}/{name}", job.relative)
                };
                if names::local_only(&relative) {
                    return Ok(());
                }
                let path = job.path.join(name);
                let (entry, meta) = match handle
                    .entry_meta(name)
                    .with_context(|| format!("cannot read {}", path.display()))
                {
                    Ok(found) => found,
                    Err(error) => {
                        visit_err = Some(error);
                        return Ok(());
                    }
                };
                if names::is_dotgit(name) {
                    if matches!(entry, place::Entry::Dir) {
                        jobs.push(PlainJob {
                            relative: relative.clone(),
                            path,
                            open: Open::Child(Arc::clone(&handle), name.to_owned()),
                            ignores: Ignores::Below(Arc::clone(&ignores)),
                            git: Some(Arc::from(relative)),
                        });
                    }
                    return Ok(());
                }
                match entry {
                    place::Entry::Missing => {}
                    place::Entry::Dir => {
                        if skips::credential(&relative, true).is_some()
                            || skips::heavy(&job.path, name)
                            || ignored_by(&ignores, &path, true)
                        {
                            return Ok(());
                        }
                        if !self.head_only && self.skip.contains(&relative) {
                            self.emit(PlainEvent::Skipped(relative), batch, tx);
                            return Ok(());
                        }
                        let in_harness = harness(&relative);
                        if self.head_only
                            && (in_harness || !relative.contains('/'))
                            && holdable(&relative)
                        {
                            self.emit(PlainEvent::HeadDir(relative.clone()), batch, tx);
                        }
                        if !self.head_only || in_harness {
                            jobs.push(PlainJob {
                                relative,
                                path,
                                open: Open::Child(Arc::clone(&handle), name.to_owned()),
                                ignores: Ignores::Below(Arc::clone(&ignores)),
                                git: None,
                            });
                        }
                    }
                    other => {
                        if ignored_by(&ignores, &path, false)
                            && skips::secret_at(self.top, &relative)
                                .or_else(|| skips::credential(&relative, false))
                                .is_none()
                        {
                            return Ok(());
                        }
                        if let Err(error) =
                            self.emit_entry(&relative, &path, &handle, name, other, meta, batch, tx)
                        {
                            visit_err = Some(error);
                        }
                    }
                }
                Ok(())
            })
            .with_context(|| format!("cannot list {}", job.path.display()))?;
        if let Some(error) = visit_err {
            return Err(error);
        }
        Ok(jobs)
    }

    fn list_git(
        &self,
        path: &Path,
        git: &Arc<str>,
        handle: place::Dir,
        batch: &mut Vec<PlainEvent>,
        tx: &SyncSender<Vec<PlainEvent>>,
    ) -> anyhow::Result<Vec<PlainJob>> {
        let handle = Arc::new(handle);
        let mut jobs = Vec::new();
        let mut visit_err: Option<anyhow::Error> = None;
        handle
            .for_each_name(|raw| {
                if self.stop.load(Ordering::Relaxed) || visit_err.is_some() {
                    return Ok(());
                }
                let Ok(name) = std::str::from_utf8(raw) else {
                    return Ok(());
                };
                let child_path = path.join(name);
                let Some(relative) = child_path.strip_prefix(self.top).ok().and_then(Path::to_str)
                else {
                    return Ok(());
                };
                let Some(inside) =
                    relative.strip_prefix(&**git).and_then(|rest| rest.strip_prefix('/'))
                else {
                    return Ok(());
                };
                let (entry, meta) = match handle
                    .entry_meta(name)
                    .with_context(|| format!("cannot read {}", child_path.display()))
                {
                    Ok(found) => found,
                    Err(error) => {
                        visit_err = Some(error);
                        return Ok(());
                    }
                };
                match entry {
                    place::Entry::Missing => {}
                    place::Entry::Dir if git_state_path(inside) => {
                        jobs.push(PlainJob {
                            relative: relative.to_owned(),
                            path: child_path,
                            open: Open::Child(Arc::clone(&handle), name.to_owned()),
                            ignores: Ignores::These(Arc::new(Vec::new())),
                            git: Some(Arc::clone(git)),
                        });
                    }
                    place::Entry::Dir => {}
                    other => match git_pick(inside, &child_path, &handle, name, &other) {
                        Ok(GitPick::Leave) => {}
                        Ok(GitPick::Bytes(bytes)) => {
                            self.emit(
                                PlainEvent::MadeFile { relative: relative.to_owned(), bytes },
                                batch,
                                tx,
                            );
                        }
                        Ok(GitPick::AsIs) => {
                            if inside == "HEAD" {
                                let repo = if &**git == ".git" {
                                    Some("")
                                } else {
                                    git.strip_suffix("/.git")
                                };
                                if let Some(repo) = repo {
                                    self.emit(PlainEvent::NestedRepo(repo.to_owned()), batch, tx);
                                }
                            }
                            if let Err(error) = self.emit_as_is(
                                relative,
                                &child_path,
                                &handle,
                                name,
                                other,
                                meta,
                                batch,
                                tx,
                            ) {
                                visit_err = Some(error);
                            }
                        }
                        Err(error) => visit_err = Some(error),
                    },
                }
                Ok(())
            })
            .with_context(|| format!("cannot list {}", path.display()))?;
        if let Some(error) = visit_err {
            return Err(error);
        }
        Ok(jobs)
    }

    #[allow(
        clippy::too_many_arguments,
        reason = "forwards directory entry metadata without extra struct"
    )]
    fn emit_entry(
        &self,
        relative: &str,
        path: &Path,
        dir: &place::Dir,
        name: &str,
        entry: place::Entry,
        meta: Option<place::Meta>,
        batch: &mut Vec<PlainEvent>,
        tx: &SyncSender<Vec<PlainEvent>>,
    ) -> anyhow::Result<()> {
        if skips::secret_at(self.top, relative)
            .or_else(|| skips::credential(relative, false))
            .is_some()
        {
            return Ok(());
        }
        self.emit_as_is(relative, path, dir, name, entry, meta, batch, tx)
    }

    #[allow(
        clippy::too_many_arguments,
        reason = "forwards directory entry metadata without extra struct"
    )]
    fn emit_as_is(
        &self,
        relative: &str,
        path: &Path,
        dir: &place::Dir,
        name: &str,
        entry: place::Entry,
        meta: Option<place::Meta>,
        batch: &mut Vec<PlainEvent>,
        tx: &SyncSender<Vec<PlainEvent>>,
    ) -> anyhow::Result<()> {
        match entry {
            place::Entry::File { mode } if holdable(relative) => {
                if let Some(meta) = meta {
                    self.emit(
                        PlainEvent::Record(StagedRecord {
                            nul_key: StagedRecord::key_bytes(relative),
                            priority: PRIO_REAL,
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
                        }),
                        batch,
                        tx,
                    );
                }
            }
            place::Entry::Link => {
                let mtime_ns = meta.map_or(0, |m| m.mtime_ns);
                if let Some(Ok(kept)) = link_at(self.top, relative, path, dir, name)? {
                    self.emit(
                        PlainEvent::Record(StagedRecord {
                            nul_key: StagedRecord::key_bytes(relative),
                            priority: PRIO_REAL,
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
                        }),
                        batch,
                        tx,
                    );
                }
            }
            _ => {}
        }
        Ok(())
    }
}

/// Streams tracked files kept on the Mac (`project_kept`) for every nested repository without
/// consulting an in-memory `LocalSet`: `why_kept` filters out 99.99% of tracked paths up front,
/// and K-way merge precedence drops any kept record whose path was already listed as a real file.
/// Runs `git ls-files` across a bounded worker pool so directories holding many nested checkouts
/// do not serialize dozens of git subprocesses on one thread.
fn stream_tracked_kept(
    folder: &Path,
    repos: &[String],
    sorter: &mut RunSorter,
) -> anyhow::Result<()> {
    if repos.is_empty() {
        return Ok(());
    }
    let threads = std::thread::available_parallelism()
        .map_or(4, std::num::NonZero::get)
        .clamp(1, MOST_THREADS)
        .min(repos.len());
    let next_idx = std::sync::atomic::AtomicUsize::new(0);
    let stop = AtomicBool::new(false);
    let (tx, rx) = sync_channel::<Vec<StagedRecord>>(CHANNEL_DEPTH);
    let mut collector_error: Option<anyhow::Error> = None;

    std::thread::scope(|scope| {
        for _ in 0..threads {
            let tx = tx.clone();
            let next_ref = &next_idx;
            let stop_ref = &stop;
            scope.spawn(move || {
                let mut dirs = HashSet::new();
                let mut batch = Vec::with_capacity(BATCH_CAP);
                while !stop_ref.load(Ordering::Relaxed) {
                    let idx = next_ref.fetch_add(1, Ordering::Relaxed);
                    let Some(repo) = repos.get(idx) else {
                        break;
                    };
                    let repo_path =
                        if repo.is_empty() { folder.to_path_buf() } else { folder.join(repo) };
                    // `--cached` arrives in index order, an unmerged path once per stage:
                    // list it once.
                    let mut last: Option<Vec<u8>> = None;
                    let _ = git_listing(&repo_path, &["ls-files", "-z", "--cached"], &mut |raw| {
                        if stop_ref.load(Ordering::Relaxed) {
                            return Ok(());
                        }
                        if last.as_deref() == Some(raw.as_slice()) {
                            return Ok(());
                        }
                        last = Some(raw.clone());
                        let Ok(name) = std::str::from_utf8(&raw) else {
                            return Ok(());
                        };
                        if name.is_empty() || !local::below(name) {
                            return Ok(());
                        }
                        let path = if repo.is_empty() {
                            name.to_owned()
                        } else {
                            format!("{repo}/{name}")
                        };
                        if !holdable(&path) {
                            return Ok(());
                        }
                        let Some(why) = why_kept(folder, &path) else {
                            return Ok(());
                        };
                        let Some(item) = stat_beneath(folder, &path, &mut dirs) else {
                            return Ok(());
                        };
                        batch.push(StagedRecord {
                            nul_key: StagedRecord::key_bytes(&item.path),
                            priority: PRIO_KEPT,
                            rec_kind: REC_KEPT_FILE,
                            origin_kind: ORIGIN_NONE,
                            has_id: false,
                            mode: item.mode,
                            size: item.size,
                            mtime_ns: item.mtime_ns,
                            dev: 0,
                            ino: 0,
                            aux_a: 0,
                            aux_b: 0,
                            text_a: why.text().as_bytes().to_vec(),
                            text_b: Vec::new(),
                        });
                        if batch.len() >= BATCH_CAP {
                            let full = std::mem::replace(&mut batch, Vec::with_capacity(BATCH_CAP));
                            if tx.send(full).is_err() {
                                stop_ref.store(true, Ordering::Relaxed);
                            }
                        }
                        Ok(())
                    });
                }
                if !batch.is_empty() {
                    let _ = tx.send(batch);
                }
            });
        }
        drop(tx);
        for batch in rx {
            for rec in batch {
                if let Err(err) = sorter.push(rec) {
                    stop.store(true, Ordering::Relaxed);
                    collector_error.get_or_insert(err);
                    break;
                }
            }
            if collector_error.is_some() {
                break;
            }
        }
    });

    if let Some(err) = collector_error {
        return Err(err);
    }
    Ok(())
}
