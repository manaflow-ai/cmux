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
//! A folder changed within [`RACY`] of its look may change again within the same modify-time
//! tick, so that look is not reused (git's racy-index rule).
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
/// listed again next time. This is the tick of a file system whose modify times have no
/// sub-second part.
const RACY: std::time::Duration = std::time::Duration::from_secs(1);

/// [`RACY`] for a file system that keeps sub-second modify times (APFS stamps the nanosecond,
/// ext4 the kernel's coarse clock, a few milliseconds at most). Why: with a 1 s window a
/// coordinator's folder that gets a task every few seconds was racy a third of the time, and a
/// racy folder is listed on every look (see `BgFolders::look`).
const RACY_FINE: std::time::Duration = std::time::Duration::from_millis(50);

/// How long a running task's held lock is taken as held before it is probed again.
pub(super) const LIVE_FOR: std::time::Duration = std::time::Duration::from_secs(1);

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
    /// When the listing began (none: an empty look of no listing). A look that asked before it
    /// may take it (`BgFolders::look`).
    began: Option<std::time::Instant>,
    /// The tasks of the folder's generation, oldest first.
    pub(super) tasks: Vec<Arc<BgTask>>,
    /// Every record the look read, by id, of any generation: the next look keeps the ended ones.
    by_id: HashMap<String, Arc<BgTask>>,
    /// Each task's output segment starts, oldest first.
    segments: HashMap<String, Vec<u64>>,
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

/// Tests: how many times a folder was listed.
#[cfg(test)]
pub(super) static SCANS: std::sync::atomic::AtomicUsize = std::sync::atomic::AtomicUsize::new(0);

/// Lists `dir` once, keeping what `prev` read of records that had ended.
fn scan(dir: &Path, prev: Option<&BgFolder>) -> BgFolder {
    #[cfg(test)]
    SCANS.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
    let began = Some(std::time::Instant::now());
    let looked = std::time::SystemTime::now();
    #[cfg(unix)]
    let stamp = std::fs::metadata(dir).ok().and_then(|meta| {
        use std::os::unix::fs::MetadataExt;
        let fresh = meta.modified().ok().and_then(|m| looked.duration_since(m).ok());
        let racy = if meta.mtime_nsec() == 0 { RACY } else { RACY_FINE };
        fresh.is_some_and(|age| age >= racy).then(|| stamp_of(&meta))
    });
    #[cfg(not(unix))]
    let stamp = {
        let _ = looked;
        None
    };
    let Ok(generation) = super::bg_tasks::bg_generation(dir, false) else {
        return BgFolder { stamp, began, ..BgFolder::default() };
    };
    let mut folder = BgFolder { stamp, began, ..BgFolder::default() };
    for entry in std::fs::read_dir(dir).into_iter().flatten().flatten() {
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

/// One chat folder's last look, and the lock its listing holds.
#[derive(Default)]
pub(crate) struct BgSlot {
    /// Held while the folder is listed: one listing of a folder at a time.
    listing: StdMutex<()>,
    last: StdMutex<Option<Arc<BgFolder>>>,
}

impl BgSlot {
    fn last(&self) -> Option<Arc<BgFolder>> {
        self.last.lock().unwrap_or_else(|e| e.into_inner()).clone()
    }
}

/// Whether `look` is of the folder as `meta` finds it now.
#[cfg(unix)]
fn unchanged(look: &BgFolder, meta: &std::fs::Metadata) -> bool {
    look.stamp == Some(stamp_of(meta))
}

#[cfg(not(unix))]
fn unchanged(_: &BgFolder, _: &std::fs::Metadata) -> bool {
    false
}

/// The chat folders' last looks, by path.
#[derive(Default)]
pub(crate) struct BgFolders(StdMutex<HashMap<PathBuf, Arc<BgSlot>>>);

impl BgFolders {
    /// `dir` now: its last look when the folder has not changed since, else a new one. A folder
    /// that is gone (never made, purged) is empty and forgotten.
    ///
    /// A changed folder is listed by one look at a time, and a look that waited on another's
    /// listing takes it when that listing began after this look asked: it saw every change made
    /// before then. Why: Leo's NIGHTLY daemon ran at 130-180% of a core (2026-11-28, 706 sessions)
    /// with `summary_with_tools` -> `row_inputs` -> `bg_records` -> `ReadDir` on most of its
    /// busy samples (5,271 of 15,635): every row of every list looked at three coordinator
    /// folders of 10,000-29,000 entries, each look of a racy folder listed it whole, and many
    /// workers listed the same folder at once.
    pub(super) fn look(&self, dir: &Path) -> Arc<BgFolder> {
        let asked = std::time::Instant::now();
        let slot = self.0.lock().unwrap_or_else(|e| e.into_inner()).get(dir).cloned();
        let meta = match std::fs::metadata(dir) {
            Ok(meta) => meta,
            Err(_) => {
                if slot.is_some() {
                    self.0.lock().unwrap_or_else(|e| e.into_inner()).remove(dir);
                }
                return Arc::default();
            }
        };
        if let Some(prev) = slot.as_ref().and_then(|slot| slot.last())
            && unchanged(&prev, &meta)
        {
            return prev;
        }
        let slot = slot.unwrap_or_else(|| {
            self.0
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .entry(dir.to_owned())
                .or_default()
                .clone()
        });
        let _listing = slot.listing.lock().unwrap_or_else(|e| e.into_inner());
        let prev = slot.last();
        if let Some(prev) = &prev
            && prev.began.is_some_and(|began| began >= asked)
        {
            return prev.clone();
        }
        // The listing waited on may have left a look of the folder as it is now.
        if let Some(prev) = &prev
            && std::fs::metadata(dir).is_ok_and(|meta| unchanged(prev, &meta))
        {
            return prev.clone();
        }
        let folder = Arc::new(scan(dir, prev.as_deref()));
        *slot.last.lock().unwrap_or_else(|e| e.into_inner()) = Some(folder.clone());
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
        // A file system of whole-second modify times, changed this second (not its last moment).
        let since_epoch = || std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH);
        if since_epoch().unwrap().subsec_millis() > 900 {
            std::thread::sleep(std::time::Duration::from_millis(150));
        }
        let now = since_epoch().unwrap();
        let tick = std::time::UNIX_EPOCH + std::time::Duration::from_secs(now.as_secs());
        std::fs::File::open(&dir).unwrap().set_modified(tick).unwrap();
        let folders = BgFolders::default();
        let first = folders.look(&dir);
        let mtime = std::fs::metadata(&dir).unwrap().modified().unwrap();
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
        assert!(folders.0.lock().unwrap().is_empty());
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

    #[test]
    fn a_fine_modify_time_past_racy_fine_is_reused() {
        let (_root, dir) = folder();
        bg_run::write_record(&dir, &record("a", "g1", true)).unwrap();
        let fine = |ago_ms: u64| {
            let at = std::time::SystemTime::now() - std::time::Duration::from_millis(ago_ms);
            // A sub-second part, as APFS and ext4 keep.
            let at = at - std::time::Duration::from_nanos(7);
            std::fs::File::open(&dir).unwrap().set_modified(at).unwrap();
        };
        fine(RACY_FINE.as_millis() as u64 * 4);
        let folders = BgFolders::default();
        let settled = folders.look(&dir);
        assert!(Arc::ptr_eq(&settled, &folders.look(&dir)), "a settled fine look was listed again");
    }

    #[test]
    fn a_look_that_waited_on_a_listing_begun_after_it_asked_takes_that_listing() {
        let (_root, dir) = folder();
        bg_run::write_record(&dir, &record("a", "g1", false)).unwrap();
        let folders = BgFolders::default();
        folders.look(&dir);
        let slot = folders.0.lock().unwrap().get(&dir).cloned().unwrap();
        // A racy last look (no stamp), so the waiter cannot take it without a listing.
        *slot.last.lock().unwrap() = Some(Arc::default());
        let listing = slot.listing.lock().unwrap();
        let (asked_tx, asked_rx) = std::sync::mpsc::channel();
        std::thread::scope(|s| {
            let waiter = s.spawn(|| {
                asked_tx.send(()).unwrap();
                folders.look(&dir)
            });
            asked_rx.recv().unwrap();
            std::thread::sleep(std::time::Duration::from_millis(20));
            // Another look's listing, begun after the waiter asked (and racy: no stamp).
            let theirs = Arc::new(BgFolder {
                began: Some(std::time::Instant::now()),
                ..BgFolder::default()
            });
            *slot.last.lock().unwrap() = Some(theirs.clone());
            drop(listing);
            let got = waiter.join().unwrap();
            assert!(Arc::ptr_eq(&got, &theirs), "the waiter listed the folder again");
        });
    }

    /// This process's user and system CPU, in seconds.
    fn cpu_seconds() -> f64 {
        let mut usage: libc::rusage = unsafe { std::mem::zeroed() };
        // SAFETY: getrusage writes one rusage into the struct it is given.
        assert_eq!(unsafe { libc::getrusage(libc::RUSAGE_SELF, &mut usage) }, 0);
        let secs = |t: libc::timeval| t.tv_sec as f64 + t.tv_usec as f64 / 1e6;
        secs(usage.ru_utime) + secs(usage.ru_stime)
    }

    /// Duress bench, by hand: `cargo test -p acpmux --release --lib
    /// hub::bg_folder::tests::duress -- --ignored --nocapture`. A coordinator chat's folder
    /// (7,000 ended tasks: a record, a segment and a lock each) gets a new task every 250 ms while
    /// 8 threads look at it every millisecond, as each session row of each list and idle pass does
    /// (`views::row_inputs`: `bg_running_count`, `bg_waits`, `idle_period`). Prints the looks, the
    /// listings they cost and the process CPU.
    #[test]
    #[ignore = "duress bench: run by hand with --ignored --nocapture"]
    fn duress_a_busy_folder_looked_at_by_many_rows() {
        use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
        const ENDED: usize = 7_000;
        const LOOKERS: usize = 8;
        let run_for = std::time::Duration::from_secs(5);
        let (_root, dir) = folder();
        for i in 0..ENDED {
            let id = format!("t{i:05}");
            bg_run::write_record(&dir, &record(&id, "g1", true)).unwrap();
            std::fs::write(dir.join(format!("{id}.out.0")), b"x").unwrap();
            std::fs::File::create(bg_run::lock_path(&dir, &id)).unwrap();
        }
        settle(&dir);
        let folders = BgFolders::default();
        folders.look(&dir);
        let stop = AtomicBool::new(false);
        let looks = AtomicUsize::new(0);
        let scans_before = SCANS.load(Ordering::Relaxed);
        let cpu_before = cpu_seconds();
        let started = std::time::Instant::now();
        std::thread::scope(|s| {
            s.spawn(|| {
                let mut n = 0;
                while !stop.load(Ordering::Relaxed) {
                    std::thread::sleep(std::time::Duration::from_millis(250));
                    bg_run::write_record(&dir, &record(&format!("new{n}"), "g1", false)).unwrap();
                    n += 1;
                }
            });
            for _ in 0..LOOKERS {
                s.spawn(|| {
                    while !stop.load(Ordering::Relaxed) {
                        std::hint::black_box(folders.look(&dir));
                        looks.fetch_add(1, Ordering::Relaxed);
                        std::thread::sleep(std::time::Duration::from_millis(1));
                    }
                });
            }
            std::thread::sleep(run_for);
            stop.store(true, Ordering::Relaxed);
        });
        let wall = started.elapsed().as_secs_f64();
        let cpu = cpu_seconds() - cpu_before;
        let looks = looks.load(Ordering::Relaxed);
        let scans = SCANS.load(Ordering::Relaxed) - scans_before;
        println!(
            "BG_FOLDER_DURESS looks={looks} scans={scans} wall_s={wall:.2} cpu_s={cpu:.2} \
             cpu_cores={:.2} scans_per_s={:.1} cpu_us_per_look={:.1}",
            cpu / wall,
            scans as f64 / wall,
            cpu * 1e6 / looks.max(1) as f64,
        );
    }
}
