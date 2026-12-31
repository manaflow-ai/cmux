use super::*;
use crate::store::{EventRecord, MemoryStore, SessionMeta, Store, StoreOps};
use std::sync::atomic::{AtomicBool, AtomicU64, AtomicUsize, Ordering};

/// A journaled store's refusal while its writer is behind (`AppendError::Backlog`).
const BEHIND: &str = "the event journal: the journal writer is behind (a slow or failing disk)";

/// A store whose writer is behind until someone waits for it, as a journaled store on a slow
/// disk refuses appends (`AppendError::Backlog`) until its queue drains.
#[derive(Default)]
struct Behind {
    inner: MemoryStore,
    behind: AtomicBool,
    /// The seq of the last record refused: its retry is taken.
    refused_at: AtomicU64,
    refused: AtomicUsize,
    waits: AtomicUsize,
}

impl StoreOps for Behind {}
impl Store for Behind {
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
        // Every eighth record finds the writer behind, once.
        let seq = record.seq;
        if seq.is_multiple_of(8) && self.refused_at.swap(seq, Ordering::SeqCst) != seq {
            self.behind.store(true, Ordering::SeqCst);
            self.refused.fetch_add(1, Ordering::SeqCst);
        }
        if self.behind.load(Ordering::SeqCst) {
            anyhow::bail!("{BEHIND}");
        }
        self.inner.append(id, record)
    }
    fn events(&self, id: &str, after: u64, limit: usize) -> anyhow::Result<Vec<EventRecord>> {
        self.inner.events(id, after, limit)
    }
    fn delete(&self, id: &str) -> anyhow::Result<()> {
        self.inner.delete(id)
    }
    fn wait_durable(&self, _timeout: std::time::Duration) -> anyhow::Result<bool> {
        self.waits.fetch_add(1, Ordering::SeqCst);
        self.behind.store(false, Ordering::SeqCst);
        Ok(true)
    }
}

/// A store whose writer falls behind mid-chat: the fixture waits for it and writes every record
/// (the quality report's `v2_pr03b_catchup_ack` panicked in this setup, run 48114730775).
#[test]
fn a_chat_is_written_whole_through_a_store_whose_writer_falls_behind() {
    let store = Behind::default();
    let meta = session_meta("god", "god", "/tmp", &agent_session_id(0), 0, AT);
    store.save(&serde_json::from_value(meta).unwrap()).unwrap();
    let (_, last) = append_log(&store, "god", 64, 64 << 10).unwrap();
    assert_eq!(last, 64);
    let seqs: Vec<u64> =
        store.events("god", 0, usize::MAX).unwrap().iter().map(|r| r.seq).collect();
    assert_eq!(seqs, (1..=64).collect::<Vec<_>>());
    assert_eq!(store.refused.load(Ordering::SeqCst), 8);
    assert_eq!(store.waits.load(Ordering::SeqCst), 8);
}

/// A writer that stays behind past the wait is an error that names both, not a hang.
#[test]
fn a_writer_still_behind_after_the_wait_is_an_error() {
    struct Stuck(MemoryStore);
    impl StoreOps for Stuck {}
    impl Store for Stuck {
        fn list(&self) -> anyhow::Result<Vec<SessionMeta>> {
            self.0.list()
        }
        fn load(&self, id: &str) -> anyhow::Result<Option<SessionMeta>> {
            self.0.load(id)
        }
        fn save(&self, meta: &SessionMeta) -> anyhow::Result<()> {
            self.0.save(meta)
        }
        fn append(&self, _id: &str, _record: &EventRecord) -> anyhow::Result<()> {
            anyhow::bail!("{BEHIND}")
        }
        fn events(&self, id: &str, after: u64, limit: usize) -> anyhow::Result<Vec<EventRecord>> {
            self.0.events(id, after, limit)
        }
        fn delete(&self, id: &str) -> anyhow::Result<()> {
            self.0.delete(id)
        }
        fn wait_durable(&self, _timeout: std::time::Duration) -> anyhow::Result<bool> {
            Ok(false)
        }
    }
    let error = append_log(&Stuck(MemoryStore::default()), "god", 4, 4 << 10).unwrap_err();
    let text = error.to_string();
    assert!(text.contains("journal writer is behind"), "{text}");
    assert!(text.contains("still behind after"), "{text}");
}

#[test]
fn a_peer_row_has_exactly_its_keys() {
    for keys in [3, 15, 75] {
        let row = peer_row("p", 7, keys);
        assert_eq!(row.as_object().unwrap().len(), keys);
        assert_eq!(row["sessionId"], "p-00007");
    }
}

#[test]
fn a_seeded_chat_is_its_size_and_listed_by_the_store() {
    let dir = crate::private_tempdir();
    let bytes = 1 << 20;
    let (written, last_seq) = write_chat(dir.path(), "sized", "sized", "/w", bytes).unwrap();
    assert!(written.abs_diff(bytes) * 10 <= bytes, "{written} of {bytes}");
    let store_cfg =
        crate::config::StoreConfig { mode: crate::config::StoreMode::Local, ..Default::default() };
    let store = crate::store::open(&store_cfg, dir.path()).unwrap();
    let metas = store.list().unwrap();
    assert_eq!(metas.len(), 1);
    assert_eq!((metas[0].id.as_str(), metas[0].last_seq), ("sized", last_seq));
    assert_eq!(last_seq, bytes.div_ceil(SEED_TURN_BYTES) * 4);
}

#[test]
fn the_small_home_is_the_god_shape_at_its_size() {
    let dir = crate::private_tempdir();
    let (home, claude) = (dir.path().join("acpmux"), dir.path().join("claude"));
    let shape = Shape::small();
    let made = write_home(&home, &claude, &dir.path().join("work"), &shape).unwrap();
    assert_eq!(made.others.len(), shape.chats - 1);
    let jsonl = std::fs::read_to_string(&made.god_jsonl).unwrap();
    assert_eq!(jsonl.lines().count(), shape.god_messages);
    // Within 10% of the bytes asked for, the JSONL and the log alike.
    let near = |got: u64| got.abs_diff(shape.god_bytes) * 10 <= shape.god_bytes;
    assert!(near(made.god_jsonl_bytes), "{} of {}", made.god_jsonl_bytes, shape.god_bytes);
    assert!(near(made.god_log_bytes), "{} of {}", made.god_log_bytes, shape.god_bytes);
    let store_cfg =
        crate::config::StoreConfig { mode: crate::config::StoreMode::Local, ..Default::default() };
    let store = crate::store::open(&store_cfg, &home).unwrap();
    let metas = store.list().unwrap();
    assert_eq!(metas.len(), shape.chats);
    let god = metas.iter().find(|m| m.id == made.god).unwrap();
    assert_eq!(god.last_seq, shape.god_messages as u64);
}
