use super::*;

fn meta(id: &str, history_from: Option<HistoryRef>) -> SessionMeta {
    let mut meta: SessionMeta = serde_json::from_value(serde_json::json!({
        "schema": META_SCHEMA, "id": id, "name": id, "harness": "fake", "cwd": "/tmp",
        "status": "idle", "createdAt": 1, "updatedAt": 1,
    }))
    .unwrap();
    meta.history_from = history_from;
    meta
}

fn record(seq: u64, kind: &str) -> EventRecord {
    EventRecord {
        seq,
        at: seq,
        dir: if kind == "turn_result" { "mux" } else { "in" }.into(),
        kind: kind.into(),
        msg: serde_json::json!({"n": seq}),
        host_seq: None,
    }
}

/// A chat of `n` records (every third a status record no fork shows), and a fork of it through
/// `through` holding `own` records of its own past that.
fn forked(store: Box<dyn Store>, n: u64, through: u64, own: u64) -> ForkView {
    let view = ForkView::new(store);
    view.save(&meta("chat", None)).unwrap();
    for seq in 1..=n {
        let kind = if seq % 3 == 0 { "status" } else { "agent_message_chunk" };
        view.append("chat", &record(seq, kind)).unwrap();
    }
    let reference = HistoryRef { session: "chat".into(), through_seq: through };
    view.save(&meta("fork", Some(reference))).unwrap();
    for seq in through + 1..=through + own {
        view.append("fork", &record(seq, "user_message")).unwrap();
    }
    view
}

fn seqs(records: &[EventRecord]) -> Vec<u64> {
    records.iter().map(|r| r.seq).collect()
}

/// What the fork shows: the chat's history kinds through the seq, then its own records.
fn expected(through: u64, own: u64) -> Vec<u64> {
    (1..=through).filter(|seq| seq % 3 != 0).chain(through + 1..=through + own).collect()
}

#[test]
fn a_fork_shows_its_chats_history_then_its_own() {
    let view = forked(Box::new(MemoryStore::default()), 30, 20, 4);
    assert_eq!(seqs(&view.events("fork", 0, usize::MAX).unwrap()), expected(20, 4));
    // A page from the middle, and one that ends inside the history.
    assert_eq!(seqs(&view.events("fork", 10, 3).unwrap()), vec![11, 13, 14]);
    assert_eq!(seqs(&view.events("fork", 19, 10).unwrap()), vec![20, 21, 22, 23, 24]);
    let mut back = Vec::new();
    view.scan_back("fork", 0, u64::MAX, &|_, _| false, &mut |r| {
        back.push(r.seq);
        back.len() < 6
    })
    .unwrap();
    assert_eq!(back, vec![24, 23, 22, 21, 20, 19]);
    assert_eq!(view.tail_after("fork", 0).unwrap(), (expected(20, 4).len() as u64, 24));
    assert_eq!(view.tail_after("fork", 20).unwrap(), (4, 24));
    // The chat's records past the seq are never the fork's.
    let mut kinds = Vec::new();
    view.scan_kinds("fork", &["agent_message_chunk", "user_message"], &mut |r| {
        kinds.push(r.seq);
        true
    })
    .unwrap();
    assert_eq!(kinds, expected(20, 4));
}

#[test]
fn the_chat_going_writes_the_history_into_the_fork_first() {
    for store in [
        Box::new(MemoryStore::default()) as Box<dyn Store>,
        Box::new(LocalStore::new(tempfile::tempdir().unwrap().keep(), 1 << 20).unwrap()),
    ] {
        let view = forked(store, 30, 20, 4);
        view.delete("chat").unwrap();
        assert!(view.load("fork").unwrap().unwrap().history_from.is_none());
        assert_eq!(seqs(&view.events("fork", 0, usize::MAX).unwrap()), expected(20, 4));
        // It goes on after: its next record follows its own.
        view.append("fork", &record(25, "user_message")).unwrap();
        assert_eq!(view.events("fork", 24, 10).unwrap().len(), 1);
    }
}

/// A save from a meta the hub kept from before a materialize never puts the reference back.
#[test]
fn a_dropped_reference_stays_dropped() {
    let view = forked(Box::new(MemoryStore::default()), 30, 20, 4);
    let stale = view.load("fork").unwrap().unwrap();
    view.materialize("fork").unwrap();
    view.save(&stale).unwrap();
    let saved = view.load("fork").unwrap().unwrap();
    assert!(saved.history_from.is_none());
    // Its log skips the chat's seqs through 20, and says so (Edit and resend's proof reads it).
    assert_eq!(saved.history_kept_through, Some(20));
    assert_eq!(seqs(&view.events("fork", 0, usize::MAX).unwrap()), expected(20, 4));
}

/// A store whose save of a meta naming a reference takes a while, as a slow disk's may.
struct SlowSave(LocalStore);

impl StoreOps for SlowSave {
    fn history_writer(&self, id: &str) -> Result<Option<Box<dyn HistoryWriter + '_>>> {
        self.0.history_writer(id)
    }
}
impl Store for SlowSave {
    fn list(&self) -> Result<Vec<SessionMeta>> {
        self.0.list()
    }
    fn load(&self, id: &str) -> Result<Option<SessionMeta>> {
        self.0.load(id)
    }
    fn save(&self, meta: &SessionMeta) -> Result<()> {
        if meta.history_from.is_some() {
            std::thread::sleep(std::time::Duration::from_millis(100));
        }
        self.0.save(meta)
    }
    fn append(&self, id: &str, record: &EventRecord) -> Result<()> {
        self.0.append(id, record)
    }
    fn events(&self, id: &str, after: u64, limit: usize) -> Result<Vec<EventRecord>> {
        self.0.events(id, after, limit)
    }
    fn delete(&self, id: &str) -> Result<()> {
        self.0.delete(id)
    }
}

/// A save of the fork's meta that began before the history was written in, and ends after: the
/// reference stays dropped on disk (review of #37020: the save wrote it back, and after a
/// restart the fork named its deleted chat and showed none of its history).
#[test]
fn a_save_racing_the_history_write_does_not_bring_the_reference_back() {
    let dir = tempfile::tempdir().unwrap().keep();
    let view = std::sync::Arc::new(forked(
        Box::new(SlowSave(LocalStore::new(dir.clone(), 1 << 20).unwrap())),
        30,
        20,
        4,
    ));
    let stale = view.load("fork").unwrap().unwrap();
    let saving = {
        let view = view.clone();
        std::thread::spawn(move || view.save(&stale).unwrap())
    };
    std::thread::sleep(std::time::Duration::from_millis(20));
    view.delete("chat").unwrap();
    saving.join().unwrap();
    // As after a restart: the meta on disk, read by a fresh view.
    let fresh = ForkView::new(Box::new(LocalStore::new(dir, 1 << 20).unwrap()));
    let on_disk = fresh.load("fork").unwrap().unwrap();
    assert!(on_disk.history_from.is_none(), "the fork names its deleted chat again");
    assert_eq!(on_disk.history_kept_through, Some(20));
    assert_eq!(seqs(&fresh.events("fork", 0, usize::MAX).unwrap()), expected(20, 4));
}

/// A fork of a fork reads through the first fork's own view.
#[test]
fn a_fork_of_a_fork_shows_both_histories() {
    let view = forked(Box::new(MemoryStore::default()), 30, 20, 4);
    let reference = HistoryRef { session: "fork".into(), through_seq: 24 };
    view.save(&meta("grandchild", Some(reference))).unwrap();
    view.append("grandchild", &record(25, "user_message")).unwrap();
    let mut want = expected(20, 4);
    want.push(25);
    assert_eq!(seqs(&view.events("grandchild", 0, usize::MAX).unwrap()), want);
}

/// Retention trims a chat's long tool output in place: a fork that shows it gets the history
/// first, whole (review of #37020: the fork lost what a copy had kept).
#[test]
fn compacting_the_chat_writes_the_history_into_the_fork_first() {
    let dir = tempfile::tempdir().unwrap().keep();
    let view = ForkView::new(Box::new(LocalStore::new(dir, 64 * 1024).unwrap()));
    let mut chat = meta("chat", None);
    chat.status = SessionStatus::Closed;
    view.save(&chat).unwrap();
    let output = "line of build output\n".repeat(600);
    let update = serde_json::json!({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": "a", "update": {"sessionUpdate": "tool_call_update", "toolCallId": "t1", "status": "completed", "content": [{"type": "content", "content": {"type": "text", "text": output}}]}}});
    view.append("chat", &record(1, "user_message")).unwrap();
    let long = EventRecord { msg: update, ..record(2, "tool_call_update") };
    view.append("chat", &long).unwrap();
    view.append("chat", &record(3, "turn_result")).unwrap();
    let reference = HistoryRef { session: "chat".into(), through_seq: 3 };
    view.save(&meta("fork", Some(reference))).unwrap();
    let shown = |view: &ForkView| -> usize {
        view.events("fork", 0, usize::MAX).unwrap().iter().map(|r| r.msg.to_string().len()).sum()
    };
    let before = shown(&view);

    let staged =
        view.stage_compaction("chat", CompactMode::Write { archive: None }).unwrap().unwrap();
    assert!(staged.stats.trimmed > 0, "the chat's long output is trimmed: {:?}", staged.stats);
    assert!(view.commit_compaction("chat", staged).unwrap());
    assert!(view.load("fork").unwrap().unwrap().history_from.is_none());
    assert_eq!(shown(&view), before, "the fork shows its history as it was");
}

/// A fork of a fork read by a view that has not listed the store yet (a daemon opening one chat
/// by id at startup) still shows both histories: each meta is read before its reference is used
/// (review of #37020: the first fork's reference was unknown, so its chat's history was left out).
#[test]
fn a_fork_of_a_fork_read_before_any_list_shows_both_histories() {
    let dir = tempfile::tempdir().unwrap().keep();
    let view = forked(Box::new(LocalStore::new(dir.clone(), 1 << 20).unwrap()), 30, 20, 4);
    let reference = HistoryRef { session: "fork".into(), through_seq: 24 };
    view.save(&meta("grandchild", Some(reference))).unwrap();
    view.append("grandchild", &record(25, "user_message")).unwrap();
    drop(view);

    let fresh = ForkView::new(Box::new(LocalStore::new(dir, 1 << 20).unwrap()));
    let mut want = expected(20, 4);
    want.push(25);
    assert_eq!(seqs(&fresh.events("grandchild", 0, usize::MAX).unwrap()), want);
}

/// A store whose meta read of one chat fails while `failing` is set (a disk error, a meta being
/// replaced).
struct FailingLoad(LocalStore, &'static str, std::sync::Arc<std::sync::atomic::AtomicBool>);

impl StoreOps for FailingLoad {
    fn history_writer(&self, id: &str) -> Result<Option<Box<dyn HistoryWriter + '_>>> {
        self.0.history_writer(id)
    }
}
impl Store for FailingLoad {
    fn list(&self) -> Result<Vec<SessionMeta>> {
        self.0.list()
    }
    fn load(&self, id: &str) -> Result<Option<SessionMeta>> {
        if id == self.1 && self.2.load(std::sync::atomic::Ordering::SeqCst) {
            anyhow::bail!("meta unreadable");
        }
        self.0.load(id)
    }
    fn save(&self, meta: &SessionMeta) -> Result<()> {
        self.0.save(meta)
    }
    fn append(&self, id: &str, record: &EventRecord) -> Result<()> {
        self.0.append(id, record)
    }
    fn events(&self, id: &str, after: u64, limit: usize) -> Result<Vec<EventRecord>> {
        self.0.events(id, after, limit)
    }
    fn delete(&self, id: &str) -> Result<()> {
        self.0.delete(id)
    }
    fn session_dir(&self, id: &str) -> Option<PathBuf> {
        self.0.session_dir(id)
    }
}

/// A fork of a fork read cold while the middle chat's meta cannot be read fails, never shows only
/// that chat's own records, and its history is not written from such a read (review of #37020 at
/// cacca8e: the failed read was taken for "no reference", and a write of the grandchild's history
/// then kept it without the first chat's records for good).
#[test]
fn a_fork_of_a_fork_whose_middle_meta_is_unreadable_fails_its_read() {
    let dir = tempfile::tempdir().unwrap().keep();
    let view = forked(Box::new(LocalStore::new(dir.clone(), 1 << 20).unwrap()), 30, 20, 4);
    let reference = HistoryRef { session: "fork".into(), through_seq: 24 };
    view.save(&meta("grandchild", Some(reference))).unwrap();
    view.append("grandchild", &record(25, "user_message")).unwrap();
    drop(view);

    let failing = std::sync::Arc::new(std::sync::atomic::AtomicBool::new(true));
    let store = FailingLoad(LocalStore::new(dir, 1 << 20).unwrap(), "fork", failing.clone());
    let fresh = ForkView::new(Box::new(store));
    assert!(
        fresh.events("grandchild", 0, usize::MAX).is_err(),
        "a part of the history read as all of it"
    );
    assert!(
        fresh.materialize("grandchild").is_err(),
        "the history was written without the first chat's"
    );
    failing.store(false, std::sync::atomic::Ordering::SeqCst);
    let mut want = expected(20, 4);
    want.push(25);
    assert_eq!(seqs(&fresh.events("grandchild", 0, usize::MAX).unwrap()), want);
    fresh.materialize("grandchild").unwrap();
    assert_eq!(seqs(&fresh.events("grandchild", 0, usize::MAX).unwrap()), want);
}

/// Two writes of one fork's history at once (the chat deleted while its fork's files are read)
/// write it once (review of #37020: each wrote it, and the fork showed it twice).
#[test]
fn a_forks_history_is_written_once_however_many_ask() {
    let store = LocalStore::new(tempfile::tempdir().unwrap().keep(), 1 << 20).unwrap();
    let view = std::sync::Arc::new(forked(Box::new(store), 6_000, 5_000, 4));
    let writers: Vec<_> = (0..4)
        .map(|_| {
            let view = view.clone();
            std::thread::spawn(move || view.materialize("fork").unwrap())
        })
        .collect();
    writers.into_iter().for_each(|w| w.join().unwrap());
    assert_eq!(seqs(&view.events("fork", 0, usize::MAX).unwrap()), expected(5_000, 4));
}

/// A meta read before the history was written in and noted after it never brings the reference
/// back (review of #37020: the fork then hid the history it holds).
#[test]
fn a_stale_meta_noted_after_the_write_names_no_reference() {
    let view = forked(Box::new(MemoryStore::default()), 30, 20, 4);
    let stale = view.inner.load("fork").unwrap().unwrap();
    view.materialize("fork").unwrap();
    view.note(&stale);
    assert!(view.reference("fork").unwrap().is_none());
    assert_eq!(seqs(&view.events("fork", 0, usize::MAX).unwrap()), expected(20, 4));
}

/// A fork named before its meta is saved: deleting the chat then writes the history into it first,
/// and the fork's meta, saved later naming the chat, names it no more; a chat already gone refuses
/// the fork (review of #37020: a delete or compaction between the fork's seq and its meta passed
/// it by, and the fork lost its history).
#[test]
fn a_fork_reserved_before_its_meta_keeps_the_history_of_a_chat_deleted_meanwhile() {
    let dir = tempfile::tempdir().unwrap().keep();
    let view = forked(Box::new(LocalStore::new(dir, 1 << 20).unwrap()), 30, 20, 0);
    let reference = HistoryRef { session: "chat".into(), through_seq: 20 };
    view.reserve_reference("late", &reference).unwrap();
    // Its meta is not saved yet: the chat stays until it is.
    assert!(view.delete("chat").is_err(), "the chat went before its fork could hold the history");
    assert!(view.load("chat").unwrap().is_some());
    view.save(&meta("late", Some(reference.clone()))).unwrap();
    view.delete("chat").unwrap();
    let saved = view.load("late").unwrap().unwrap();
    assert!(saved.history_from.is_none(), "the fork names its deleted chat");
    assert_eq!(seqs(&view.events("late", 0, usize::MAX).unwrap()), expected(20, 0));
    assert!(view.reserve_reference("later", &reference).is_err(), "the chat is gone");
}

/// A store whose saves of a meta that names no reference fail while `failing` is set.
struct FailingSave(LocalStore, std::sync::Arc<std::sync::atomic::AtomicBool>);

impl StoreOps for FailingSave {
    fn history_writer(&self, id: &str) -> Result<Option<Box<dyn HistoryWriter + '_>>> {
        self.0.history_writer(id)
    }
}
impl Store for FailingSave {
    fn list(&self) -> Result<Vec<SessionMeta>> {
        self.0.list()
    }
    fn load(&self, id: &str) -> Result<Option<SessionMeta>> {
        self.0.load(id)
    }
    fn save(&self, meta: &SessionMeta) -> Result<()> {
        if meta.history_from.is_none() && self.1.load(std::sync::atomic::Ordering::SeqCst) {
            anyhow::bail!("disk full");
        }
        self.0.save(meta)
    }
    fn append(&self, id: &str, record: &EventRecord) -> Result<()> {
        self.0.append(id, record)
    }
    fn events(&self, id: &str, after: u64, limit: usize) -> Result<Vec<EventRecord>> {
        self.0.events(id, after, limit)
    }
    fn delete(&self, id: &str) -> Result<()> {
        self.0.delete(id)
    }
    fn session_dir(&self, id: &str) -> Option<PathBuf> {
        self.0.session_dir(id)
    }
}

/// The history written in, then its meta's save failing: the reference stands, the chat is kept,
/// and the next try finishes the job (review of #37020: the reference was dropped here but not on
/// disk, so after a restart the written history was never read).
/// A move that replaces a fork whose history could not be written into its folder stops: the
/// view gives no folder, and the old one is still on disk, so an import would append the incoming
/// log into it (review of #37020, transfer_in.rs).
#[test]
fn a_fork_whose_history_is_not_written_is_not_replaced_by_a_move() {
    let dir = tempfile::tempdir().unwrap().keep();
    let failing = std::sync::Arc::new(std::sync::atomic::AtomicBool::new(false));
    let store = FailingSave(LocalStore::new(dir, 1 << 20).unwrap(), failing.clone());
    let view = forked(Box::new(store), 30, 20, 4);
    failing.store(true, std::sync::atomic::Ordering::SeqCst);
    assert!(view.session_dir("fork").is_none());
    assert!(folder_to_replace(&view, "fork").is_err(), "a move would write into the old folder");
    failing.store(false, std::sync::atomic::Ordering::SeqCst);
    let folder = folder_to_replace(&view, "fork").unwrap().expect("the fork's folder");
    assert!(folder.exists());
}

/// A chat moved back here replaces its folder with the one that came in, which may hold it
/// compacted elsewhere: its forks hold the history they show first (review of #37020: fork F
/// here, move the chat away, compact it there, move it back, and F read the compacted log).
#[test]
fn a_chat_whose_folder_a_move_replaces_leaves_its_forks_their_history() {
    let dir = tempfile::tempdir().unwrap().keep();
    let view = forked(Box::new(LocalStore::new(dir, 1 << 20).unwrap()), 30, 20, 4);
    assert!(view.reference("fork").unwrap().is_some());
    let fence = fence_history(&view, "chat").unwrap();
    folder_to_replace(&view, "chat").unwrap().expect("the chat's folder");
    // A fork asked for while the folder is replaced is refused, and taken once it is in place
    // (review of #37020 at c840d41).
    let reference = HistoryRef { session: "chat".into(), through_seq: 20 };
    assert!(
        view.reserve_reference("late", &reference).is_err(),
        "a fork read the folder being replaced"
    );
    drop(fence);
    view.reserve_reference("late", &reference).unwrap();
    view.forget_reference("late");
    assert!(
        view.reference("fork").unwrap().is_none(),
        "the fork still reads the folder being replaced"
    );
    assert!(view.load("fork").unwrap().unwrap().history_from.is_none());
    assert_eq!(seqs(&view.events("fork", 0, usize::MAX).unwrap()), expected(20, 4));
}

/// The history's commit syncs the folders that name a new `events/` and chat folder, so a power
/// loss cannot keep the meta that drops the reference and lose the folder that holds the history
/// (review of #37020).
#[test]
fn a_fork_history_commit_syncs_the_folder_that_names_its_events() {
    let dir = tempfile::tempdir().unwrap().keep();
    let view = forked(Box::new(LocalStore::new(dir, 1 << 20).unwrap()), 30, 20, 0);
    let folder = view.session_path("fork").unwrap();
    crate::store::log_sync::FAIL_DIR_SYNC.with(|fail| *fail.borrow_mut() = Some(folder));
    let failed = view.materialize("fork");
    crate::store::log_sync::FAIL_DIR_SYNC.with(|fail| *fail.borrow_mut() = None);
    assert!(failed.is_err(), "the chat's folder was never synced");
    assert!(
        view.reference("fork").unwrap().is_some(),
        "the reference went without a synced history"
    );
    view.materialize("fork").unwrap();
    assert_eq!(seqs(&view.events("fork", 0, usize::MAX).unwrap()), expected(20, 0));
}

#[test]
fn a_failed_meta_save_leaves_the_reference_to_try_again() {
    let dir = tempfile::tempdir().unwrap().keep();
    let failing = std::sync::Arc::new(std::sync::atomic::AtomicBool::new(false));
    let store = FailingSave(LocalStore::new(dir, 1 << 20).unwrap(), failing.clone());
    let view = forked(Box::new(store), 30, 20, 4);
    let flag = |on: bool| failing.store(on, std::sync::atomic::Ordering::SeqCst);
    flag(true);
    assert!(view.delete("chat").is_err());
    assert!(view.reference("fork").unwrap().is_some(), "the reference was dropped");
    assert!(view.load("chat").unwrap().is_some(), "the chat went without its fork's history");
    flag(false);
    view.delete("chat").unwrap();
    assert!(view.load("fork").unwrap().unwrap().history_from.is_none());
    assert_eq!(seqs(&view.events("fork", 0, usize::MAX).unwrap()), expected(20, 4));
}

/// A fork whose history was written in before it logged a record of its own: its records go to
/// segment `000001`, and writing the history again (a retry) keeps them (review of #37020: they
/// went into `000000` and the rename replaced them).
#[test]
fn a_forks_own_records_never_go_into_its_history_segment() {
    let dir = tempfile::tempdir().unwrap().keep();
    let view = forked(Box::new(LocalStore::new(dir.clone(), 1 << 20).unwrap()), 30, 20, 0);
    let reference = HistoryRef { session: "chat".into(), through_seq: 20 };
    view.materialize("fork").unwrap();
    view.append("fork", &record(21, "user_message")).unwrap();
    view.flush_session("fork").unwrap();
    let mut on_disk: Vec<_> = std::fs::read_dir(dir.join("fork").join("events"))
        .unwrap()
        .map(|e| e.unwrap().file_name().into_string().unwrap())
        .filter(|n| n.ends_with(".ndjson"))
        .collect();
    on_disk.sort();
    assert_eq!(on_disk, ["000000.ndjson", "000001.ndjson"]);
    // Written again (as after a meta save that failed): the fork's own record stays.
    view.refs.write().unwrap().dropped.remove("fork");
    view.refs.write().unwrap().by_fork.insert("fork".into(), reference);
    view.materialize("fork").unwrap();
    assert_eq!(seqs(&view.events("fork", 0, usize::MAX).unwrap()), expected(20, 1));
}

/// A store whose first scan of the chat stalls before it reads, as a slow disk's may.
struct SlowScan(LocalStore, std::sync::atomic::AtomicBool);

impl StoreOps for SlowScan {
    fn history_writer(&self, id: &str) -> Result<Option<Box<dyn HistoryWriter + '_>>> {
        self.0.history_writer(id)
    }
}
impl Store for SlowScan {
    fn list(&self) -> Result<Vec<SessionMeta>> {
        self.0.list()
    }
    fn load(&self, id: &str) -> Result<Option<SessionMeta>> {
        self.0.load(id)
    }
    fn save(&self, meta: &SessionMeta) -> Result<()> {
        self.0.save(meta)
    }
    fn append(&self, id: &str, record: &EventRecord) -> Result<()> {
        self.0.append(id, record)
    }
    fn events(&self, id: &str, after: u64, limit: usize) -> Result<Vec<EventRecord>> {
        self.0.events(id, after, limit)
    }
    fn scan(&self, id: &str, after: u64, visit: &mut dyn FnMut(EventRecord) -> bool) -> Result<()> {
        if id == "chat" && !self.1.swap(true, std::sync::atomic::Ordering::SeqCst) {
            std::thread::sleep(std::time::Duration::from_millis(150));
        }
        self.0.scan(id, after, visit)
    }
    fn delete(&self, id: &str) -> Result<()> {
        self.0.delete(id)
    }
}

/// A read of a fork that the chat's delete lands in the middle of still reads the whole history
/// (review of #37020: the read took the reference, the delete wrote the history in and removed
/// the chat, and the read went on in a chat that was gone, so an export held no history).
#[test]
fn a_read_that_a_delete_lands_in_still_reads_the_history() {
    let dir = tempfile::tempdir().unwrap().keep();
    let view = std::sync::Arc::new(forked(
        Box::new(SlowScan(LocalStore::new(dir, 1 << 20).unwrap(), Default::default())),
        30,
        20,
        4,
    ));
    view.reference("fork").unwrap().expect("the fork names its chat");
    let reading = {
        let view = view.clone();
        std::thread::spawn(move || {
            let mut seen = Vec::new();
            view.scan("fork", 0, &mut |r| {
                seen.push(r.seq);
                true
            })
            .unwrap();
            seen
        })
    };
    std::thread::sleep(std::time::Duration::from_millis(30));
    view.delete("chat").unwrap();
    assert_eq!(reading.join().unwrap(), expected(20, 4), "the read lost the history");
    assert_eq!(seqs(&view.events("fork", 0, usize::MAX).unwrap()), expected(20, 4));
}

/// The disk store runs through the event journal since #37118: a fork there is by reference, its
/// history is written in when its chat goes, and a kill -9 and an open after keep every line of
/// it once, the history's and its own (review of #37020, F2: the journal store wrote no history,
/// so every fork copied its chat again).
#[test]
fn a_fork_on_the_journal_store_keeps_its_history_through_a_kill() {
    use cmux_journal::{Crash, SimStorage};
    let home = tempfile::tempdir().unwrap();
    let journal = SimStorage::new(64);
    let config = cmux_journal::Config {
        retry_min: std::time::Duration::from_millis(1),
        retry_max: std::time::Duration::from_millis(5),
        ..cmux_journal::Config::default()
    };
    let open = |storage: SimStorage| {
        crate::store::open_with_journal(
            &crate::config::StoreConfig::default(),
            home.path(),
            std::sync::Arc::new(storage),
            config.clone(),
        )
        .unwrap()
    };
    let view = forked(open(journal.clone()), 30, 20, 2);
    assert!(view.writes_history(), "the journal store writes no history: forks copy theirs");
    assert_eq!(seqs(&view.events("fork", 0, usize::MAX).unwrap()), expected(20, 2));
    view.delete("chat").unwrap();
    view.append("fork", &record(23, "user_message")).unwrap();
    assert_eq!(seqs(&view.events("fork", 0, usize::MAX).unwrap()), expected(20, 3));
    assert!(view.wait_durable(std::time::Duration::from_secs(10)).unwrap(), "never durable");
    let killed = journal.restart(Crash::Process);
    drop(view);
    let view = ForkView::new(open(killed));
    assert_eq!(seqs(&view.events("fork", 0, usize::MAX).unwrap()), expected(20, 3), "each once");
    assert!(view.load("fork").unwrap().unwrap().history_from.is_none());
}

/// The memory store keeps a fork's history only once the fork is stored: a chat deleted between
/// the fork's reservation and its first save waits for that save (review of #37020, F1).
#[test]
fn a_chat_deleted_before_its_reserved_fork_is_saved_waits_for_the_save_in_memory() {
    let view = forked(Box::new(MemoryStore::default()), 30, 20, 0);
    let reference = HistoryRef { session: "chat".into(), through_seq: 20 };
    view.reserve_reference("late", &reference).unwrap();
    assert!(view.delete("chat").is_err(), "the chat went before its fork could hold the history");
    view.save(&meta("late", Some(reference))).unwrap();
    view.delete("chat").unwrap();
    assert_eq!(seqs(&view.events("late", 0, usize::MAX).unwrap()), expected(20, 0));
    assert!(view.load("late").unwrap().unwrap().history_from.is_none());
}

/// On the journal store no fork folder is made before the fork's meta: its meta's save makes
/// the folder and records it, so a kill keeps the fork and its history (review of #37020, F2).
#[test]
fn a_reserved_fork_on_the_journal_store_gets_no_folder_before_its_meta() {
    use cmux_journal::{Crash, SimStorage};
    let home = tempfile::tempdir().unwrap();
    let journal = SimStorage::new(64);
    let config = cmux_journal::Config {
        retry_min: std::time::Duration::from_millis(1),
        retry_max: std::time::Duration::from_millis(5),
        ..cmux_journal::Config::default()
    };
    let open = |storage: SimStorage| {
        crate::store::open_with_journal(
            &crate::config::StoreConfig::default(),
            home.path(),
            std::sync::Arc::new(storage),
            config.clone(),
        )
        .unwrap()
    };
    let view = forked(open(journal.clone()), 30, 20, 0);
    let reference = HistoryRef { session: "chat".into(), through_seq: 20 };
    view.reserve_reference("late", &reference).unwrap();
    assert!(view.delete("chat").is_err(), "the chat went before its fork could hold the history");
    let folder = view.session_path("late").unwrap();
    assert!(!folder.exists(), "the fork's folder was made before its meta");
    view.save(&meta("late", Some(reference))).unwrap();
    view.delete("chat").unwrap();
    view.append("late", &record(21, "user_message")).unwrap();
    assert!(view.wait_durable(std::time::Duration::from_secs(10)).unwrap(), "never durable");
    let killed = journal.restart(Crash::Process);
    drop(view);
    let view = ForkView::new(open(killed));
    assert_eq!(seqs(&view.events("late", 0, usize::MAX).unwrap()), expected(20, 1));
    assert!(view.load("late").unwrap().unwrap().history_from.is_none());
}

/// The dropped reference is durable before the chat goes: a crash right after the delete, with
/// nothing waited for, must not bring back a reference to a folder that is gone, whose fork
/// would then show none of its history (review of #37020 at 82dd442, F1).
#[test]
fn a_crash_right_after_the_chat_goes_keeps_the_forks_history() {
    use cmux_journal::{Crash, SimStorage};
    let home = tempfile::tempdir().unwrap();
    let journal = SimStorage::new(64);
    let config = cmux_journal::Config {
        retry_min: std::time::Duration::from_millis(1),
        retry_max: std::time::Duration::from_millis(5),
        ..cmux_journal::Config::default()
    };
    let open = |storage: SimStorage| {
        crate::store::open_with_journal(
            &crate::config::StoreConfig::default(),
            home.path(),
            std::sync::Arc::new(storage),
            config.clone(),
        )
        .unwrap()
    };
    let view = forked(open(journal.clone()), 30, 20, 2);
    assert!(view.wait_durable(std::time::Duration::from_secs(10)).unwrap(), "never durable");
    // Each sync now takes a while: a delete that waits for none returns with its records unsynced.
    journal.set_sync_delay(std::time::Duration::from_millis(500));
    view.delete("chat").unwrap();
    let crashed = journal.restart(Crash::Os);
    crashed.set_sync_delay(std::time::Duration::ZERO);
    drop(view);
    let view = ForkView::new(open(crashed));
    assert!(view.load("fork").unwrap().unwrap().history_from.is_none(), "the reference came back");
    assert_eq!(seqs(&view.events("fork", 0, usize::MAX).unwrap()), expected(20, 2));
}

/// A fork whose meta a list could not read is still a fork of the chat: the chat does not go
/// while it is unreadable, and goes with the history written in once it reads again (review of
/// #37020 at 04c1dc0, F1: the list skipped it, so the delete left it without its history).
#[test]
fn a_chat_does_not_go_while_a_forks_meta_is_unreadable() {
    let home = tempfile::tempdir().unwrap();
    let root = home.path().join("sessions");
    let view = forked(Box::new(LocalStore::new(root.clone(), 1 << 20).unwrap()), 30, 20, 2);
    view.flush().unwrap();
    drop(view);
    let fork_meta = root.join("fork").join("session.json");
    let saved = std::fs::read(&fork_meta).unwrap();
    std::fs::write(&fork_meta, b"{ not json").unwrap();
    let view = ForkView::new(Box::new(LocalStore::new(root.clone(), 1 << 20).unwrap()));
    assert!(view.list().unwrap().iter().all(|m| m.id != "fork"), "the list read the broken meta");
    assert!(view.delete("chat").is_err(), "the chat went while a fork's meta was unreadable");
    assert!(view.load("chat").unwrap().is_some());
    std::fs::write(&fork_meta, &saved).unwrap();
    view.delete("chat").unwrap();
    assert!(view.load("fork").unwrap().unwrap().history_from.is_none());
    assert_eq!(seqs(&view.events("fork", 0, usize::MAX).unwrap()), expected(20, 2));
}

/// A chat log that does not read whole is never written into its fork as the history: the
/// reference stays, and so does the chat (review of #37020 at 04c1dc0, F2: a lenient read wrote
/// what it could and dropped the reference).
#[test]
fn a_chat_log_that_does_not_read_whole_keeps_the_forks_reference() {
    let home = tempfile::tempdir().unwrap();
    let root = home.path().join("sessions");
    let view = forked(Box::new(LocalStore::new(root.clone(), 1 << 20).unwrap()), 30, 20, 2);
    view.flush().unwrap();
    let events = root.join("chat").join("events");
    let segment = std::fs::read_dir(&events).unwrap().next().unwrap().unwrap().path();
    let whole = std::fs::read(&segment).unwrap();
    let mut torn = b"{ a torn line\n".to_vec();
    torn.extend_from_slice(&whole);
    std::fs::write(&segment, &torn).unwrap();
    assert!(view.delete("chat").is_err(), "the chat went with a log that did not read whole");
    assert!(
        view.load("fork").unwrap().unwrap().history_from.is_some(),
        "the reference was dropped"
    );
    std::fs::write(&segment, &whole).unwrap();
    view.delete("chat").unwrap();
    assert_eq!(seqs(&view.events("fork", 0, usize::MAX).unwrap()), expected(20, 2));
}

/// An events folder that cannot be listed is not an empty log (review of #37020 at 04c1dc0, F2).
#[cfg(unix)]
#[test]
fn a_chat_whose_events_folder_does_not_list_keeps_the_forks_reference() {
    use std::os::unix::fs::PermissionsExt;
    let home = tempfile::tempdir().unwrap();
    let root = home.path().join("sessions");
    let view = forked(Box::new(LocalStore::new(root.clone(), 1 << 20).unwrap()), 30, 20, 2);
    view.flush().unwrap();
    let events = root.join("chat").join("events");
    let mode = std::fs::metadata(&events).unwrap().permissions().mode();
    std::fs::set_permissions(&events, std::fs::Permissions::from_mode(0o300)).unwrap();
    if std::fs::read_dir(&events).is_ok() {
        // Root lists any folder: nothing to prove here.
        std::fs::set_permissions(&events, std::fs::Permissions::from_mode(mode)).unwrap();
        return;
    }
    let refused = view.delete("chat").is_err();
    std::fs::set_permissions(&events, std::fs::Permissions::from_mode(mode)).unwrap();
    assert!(refused, "the chat went with an events folder that did not list");
    assert!(
        view.load("fork").unwrap().unwrap().history_from.is_some(),
        "the reference was dropped"
    );
}

/// Third review of #39141 (F2): the chat's delete writes its history into the fork; a cold
/// archive's commit of the fork that landed between the write's rehydrate of the fork's log and
/// its write into `events/` moved the fork's own records into the archive, and the write made a
/// new `events/` with the history alone, so the fork's own turns were never read again. The
/// commit waits for the write, finds the log changed, and leaves it.
#[test]
fn a_cold_commit_waits_for_the_forks_history_write() {
    let dir = tempfile::tempdir().unwrap().keep();
    let view =
        std::sync::Arc::new(forked(Box::new(LocalStore::new(dir, 1 << 20).unwrap()), 30, 20, 4));
    view.close_log("fork");
    let staged = view.stage_cold("fork").unwrap().expect("the fork has a log to archive");
    // The delete: it stops right after the fork's rehydrate check, holding `dropping`.
    let (tx, rx) = std::sync::mpsc::channel();
    let delete = {
        let view = view.clone();
        std::thread::spawn(move || {
            let (arrived_tx, arrived) = std::sync::mpsc::channel();
            let (release, release_rx) = std::sync::mpsc::channel();
            super::super::cold::HOLD_AFTER_HISTORY_REHYDRATE
                .with(|hold| *hold.borrow_mut() = Some((arrived_tx, release_rx)));
            tx.send((arrived, release)).unwrap();
            view.delete("chat").unwrap();
        })
    };
    let arrive = std::time::Duration::from_secs(30);
    let (arrived, release): (std::sync::mpsc::Receiver<()>, std::sync::mpsc::Sender<()>) =
        rx.recv_timeout(arrive).expect("the delete thread never installed its hold");
    arrived.recv_timeout(arrive).expect("the delete never reached HOLD_AFTER_HISTORY_REHYDRATE");
    // The commit: it says when it waits for `dropping`, or that it is done.
    let (said, heard) = std::sync::mpsc::channel::<&'static str>();
    let commit = {
        let view = view.clone();
        std::thread::spawn(move || {
            NOTE_DROPPING_WAIT.with(|note| *note.borrow_mut() = Some(said.clone()));
            let committed = view.commit_cold("fork", staged);
            let _ = said.send("done");
            committed.unwrap()
        })
    };
    let heard = heard.recv_timeout(arrive).expect("the commit never answered");
    assert_eq!(heard, "done", "the commit leaves the log at once, never queued for `dropping`");
    assert!(!commit.join().unwrap(), "the history's write holds `dropping`: no commit now");
    release.send(()).unwrap();
    delete.join().unwrap();
    assert!(!view.is_cold("fork"));
    assert!(view.load("fork").unwrap().unwrap().history_from.is_none());
    assert_eq!(seqs(&view.events("fork", 0, usize::MAX).unwrap()), expected(20, 4));
}

/// A long read holds `dropping` (an export's history pack, minutes on a loaded Mac). A cold
/// commit then leaves the log rather than wait, so no writer stands in front of the reads that
/// come after it: on macOS each would queue behind that writer, and every delivery and page read
/// did, for 5 min (2026-11-27). With nothing held, the next pass commits.
#[test]
fn a_cold_commit_behind_a_long_read_leaves_the_log_and_queues_no_reader() {
    let dir = tempfile::tempdir().unwrap().keep();
    let view =
        std::sync::Arc::new(forked(Box::new(LocalStore::new(dir, 1 << 20).unwrap()), 30, 20, 4));
    view.close_log("fork");
    let wait = std::time::Duration::from_secs(30);
    let (held_tx, held) = std::sync::mpsc::channel();
    let (release, release_rx) = std::sync::mpsc::channel::<()>();
    let reader = {
        let view = view.clone();
        std::thread::spawn(move || {
            let _read = view.shared();
            held_tx.send(()).unwrap();
            release_rx.recv().unwrap();
        })
    };
    held.recv_timeout(wait).expect("the long read never took `dropping`");
    let staged = view.stage_cold("fork").unwrap().expect("the fork has a log to archive");
    assert!(!view.commit_cold("fork", staged).unwrap(), "a read holds `dropping`: no commit now");
    // Another read still runs while the long one holds: no writer waits in front of it.
    let (read_tx, read) = std::sync::mpsc::channel();
    let other = {
        let view = view.clone();
        std::thread::spawn(move || read_tx.send(seqs(&view.events("fork", 0, usize::MAX).unwrap())))
    };
    assert_eq!(read.recv_timeout(wait).expect("a read queued behind the commit"), expected(20, 4));
    other.join().unwrap().unwrap();
    release.send(()).unwrap();
    reader.join().unwrap();
    assert!(!view.is_cold("fork"));
    let staged = view.stage_cold("fork").unwrap().expect("the fork has a log to archive");
    assert!(view.commit_cold("fork", staged).unwrap(), "with nothing held, the commit lands");
    assert!(view.is_cold("fork"));
    assert_eq!(seqs(&view.events("fork", 0, usize::MAX).unwrap()), expected(20, 4));
}

/// Every reader and writer goes through [`ForkView`] (`Hub::new`), so a [`Store`] method it
/// does not forward answers with the trait's default for every store: under a view that did not
/// forward them, a journal restore's cut never happened and what a chat kept while a restore held
/// it was never on disk (review of #37284 at 4af5b562). Each method of the trait is forwarded.
#[test]
fn the_fork_view_forwards_every_store_method() {
    let root = crate::manifest_path("/src");
    let fns = |text: &str, from: &str| -> Vec<String> {
        let body = text.split(from).nth(1).unwrap_or_default();
        let body = body.split("\n}\n").next().unwrap_or_default();
        let names = body.lines().filter_map(|l| l.strip_prefix("    fn "));
        names.filter_map(|l| l.split(['(', '<']).next()).map(str::to_owned).collect()
    };
    let store_def = std::fs::read_to_string(format!("{root}/store/trait_def.rs")).unwrap();
    let store_ops = std::fs::read_to_string(format!("{root}/store/trait_ops.rs")).unwrap();
    let view_def =
        std::fs::read_to_string(format!("{root}/store/fork_view/store_impl.rs")).unwrap();
    let view_ops = std::fs::read_to_string(format!("{root}/store/fork_view/ops_impl.rs")).unwrap();
    let mut methods = fns(&store_def, "pub trait Store: StoreOps {");
    methods.extend(fns(&store_ops, "pub trait StoreOps: Send + Sync {"));
    let mut forwarded = fns(&view_def, "impl Store for ForkView {");
    forwarded.extend(fns(&view_ops, "impl StoreOps for ForkView {"));
    assert!(methods.len() > 20 && !forwarded.is_empty(), "the scan read no methods");
    let missing: Vec<&String> = methods.iter().filter(|m| !forwarded.contains(m)).collect();
    assert!(missing.is_empty(), "ForkView does not forward: {missing:?}");
}

/// A count that a shutdown may cancel answers as [`Store::tail_after`] does, for a fork across
/// its chat's history and its own log, and answers nothing once cancelled in either part. A plain
/// chat's goes to the store's own read, which starts at the log's end.
#[test]
fn a_cancellable_tail_counts_a_fork_as_the_plain_tail_does() {
    let dir = tempfile::tempdir().unwrap();
    let view =
        forked(Box::new(LocalStore::new(dir.path().to_path_buf(), 1 << 20).unwrap()), 30, 20, 4);
    for id in ["chat", "fork"] {
        for after in [0, 5, 19, 20, 21, 23, 24, 30, 99] {
            assert_eq!(
                view.tail_after_cancelled(id, after, &mut || false).unwrap(),
                Some(view.tail_after(id, after).unwrap()),
                "{id} after {after}"
            );
        }
    }
    let after_checks = |id: &str, n: u32| {
        let mut left = n;
        let mut cancelled = || {
            let now = left == 0;
            left = left.saturating_sub(1);
            now
        };
        view.tail_after_cancelled(id, 0, &mut cancelled).unwrap()
    };
    // At the first record, in the chat's part, in the fork's own (its last 4), and past both.
    let whole = view.tail_after("fork", 0).unwrap();
    let records = u32::try_from(whole.0).unwrap();
    for n in [0, 10, records - 2] {
        assert_eq!(after_checks("fork", n), None, "cancelled at check {n}");
    }
    assert_eq!(after_checks("fork", records + 1), Some(whole));
    // The store's own read takes the newest record first and stops at `after`: two records to
    // look at for a tail of one. The trait's default would read the log from its start.
    let mut checks = 0;
    let mut count = || {
        checks += 1;
        false
    };
    assert_eq!(view.tail_after_cancelled("chat", 29, &mut count).unwrap(), Some((1, 30)));
    assert!(checks <= 2, "{checks} records looked at");
}

/// A delete that finds a fork of the chat reserved and not saved yet waits for that save (moments
/// later, under the same lock) instead of refusing the person (Leo, 2026-11-22: vacuous "try
/// again"s are just done); the fork keeps the history.
#[test]
fn a_delete_waits_for_a_fork_still_being_saved() {
    let view = std::sync::Arc::new(ForkView::new(Box::new(MemoryStore::default())));
    view.save(&meta("chat", None)).unwrap();
    for seq in 1..=4 {
        view.append("chat", &record(seq, "agent_message_chunk")).unwrap();
    }
    let reference = HistoryRef { session: "chat".into(), through_seq: 4 };
    view.reserve_reference("fork", &reference).unwrap();
    let saver = {
        let view = view.clone();
        std::thread::spawn(move || {
            std::thread::sleep(std::time::Duration::from_millis(100));
            view.save(&meta("fork", Some(reference))).unwrap();
        })
    };
    view.delete("chat").unwrap();
    saver.join().unwrap();
    assert!(view.load("chat").unwrap().is_none());
    assert_eq!(seqs(&view.events("fork", 0, usize::MAX).unwrap()), [1, 2, 3, 4]);
}

/// The measurement of `scripts/measure/fork-lock-contention.sh` (not a check, so ignored): a
/// background checkpoint's scan of a large chat holds `dropping` about 1.3 s every 1.8 s (1 ms a
/// record, as a cold segment's reads), a chat is stopped (deleted) every 300 ms, and 16 readers
/// page their chats' logs as attaches do. Prints one `FORK-LOCK {json}` line: each read's and
/// each stop's ms (Leo's NIGHTLY, 2026-12-09 04Z: attach p50 15 s behind a stop queued on a
/// checkpoint's scan).
#[test]
#[ignore = "a measurement: scripts/measure/fork-lock-contention.sh"]
fn contention_under_stop_and_checkpoint() {
    use std::sync::atomic::{AtomicBool, Ordering};
    use std::time::{Duration, Instant};
    let seconds: u64 =
        std::env::var("FORK_LOCK_SECONDS").ok().and_then(|s| s.parse().ok()).unwrap_or(15);
    let view = ForkView::new(Box::new(MemoryStore::default()));
    view.save(&meta("big", None)).unwrap();
    for seq in 1..=2000 {
        let kind = if seq % 3 == 0 { "status" } else { "agent_message_chunk" };
        view.append("big", &record(seq, kind)).unwrap();
    }
    for i in 0..16 {
        let id = format!("r{i}");
        view.save(&meta(&id, None)).unwrap();
        for seq in 1..=50 {
            view.append(&id, &record(seq, "agent_message_chunk")).unwrap();
        }
    }
    let done = AtomicBool::new(false);
    let quantile = |v: &mut Vec<f64>, q: f64| {
        v.sort_by(f64::total_cmp);
        v.get(((v.len().max(1) - 1) as f64 * q) as usize).copied().unwrap_or(-1.0)
    };
    let (mut reads, mut stops) = std::thread::scope(|sc| {
        sc.spawn(|| {
            while !done.load(Ordering::SeqCst) {
                crate::qos::background(|| {
                    view.scan_kinds("big", &["agent_message_chunk"], &mut |_| {
                        std::thread::sleep(Duration::from_millis(1));
                        !done.load(Ordering::SeqCst)
                    })
                })
                .unwrap();
                std::thread::sleep(Duration::from_millis(500));
            }
        });
        let stopper = sc.spawn(|| {
            let mut took = Vec::new();
            for n in 0.. {
                if done.load(Ordering::SeqCst) {
                    break;
                }
                let id = format!("gone{n}");
                view.save(&meta(&id, None)).unwrap();
                let t = Instant::now();
                view.delete(&id).unwrap();
                took.push(t.elapsed().as_secs_f64() * 1000.0);
                std::thread::sleep(Duration::from_millis(300));
            }
            took
        });
        let readers: Vec<_> = (0..16)
            .map(|i| {
                let (view, done) = (&view, &done);
                sc.spawn(move || {
                    let (id, mut took) = (format!("r{i}"), Vec::new());
                    while !done.load(Ordering::SeqCst) {
                        let t = Instant::now();
                        assert_eq!(view.events(&id, 0, 50).unwrap().len(), 50);
                        took.push(t.elapsed().as_secs_f64() * 1000.0);
                        std::thread::sleep(Duration::from_millis(20));
                    }
                    took
                })
            })
            .collect();
        std::thread::sleep(Duration::from_secs(seconds));
        done.store(true, Ordering::SeqCst);
        let reads: Vec<f64> = readers.into_iter().flat_map(|r| r.join().unwrap()).collect();
        (reads, stopper.join().unwrap())
    });
    let line = serde_json::json!({
        "seconds": seconds,
        "attaches": reads.len(),
        "attach_p50_ms": quantile(&mut reads, 0.5),
        "attach_p95_ms": quantile(&mut reads, 0.95),
        "attach_max_ms": quantile(&mut reads, 1.0),
        "stops": stops.len(),
        "stop_p50_ms": quantile(&mut stops, 0.5),
        "stop_max_ms": quantile(&mut stops, 1.0),
    });
    println!("FORK-LOCK {line}");
}
