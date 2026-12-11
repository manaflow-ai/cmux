//! Part of `Hub`; see `hub/mod.rs`. What a chat's background-task folder (`bg_tasks.rs`) holds,
//! read once and kept: its generation, its task records, each task's output segments, and the
//! list view of each ended task.
//!
//! Why: Leo's NIGHTLY daemon ran at 144% of a core (cmux NEXT 4533834483401, 2026-11-23) with
//! `Hub::bg_list_as` → `bg_records` / `bg_view` → `bg_run::read_output` → `segments` on its busiest
//! worker. One coordinator chat had run 5,646 tasks (22,533 files in one folder). Every list read
//! every record, and every task's view listed the whole folder again to find its segments: about
//! 127 million directory entries per list. Every idle look (`sessions_at_work`, `in_use`) also
//! read every record of every chat's folder, ended tasks included. Leo: "Root-fix anything slow,
//! stalling, uncached, growing".
//!
//! A folder changes only by entries that come and go: a record is replaced whole by a rename
//! (`bg_run::write_record`), a segment is made or removed whole, the generation is renamed in.
//! Each changes the folder's modify time; an append to a segment or a lock taken does not, and a
//! view reads those live. So a look whose folder has the same device, inode and modify time as
//! the last reuses it whole: one `stat` per chat. Otherwise the folder is listed once, and a
//! record ended by the last look (an ended task's record is never written again) is kept by its
//! file's inode, which the listing gives without a `stat`; every other record is read again.
//! A folder changed within [`racy_for`] of its look may change again within the same modify-time
//! tick, so that look is not reused (git's racy-index rule).
//!
//! Leo: "don't restart it, but find out why it's hot and fix that by PR". The daemon was hot again
//! minutes after a restart: a steady cost, not a leak. A busy chat's folder (tens of thousands of
//! entries) changes every few seconds, and the racy window was a flat second: for most of every
//! second the folder read as racy, so every look listed it whole, and each row build of that chat
//! (`Hub::row_inputs`, from every delivery, summary and list) is a look, from many workers at
//! once. Two bounds, so a folder costs about one listing per change, however many look:
//! - the racy window is the modify time's own grain: [`RACY_FINE`] where the file system keeps
//!   sub-second times, the whole [`RACY`] where it keeps seconds (a modify time of 0 ns);
//! - one look lists a folder at a time ([`Slot`]); a look that waited takes the listing of a
//!   look that began after it came (that one saw every change made before), else lists itself.
//!
//! A running task's liveness (its runner's lock, `bg_tasks::bg_gone`) is kept on its record's
//! look too ([`BgTask::gone`]): every count and list of every chat opened and probed each running
//! task's lock, about 1,000 lock probes a second on Leo's dev Mac (cmux#62401: `bg_gone` ->
//! `liveness_of` 541 of 8,879 on-CPU samples, 492 opening files). A runner takes its lock before
//! it writes its first record and holds it for its whole life, and a task id is never started
//! again, so a lock found free stays free: kept for good. A lock found held is looked at again
//! after [`LIVE_FOR`]. A runner that ends well rewrites its record, which a look reads afresh;
//! only a runner that died without a word is seen by its lock, at most [`LIVE_FOR`] late.

use super::*;
use crate::bg_run::{self, Record};
use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::OnceLock;

/// A modify time this close to a look may hide a later change in the same tick: such a look is
/// listed again next time. For a file system that keeps whole seconds.
#[cfg_attr(not(unix), allow(dead_code))]
const RACY: std::time::Duration = std::time::Duration::from_secs(1);

/// [`RACY`] for a file system that keeps sub-second modify times (APFS: nanoseconds; Linux: the
/// kernel's coarse clock, a tick of at most 10 ms).
#[cfg_attr(not(unix), allow(dead_code))]
const RACY_FINE: std::time::Duration = std::time::Duration::from_millis(50);

/// The racy window of a folder's modify time: whole seconds (no nanoseconds) mean a coarse clock.
#[cfg(unix)]
fn racy_for(meta: &std::fs::Metadata) -> std::time::Duration {
    use std::os::unix::fs::MetadataExt;
    if meta.mtime_nsec() == 0 { RACY } else { RACY_FINE }
}

/// How long a running task's held lock is taken as held before it is probed again.
pub(super) const LIVE_FOR: std::time::Duration = std::time::Duration::from_secs(1);

/// How old a look an idle count (`Hub::bg_running_count`: `in_use`, `sessions_at_work`, a chat's
/// view) may take as current. A folder that is busy never reaches a settled modify time (a task
/// ends, a segment rolls, a wait starts every few seconds across 25 helper chats), so each of
/// its looks listed it whole again: 31,000 entries for the busiest chat on Leo's Mac, on every
/// idle look of every chat (acpmux at 87% of a core, 2026-12-02). A count that is this late sees
/// a task end or start this much later; a list or an output read never takes it.
pub(super) const IDLE_FRESH: std::time::Duration = std::time::Duration::from_millis(750);

/// One task's record as the folder's last look found it.
pub(super) struct BgTask {
    /// The record file's inode (0 where the platform gives none: always read again).
    ino: u64,
    pub(super) record: Record,
    /// Its list view (`bg_view` with [`LIST_TAIL`](super::bg_tasks)), made once the task ended.
    view: OnceLock<Value>,
    /// Its runner's lock was found free: the runner is gone for good.
    gone: std::sync::atomic::AtomicBool,
    /// When its runner's lock was last found held.
    held_at: StdMutex<Option<std::time::Instant>>,
}

impl BgTask {
    fn new(ino: u64, record: Record) -> Self {
        Self {
            ino,
            record,
            view: OnceLock::new(),
            gone: std::sync::atomic::AtomicBool::new(false),
            held_at: StdMutex::new(None),
        }
    }

    /// Whether the task's runner is surely gone (`bg_tasks::bg_gone`), probing its lock at most
    /// once per [`LIVE_FOR`] while it is held and never again once it is free.
    pub(super) fn gone(&self, dir: &Path) -> bool {
        use std::sync::atomic::Ordering;
        if self.gone.load(Ordering::Relaxed) {
            return true;
        }
        let mut held_at = self.held_at.lock().unwrap_or_else(|e| e.into_inner());
        if held_at.is_some_and(|at| at.elapsed() < LIVE_FOR) {
            return false;
        }
        let gone = super::bg_tasks::bg_gone(dir, &self.record.id);
        if gone {
            self.gone.store(true, Ordering::Relaxed);
        } else {
            *held_at = Some(std::time::Instant::now());
        }
        gone
    }
}

/// A chat's task folder at one look.
#[derive(Default)]
pub(super) struct BgFolder {
    /// The folder's device, inode and modify time (ns), when the look may be reused.
    stamp: Option<(u64, u64, i128)>,
    /// The tasks of the folder's generation, oldest first.
    pub(super) tasks: Vec<Arc<BgTask>>,
    /// Every record the look read, by id, of any generation: the next look keeps the ended ones.
    by_id: HashMap<String, Arc<BgTask>>,
    /// Each task's output segment starts, oldest first.
    segments: HashMap<String, Vec<u64>>,
    /// When the look was made (none for an empty folder that was never listed).
    looked: Option<std::time::Instant>,
}

impl BgFolder {
    /// The task's segment starts at this look (none: it had none).
    pub(super) fn segments(&self, id: &str) -> Option<&[u64]> {
        Some(self.segments.get(id).map_or(&[][..], Vec::as_slice))
    }

    /// The task's list view: kept once it ended (its record and output never change again),
    /// made afresh while it runs or was lost.
    pub(super) fn view(&self, dir: &Path, task: &BgTask, tail: u64) -> Value {
        let make = || {
            super::bg_tasks::bg_view_with(
                dir,
                &task.record,
                tail,
                self.segments(&task.record.id),
                || task.gone(dir),
            )
        };
        if task.record.ended_at.is_none() || tail != super::bg_tasks::LIST_TAIL {
            return make();
        }
        task.view.get_or_init(make).clone()
    }
}

#[cfg(unix)]
fn stamp_of(meta: &std::fs::Metadata) -> (u64, u64, i128) {
    use std::os::unix::fs::MetadataExt;
    (
        meta.dev(),
        meta.ino(),
        i128::from(meta.mtime()) * 1_000_000_000 + i128::from(meta.mtime_nsec()),
    )
}

#[cfg(unix)]
fn entry_ino(entry: &std::fs::DirEntry) -> u64 {
    std::os::unix::fs::DirEntryExt::ino(entry)
}

#[cfg(not(unix))]
fn entry_ino(_: &std::fs::DirEntry) -> u64 {
    0
}

/// Tests: the directory entries every listing read, all folders together (`bg_folder_bench.rs`).
#[cfg(test)]
static LISTED: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);

/// Tests: the directory entries listed so far, all folders together.
#[cfg(test)]
pub(super) fn listed_total() -> u64 {
    LISTED.load(std::sync::atomic::Ordering::Relaxed)
}

/// Lists `dir` once, keeping what `prev` read of records that had ended.
fn scan(dir: &Path, prev: Option<&BgFolder>) -> BgFolder {
    let looked = std::time::SystemTime::now();
    #[cfg(unix)]
    let stamp = std::fs::metadata(dir).ok().and_then(|meta| {
        let fresh = meta.modified().ok().and_then(|m| looked.duration_since(m).ok());
        fresh.is_some_and(|age| age >= racy_for(&meta)).then(|| stamp_of(&meta))
    });
    #[cfg(not(unix))]
    let stamp = {
        let _ = looked;
        None
    };
    let Ok(generation) = super::bg_tasks::bg_generation(dir, false) else {
        return BgFolder { stamp, looked: Some(std::time::Instant::now()), ..BgFolder::default() };
    };
    let mut folder =
        BgFolder { stamp, looked: Some(std::time::Instant::now()), ..BgFolder::default() };
    for entry in std::fs::read_dir(dir).into_iter().flatten().flatten() {
        #[cfg(test)]
        LISTED.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
        let Ok(name) = entry.file_name().into_string() else { continue };
        if let Some(id) = name.strip_suffix(".json") {
            let ino = entry_ino(&entry);
            let kept = prev
                .and_then(|p| p.by_id.get(id))
                .filter(|t| ino != 0 && t.ino == ino && t.record.ended_at.is_some());
            let task = match kept {
                Some(task) => task.clone(),
                None => match bg_run::read_record(dir, id) {
                    Some(record) => Arc::new(BgTask::new(ino, record)),
                    None => continue,
                },
            };
            folder.by_id.insert(id.to_owned(), task);
        } else if let Some((id, start)) = name.split_once(".out.")
            && let Ok(start) = start.parse::<u64>()
        {
            folder.segments.entry(id.to_owned()).or_default().push(start);
        }
    }
    for starts in folder.segments.values_mut() {
        starts.sort_unstable();
    }
    folder.tasks =
        folder.by_id.values().filter(|t| t.record.generation == generation).cloned().collect();
    folder.tasks.sort_by_key(|t| t.record.started_at);
    folder
}

/// One chat folder's looks.
#[derive(Default)]
struct Slot {
    /// Held while a look lists the folder: the looks that came meanwhile wait for it.
    listing: StdMutex<()>,
    /// The last listing, with its number ([`BgFolders::listings`] once it began).
    last: StdMutex<Option<(u64, Arc<BgFolder>)>>,
}

impl Slot {
    fn last(&self) -> Option<(u64, Arc<BgFolder>)> {
        self.last.lock().unwrap_or_else(|e| e.into_inner()).clone()
    }
}

/// The chat folders' last looks, by path.
#[derive(Default)]
pub(crate) struct BgFolders {
    slots: StdMutex<HashMap<PathBuf, Arc<Slot>>>,
    /// Listings begun, every folder together: a listing numbered past what a look read when it
    /// came began after it.
    listings: std::sync::atomic::AtomicU64,
}

impl BgFolders {
    /// `dir` now: its last look when the folder has not changed since, else a new one. A folder
    /// that is gone (never made, purged) is empty and forgotten.
    /// [`Self::look`], except a look made within `max_age` stands, with no `stat` either.
    pub(super) fn look_within(&self, dir: &Path, max_age: std::time::Duration) -> Arc<BgFolder> {
        let prev = self.0.lock().unwrap_or_else(|e| e.into_inner()).get(dir).cloned();
        match prev {
            Some(prev) if prev.looked.is_some_and(|at| at.elapsed() < max_age) => prev,
            _ => self.look(dir),
        }
    }

    pub(super) fn look(&self, dir: &Path) -> Arc<BgFolder> {
        use std::sync::atomic::Ordering::SeqCst;
        let came = self.listings.load(SeqCst);
        let Ok(meta) = std::fs::metadata(dir) else {
            self.slots.lock().unwrap_or_else(|e| e.into_inner()).remove(dir);
            return Arc::default();
        };
        let slot = {
            let mut slots = self.slots.lock().unwrap_or_else(|e| e.into_inner());
            slots.entry(dir.to_owned()).or_default().clone()
        };
        #[cfg(unix)]
        let unchanged = |folder: &BgFolder| folder.stamp == Some(stamp_of(&meta));
        #[cfg(not(unix))]
        let unchanged = |_: &BgFolder| {
            let _ = &meta;
            false
        };
        if let Some((_, prev)) = slot.last()
            && unchanged(&prev)
        {
            return prev;
        }
        let _listing = slot.listing.lock().unwrap_or_else(|e| e.into_inner());
        let prev = slot.last();
        if let Some((number, folder)) = &prev
            && (*number > came || unchanged(folder))
        {
            return folder.clone();
        }
        let number = self.listings.fetch_add(1, SeqCst) + 1;
        let folder = Arc::new(scan(dir, prev.as_ref().map(|(_, f)| f.as_ref())));
        *slot.last.lock().unwrap_or_else(|e| e.into_inner()) = Some((number, folder.clone()));
        folder
    }
}

#[cfg(all(test, acpmux_tests_hub, unix))]
mod tests {
    use super::*;

    fn record(id: &str, generation: &str, ended: bool) -> Record {
        Record {
            id: id.into(),
            generation: generation.into(),
            started_at: id.len() as u64,
            ended_at: ended.then_some(1),
            ..Record::default()
        }
    }

    fn folder() -> (tempfile::TempDir, PathBuf) {
        let root = tempfile::tempdir().unwrap();
        let dir = root.path().join("chat");
        std::fs::create_dir(&dir).unwrap();
        std::fs::write(dir.join(".generation"), "g1").unwrap();
        (root, dir)
    }

    /// Ages the folder's modify time past [`RACY`], as a folder nobody wrote to for a while.
    fn settle(dir: &Path) {
        let old = std::time::SystemTime::now() - std::time::Duration::from_secs(10);
        std::fs::File::open(dir).unwrap().set_modified(old).unwrap();
    }

    #[test]
    fn an_unchanged_folder_is_not_listed_again_and_a_changed_one_is() {
        let (_root, dir) = folder();
        bg_run::write_record(&dir, &record("a", "g1", true)).unwrap();
        settle(&dir);
        let folders = BgFolders::default();
        let first = folders.look(&dir);
        assert_eq!(first.tasks.len(), 1);
        assert!(Arc::ptr_eq(&first, &folders.look(&dir)), "an unchanged folder was listed again");
        bg_run::write_record(&dir, &record("bb", "g1", false)).unwrap();
        let second = folders.look(&dir);
        assert_eq!(
            second.tasks.iter().map(|t| t.record.id.as_str()).collect::<Vec<_>>(),
            ["a", "bb"]
        );
        assert!(Arc::ptr_eq(&first.tasks[0], &second.tasks[0]), "an ended record was read again");
    }

    #[test]
    fn a_running_record_rewritten_is_read_again_and_other_generations_stay_out() {
        let (_root, dir) = folder();
        bg_run::write_record(&dir, &record("a", "g1", false)).unwrap();
        bg_run::write_record(&dir, &record("old", "g0", true)).unwrap();
        let folders = BgFolders::default();
        assert_eq!(folders.look(&dir).tasks.len(), 1);
        bg_run::write_record(&dir, &record("a", "g1", true)).unwrap();
        let now = folders.look(&dir);
        assert!(now.tasks[0].record.ended_at.is_some(), "a rewritten record was not read again");
    }

    #[test]
    fn a_change_inside_the_racy_window_is_seen_even_with_the_same_modify_time() {
        let (_root, dir) = folder();
        bg_run::write_record(&dir, &record("a", "g1", false)).unwrap();
        // A modify time no look is past yet, however slow the machine: racy at any grain.
        let mtime = std::time::SystemTime::now() + std::time::Duration::from_secs(5);
        std::fs::File::open(&dir).unwrap().set_modified(mtime).unwrap();
        let folders = BgFolders::default();
        let first = folders.look(&dir);
        bg_run::write_record(&dir, &record("a", "g1", true)).unwrap();
        // The same tick: the folder's modify time put back to what the first look saw.
        std::fs::File::open(&dir).unwrap().set_modified(mtime).unwrap();
        let second = folders.look(&dir);
        assert!(!Arc::ptr_eq(&first, &second));
        assert!(second.tasks[0].record.ended_at.is_some());
    }

    #[test]
    fn segments_come_from_the_one_listing_and_a_gone_folder_is_forgotten() {
        let (_root, dir) = folder();
        bg_run::write_record(&dir, &record("a", "g1", true)).unwrap();
        for start in [20, 10] {
            std::fs::write(dir.join(format!("a.out.{start}")), b"x").unwrap();
        }
        let folders = BgFolders::default();
        assert_eq!(folders.look(&dir).segments("a"), Some(&[10, 20][..]));
        std::fs::remove_dir_all(&dir).unwrap();
        assert!(folders.look(&dir).tasks.is_empty());
        assert!(folders.slots.lock().unwrap().is_empty());
    }

    #[test]
    fn the_racy_window_is_the_modify_times_grain() {
        let (_root, dir) = folder();
        let at = |nanos: u32| {
            let t = std::time::UNIX_EPOCH + std::time::Duration::new(1_700_000_000, nanos);
            std::fs::File::open(&dir).unwrap().set_modified(t).unwrap();
            racy_for(&std::fs::metadata(&dir).unwrap())
        };
        assert_eq!(at(0), RACY, "whole seconds read as a coarse clock");
        assert_eq!(at(123_456_789), RACY_FINE);
    }

    /// Many looks at once at a changed folder list it about once, not once each.
    #[test]
    fn looks_at_once_share_one_listing() {
        use std::sync::atomic::Ordering::SeqCst;
        let (_root, dir) = folder();
        for n in 0..200 {
            bg_run::write_record(&dir, &record(&format!("t{n:03}"), "g1", true)).unwrap();
        }
        settle(&dir);
        let folders = BgFolders::default();
        folders.look(&dir);
        for round in 0..3 {
            bg_run::write_record(&dir, &record(&format!("new{round}"), "g1", true)).unwrap();
            settle(&dir);
            let before = folders.listings.load(SeqCst);
            let barrier = std::sync::Barrier::new(16);
            std::thread::scope(|scope| {
                for _ in 0..16 {
                    scope.spawn(|| {
                        barrier.wait();
                        assert_eq!(folders.look(&dir).tasks.len(), 201 + round);
                    });
                }
            });
            let listed = folders.listings.load(SeqCst) - before;
            assert!(listed <= 2, "16 looks at one change listed the folder {listed} times");
        }
    }

    #[test]
    fn a_free_lock_is_kept_for_good_and_a_held_one_for_live_for() {
        use cmux_file_lock::{FileLock, Kind};
        let (_root, dir) = folder();
        bg_run::write_record(&dir, &record("a", "g1", false)).unwrap();
        let file = std::fs::File::create(bg_run::lock_path(&dir, "a")).unwrap();
        let lock = FileLock::take(file, Kind::Exclusive).unwrap();
        let folders = BgFolders::default();
        let look = folders.look(&dir);
        let task = &look.tasks[0];
        assert!(!task.gone(&dir));
        drop(lock);
        assert!(!task.gone(&dir), "a held lock was probed again within LIVE_FOR");
        // Past LIVE_FOR.
        *task.held_at.lock().unwrap() = Some(std::time::Instant::now() - LIVE_FOR);
        assert!(task.gone(&dir), "a free lock was not seen past LIVE_FOR");
        let again = std::fs::File::open(bg_run::lock_path(&dir, "a")).unwrap();
        let _again = FileLock::take(again, Kind::Exclusive).unwrap();
        assert!(task.gone(&dir), "a lock once free was probed again");
    }
}
