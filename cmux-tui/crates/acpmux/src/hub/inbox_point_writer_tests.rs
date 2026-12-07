//! A start's inbox points are written by the one disk writer, and a point the file already holds
//! is not written again (`inbox_point.rs` `save_inbox_point`).
//!
//! On a Mac with 1,484 chats (2026-12-06) the first list after a start read every chat's inbox,
//! each restore saved its point on a thread of its own, 516 of them at once, and for 16 s the
//! daemon answered no request. The counts here are the same beside 2 chats and beside 200:
//! threads that save, and what a second start writes and reads.

use super::*;
use std::collections::HashMap;

/// A memory store that keeps inbox points, shared by every hub a test starts over it. It notes
/// the thread of each save, and each read back of the log the disk writer makes (the read a
/// new point's record takes).
#[derive(Clone)]
struct Counted {
    inner: Arc<dyn Store>,
    points: Arc<StdMutex<HashMap<String, Vec<u8>>>>,
    /// The name of the thread each save ran on.
    saved_on: Arc<StdMutex<Vec<String>>>,
    reads_back: Arc<AtomicU64>,
}

fn chat(index: usize) -> String {
    format!("point-writer-chat-{index}")
}

impl Counted {
    fn new(chats: usize) -> Self {
        let mut config = Config::default();
        config.store.mode = crate::config::StoreMode::Memory;
        let inner = crate::store::open(&config.store, std::path::Path::new("/unused")).unwrap();
        for index in 0..chats {
            let meta: SessionMeta = serde_json::from_value(json!({
                "schema": crate::store::META_SCHEMA, "id": chat(index), "name": "point writer",
                "harness": "fake", "cwd": "/tmp", "status": "idle", "createdAt": 1, "updatedAt": 1
            }))
            .unwrap();
            inner.save(&meta).unwrap();
        }
        Self {
            inner: Arc::from(inner),
            points: Default::default(),
            saved_on: Default::default(),
            reads_back: Default::default(),
        }
    }

    /// A daemon start over this store: every chat installed, none read yet.
    fn start(&self, chats: usize) -> (Arc<Hub>, Vec<Arc<Session>>) {
        let hub = Hub::new_loading(Config::default(), Box::new(self.clone()), Mailbox::memory());
        let sessions = (0..chats)
            .map(|index| {
                let meta = hub.store.load(&chat(index)).unwrap().unwrap();
                hub.install_stored_session(meta, false, false, true);
                hub.sessions.lock().unwrap().get(&chat(index)).cloned().unwrap()
            })
            .collect();
        (hub, sessions)
    }

    /// The saves since the last call, by the thread each ran on.
    fn saves(&self) -> Vec<String> {
        std::mem::take(&mut *self.saved_on.lock().unwrap())
    }
}

impl Store for Counted {
    fn list(&self) -> anyhow::Result<Vec<SessionMeta>> {
        self.inner.list()
    }
    fn load(&self, id: &str) -> anyhow::Result<Option<SessionMeta>> {
        self.inner.load(id)
    }
    fn save(&self, meta: &SessionMeta) -> anyhow::Result<()> {
        self.inner.save(meta)
    }
    fn append(&self, id: &str, record: &EventRecord) -> anyhow::Result<()> {
        self.inner.append(id, record)
    }
    fn events(&self, id: &str, after: u64, limit: usize) -> anyhow::Result<Vec<EventRecord>> {
        self.inner.events(id, after, limit)
    }
    fn scan(
        &self,
        id: &str,
        after: u64,
        visit: &mut dyn FnMut(EventRecord) -> bool,
    ) -> anyhow::Result<()> {
        self.inner.scan(id, after, visit)
    }
    fn scan_back(
        &self,
        id: &str,
        after: u64,
        before: u64,
        skip: &dyn Fn(&[u8], &[u8]) -> bool,
        visit: &mut dyn FnMut(EventRecord) -> bool,
    ) -> anyhow::Result<()> {
        // Only the disk writer's reads: a save's read of its point's record.
        if std::thread::current().name() == Some("acpmux-disk-writer") {
            self.reads_back.fetch_add(1, Ordering::SeqCst);
        }
        self.inner.scan_back(id, after, before, skip, visit)
    }
    fn delete(&self, id: &str) -> anyhow::Result<()> {
        self.inner.delete(id)
    }
    fn inbox_point(&self, id: &str) -> Option<Vec<u8>> {
        self.points.lock().unwrap().get(id).cloned()
    }
    fn save_inbox_point(&self, id: &str, bytes: &[u8]) -> anyhow::Result<()> {
        let thread = std::thread::current().name().unwrap_or_default().to_owned();
        self.saved_on.lock().unwrap().push(thread);
        self.points.lock().unwrap().insert(id.to_owned(), bytes.to_vec());
        Ok(())
    }
}

/// Every chat's inbox read at once, each on a thread of the runtime's blocking pool, as a list
/// builds its rows (`qos::off_worker`); then everything the disk writer holds is written.
async fn read_every_inbox(sessions: &[Arc<Session>]) {
    let reads: Vec<_> = sessions
        .iter()
        .cloned()
        .map(|session| tokio::task::spawn_blocking(move || session.inbox().items.len()))
        .collect();
    for read in reads {
        assert_eq!(read.await.unwrap(), 3, "each chat's inbox holds its three messages");
    }
    written().await;
}

/// Everything the disk writer held is written.
async fn written() {
    let flushed = tokio::task::spawn_blocking(|| {
        // timeout: the writer writes memory here; ten seconds is a writer that stopped
        crate::disk_writer::flush(std::time::Duration::from_secs(10))
    });
    assert!(flushed.await.unwrap(), "the disk writer wrote what waited");
}

/// What a start's inbox reads cost beside `chats` chats: (the threads its first start's saves
/// ran on, the saves of a second start whose logs did not move, the reads back of the log that
/// start's saves took).
async fn start_costs(chats: usize) -> (Vec<String>, usize, u64) {
    let store = Counted::new(chats);
    let (hub, sessions) = store.start(chats);
    for session in &sessions {
        for i in 0..3 {
            let id = format!("{}-m{i}", session.id);
            hub.append(
                session,
                "mux",
                "inbox",
                json!({"promptId": id, "threadId": format!("th-{id}"), "from": "lane",
                "class": "result", "kind": "result", "client": "acpmux", "text": id,
                "prompt": [{"type": "text", "text": id}],
                "sender": {"kind": "agent", "label": "lane"}}),
            );
        }
        hub.save_meta(session);
    }
    drop((hub, sessions));
    // Nothing of the hub that wrote the messages still waits to be saved.
    written().await;
    store.saves();

    // The first start after the messages: every chat's restore reads its whole log and saves
    // (its log load warms the inbox, or the read below is its first reader).
    let (hub, sessions) = store.start(chats);
    for session in &sessions {
        hub.load_session_log(session);
    }
    read_every_inbox(&sessions).await;
    let mut threads = store.saves();
    assert_eq!(threads.len(), chats, "the first start saves each chat's point once");
    threads.sort();
    threads.dedup();
    drop((hub, sessions));
    written().await;

    // A second start, no log moved: each restore makes the point its file holds.
    let before = store.reads_back.load(Ordering::SeqCst);
    let (hub, sessions) = store.start(chats);
    for session in &sessions {
        hub.load_session_log(session);
    }
    read_every_inbox(&sessions).await;
    let again = store.saves().len();
    let reads = store.reads_back.load(Ordering::SeqCst) - before;
    drop((hub, sessions));
    (threads, again, reads)
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_starts_inbox_points_are_saved_by_one_thread_beside_2_chats_or_200() {
    for chats in [2, 200] {
        let (threads, _, _) = start_costs(chats).await;
        assert_eq!(
            threads,
            ["acpmux-disk-writer"],
            "beside {chats} chats every save runs on the one disk writer, none on a thread of \
             its own"
        );
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_point_its_file_already_holds_is_not_written_again_beside_2_chats_or_200() {
    for chats in [2, 200] {
        let (_, again, reads) = start_costs(chats).await;
        assert_eq!(again, 0, "beside {chats} chats a restore of an unmoved log writes no point");
        assert_eq!(reads, 0, "beside {chats} chats no save reads the log for its point's record");
    }
}
