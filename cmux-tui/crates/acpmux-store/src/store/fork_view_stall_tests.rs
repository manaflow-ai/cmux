//! Regression tests proving `ForkView` never holds its global `dropping` RwLock across
//! non-fork log reads or cold/cloud rehydration.

use super::*;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, mpsc};
use std::time::Duration;

fn meta(id: &str, history_from: Option<HistoryRef>) -> SessionMeta {
    let mut meta: SessionMeta = serde_json::from_value(serde_json::json!({
        "schema": META_SCHEMA, "id": id, "name": id, "harness": "fake", "cwd": "/tmp",
        "status": "idle", "createdAt": 1, "updatedAt": 1,
    }))
    .unwrap();
    meta.history_from = history_from;
    meta
}

fn record(seq: u64) -> EventRecord {
    EventRecord {
        seq,
        at: seq,
        dir: "in".into(),
        kind: "agent_message_chunk".into(),
        msg: serde_json::json!({"seq": seq}),
        host_seq: None,
    }
}

/// Inner store wrapper that can pause `events(target)` or `rehydrate(target)` on a channel so
/// tests can deterministically assert that unrelated writers/readers never stall behind it.
struct BlockingStore {
    inner: Box<dyn Store>,
    pause_events_id: Option<String>,
    events_gate: Mutex<Option<(mpsc::Sender<()>, mpsc::Receiver<()>)>>,
    pause_rehydrate_id: Option<String>,
    rehydrate_gate: Mutex<Option<(mpsc::Sender<()>, mpsc::Receiver<()>)>>,
    cold_flag: Arc<AtomicBool>,
}

impl BlockingStore {
    fn new(inner: Box<dyn Store>) -> Self {
        Self {
            inner,
            pause_events_id: None,
            events_gate: Mutex::new(None),
            pause_rehydrate_id: None,
            rehydrate_gate: Mutex::new(None),
            cold_flag: Arc::new(AtomicBool::new(false)),
        }
    }
}

impl StoreOps for BlockingStore {
    fn history_writer(&self, id: &str) -> Result<Option<Box<dyn HistoryWriter + '_>>> {
        self.inner.history_writer(id)
    }
    fn is_cold(&self, id: &str) -> bool {
        if self.pause_rehydrate_id.as_deref() == Some(id) {
            return self.cold_flag.load(Ordering::SeqCst);
        }
        self.inner.is_cold(id)
    }
    fn rehydrate(&self, id: &str) -> Result<bool> {
        if self.pause_rehydrate_id.as_deref() == Some(id) {
            if let Some((arrived, release)) = self.rehydrate_gate.lock().unwrap().take() {
                let _ = arrived.send(());
                let _ = release.recv_timeout(Duration::from_secs(10));
            }
            self.cold_flag.store(false, Ordering::SeqCst);
            return Ok(true);
        }
        self.inner.rehydrate(id)
    }
    fn stage_cold(&self, id: &str) -> Result<Option<StagedCold>> {
        self.inner.stage_cold(id)
    }
    fn commit_cold(&self, id: &str, staged: StagedCold) -> Result<bool> {
        self.inner.commit_cold(id, staged)
    }
    fn close_log(&self, id: &str) {
        self.inner.close_log(id)
    }
}

impl Store for BlockingStore {
    fn list(&self) -> Result<Vec<SessionMeta>> {
        self.inner.list()
    }
    fn load(&self, id: &str) -> Result<Option<SessionMeta>> {
        self.inner.load(id)
    }
    fn save(&self, meta: &SessionMeta) -> Result<()> {
        self.inner.save(meta)
    }
    fn append(&self, id: &str, record: &EventRecord) -> Result<()> {
        self.inner.append(id, record)
    }
    fn events(&self, id: &str, after: u64, limit: usize) -> Result<Vec<EventRecord>> {
        if self.pause_events_id.as_deref() == Some(id)
            && let Some((arrived, release)) = self.events_gate.lock().unwrap().take()
        {
            let _ = arrived.send(());
            let _ = release.recv_timeout(Duration::from_secs(10));
        }
        self.inner.events(id, after, limit)
    }
    fn delete(&self, id: &str) -> Result<()> {
        self.inner.delete(id)
    }
}

/// A slow foreground read of a non-fork chat (e.g. a huge scan or cloud archive fetch) must not
/// hold `ForkView::dropping`, so exclusive writers (`delete`, fork `save`) and reads of unrelated
/// chats complete immediately instead of queueing behind the slow read.
#[test]
fn slow_non_fork_read_does_not_block_exclusive_writer_or_other_readers() {
    let (arrived_tx, arrived_rx) = mpsc::channel();
    let (release_tx, release_rx) = mpsc::channel();

    let mut inner = BlockingStore::new(Box::new(MemoryStore::default()));
    inner.pause_events_id = Some("slow".into());
    *inner.events_gate.lock().unwrap() = Some((arrived_tx, release_rx));

    let view = Arc::new(ForkView::new(Box::new(inner)));
    for id in ["slow", "hot", "other", "parent"] {
        view.save(&meta(id, None)).unwrap();
        view.append(id, &record(1)).unwrap();
    }
    let fork_ref = HistoryRef { session: "parent".into(), through_seq: 1 };
    view.save(&meta("fork", Some(fork_ref.clone()))).unwrap();

    let slow_reader = {
        let view = Arc::clone(&view);
        std::thread::spawn(move || view.events("slow", 0, 10).unwrap())
    };
    arrived_rx.recv_timeout(Duration::from_secs(5)).expect("slow read never entered inner.events");

    // While `slow` is stuck inside `inner.events`, exclusive writers and unrelated reads must
    // complete immediately without waiting for `slow` to finish.
    let (done_tx, done_rx) = mpsc::channel();
    let other_work = {
        let view = Arc::clone(&view);
        std::thread::spawn(move || {
            view.delete("other").unwrap();
            view.save(&meta("fork", Some(fork_ref))).unwrap();
            let hot = view.events("hot", 0, 10).unwrap();
            assert_eq!(hot.len(), 1);
            done_tx.send(()).unwrap();
        })
    };
    done_rx
        .recv_timeout(Duration::from_secs(2))
        .expect("exclusive writer or unrelated read stalled behind slow non-fork read");
    other_work.join().unwrap();

    release_tx.send(()).unwrap();
    assert_eq!(slow_reader.join().unwrap().len(), 1);
}

/// Reading a fork whose parent is cold/cloud-offloaded must rehydrate the parent outside
/// `ForkView::dropping`, so exclusive writers and unrelated chats never stall behind a slow
/// cloud fetch.
#[test]
fn cold_fork_ancestor_rehydrates_outside_dropping_lock() {
    let (arrived_tx, arrived_rx) = mpsc::channel();
    let (release_tx, release_rx) = mpsc::channel();

    let mut inner = BlockingStore::new(Box::new(MemoryStore::default()));
    inner.pause_rehydrate_id = Some("parent".into());
    *inner.rehydrate_gate.lock().unwrap() = Some((arrived_tx, release_rx));
    inner.cold_flag.store(true, Ordering::SeqCst);

    let view = Arc::new(ForkView::new(Box::new(inner)));
    for id in ["parent", "hot", "other"] {
        view.save(&meta(id, None)).unwrap();
        view.append(id, &record(1)).unwrap();
    }
    let fork_ref = HistoryRef { session: "parent".into(), through_seq: 1 };
    view.save(&meta("fork", Some(fork_ref.clone()))).unwrap();
    view.append("fork", &record(2)).unwrap();

    let fork_reader = {
        let view = Arc::clone(&view);
        std::thread::spawn(move || view.events("fork", 0, 10).unwrap())
    };
    arrived_rx
        .recv_timeout(Duration::from_secs(5))
        .expect("fork read never entered rehydrate(parent)");

    // While `parent` is rehydrating, `dropping` must NOT be held: `delete`, fork `save`, and
    // unrelated reads must all complete immediately.
    let (done_tx, done_rx) = mpsc::channel();
    let other_work = {
        let view = Arc::clone(&view);
        std::thread::spawn(move || {
            view.delete("other").unwrap();
            view.save(&meta("fork", Some(fork_ref))).unwrap();
            let hot = view.events("hot", 0, 10).unwrap();
            assert_eq!(hot.len(), 1);
            done_tx.send(()).unwrap();
        })
    };
    done_rx
        .recv_timeout(Duration::from_secs(2))
        .expect("writer or unrelated read stalled while fork ancestor rehydrated");
    other_work.join().unwrap();

    release_tx.send(()).unwrap();
    let records = fork_reader.join().unwrap();
    let seqs: Vec<u64> = records.iter().map(|r| r.seq).collect();
    assert_eq!(seqs, vec![1, 2]);
}

/// Even though non-fork reads bypass `dropping`, `commit_cold` still sees them via
/// `active_reads` and backs off rather than renaming `events/` mid-read.
#[test]
fn commit_cold_backs_off_during_active_non_fork_read() {
    let dir = tempfile::tempdir().unwrap();
    let local = LocalStore::new(dir.path().to_path_buf(), 1 << 20).unwrap();
    let (arrived_tx, arrived_rx) = mpsc::channel();
    let (release_tx, release_rx) = mpsc::channel();

    let mut inner = BlockingStore::new(Box::new(local));
    inner.pause_events_id = Some("chat".into());
    *inner.events_gate.lock().unwrap() = Some((arrived_tx, release_rx));

    let view = Arc::new(ForkView::new(Box::new(inner)));
    view.save(&meta("chat", None)).unwrap();
    view.append("chat", &record(1)).unwrap();
    view.close_log("chat");

    let reader = {
        let view = Arc::clone(&view);
        std::thread::spawn(move || view.events("chat", 0, 10).unwrap())
    };
    arrived_rx.recv_timeout(Duration::from_secs(5)).expect("reader never entered inner.events");

    let staged = view.stage_cold("chat").unwrap().expect("chat has a log to stage");
    assert!(
        !view.commit_cold("chat", staged).unwrap(),
        "commit_cold must back off while an active non-fork read is in flight"
    );

    release_tx.send(()).unwrap();
    assert_eq!(reader.join().unwrap().len(), 1);

    let staged = view.stage_cold("chat").unwrap().expect("chat still has a log to stage");
    assert!(
        view.commit_cold("chat", staged).unwrap(),
        "commit_cold succeeds once no read is active"
    );
}
