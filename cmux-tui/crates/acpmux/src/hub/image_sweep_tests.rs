use super::*;
use crate::store::{EventRecord, MemoryStore, SessionMeta};
use serde_json::json;

const DAY: Duration = Duration::from_secs(24 * 60 * 60);

fn id(n: u8) -> String {
    format!("{n:02x}").repeat(32)
}

/// An image of `size` bytes last written `age` before `now`.
fn put(dir: &Path, name: &str, size: usize, age: Duration, now: SystemTime) {
    let path = dir.join(name);
    std::fs::write(&path, vec![0u8; size]).unwrap();
    std::fs::File::open(&path).unwrap().set_modified(now - age).unwrap();
}

fn meta(chat: &str) -> SessionMeta {
    serde_json::from_value(json!({
        "schema": crate::store::META_SCHEMA, "id": chat, "name": chat, "harness": "claude",
        "family": "claude", "cwd": "/tmp", "status": "idle", "createdAt": 1, "updatedAt": 1,
    }))
    .unwrap()
}

fn record(seq: u64, kind: &str, msg: serde_json::Value) -> EventRecord {
    EventRecord { seq, at: 1, dir: "mux".into(), kind: kind.into(), msg, host_seq: None }
}

fn left(dir: &Path) -> Vec<String> {
    let mut names: Vec<String> = std::fs::read_dir(dir)
        .unwrap()
        .flatten()
        .map(|e| e.file_name().to_string_lossy().into_owned())
        .collect();
    names.sort();
    names
}

#[test]
fn a_deleted_chats_images_go_after_the_grace_and_a_named_one_stays() {
    let dir = tempfile::tempdir().unwrap();
    let now = SystemTime::now();
    // Named by a chat, and old: stays. Unnamed and past the grace: goes. Unnamed and recent: stays.
    put(dir.path(), &id(1), 10, 30 * DAY, now);
    put(dir.path(), &id(2), 10, 30 * DAY, now);
    put(dir.path(), &id(3), 10, 2 * DAY, now);
    let named: HashSet<String> = [id(1)].into();
    let swept = sweep(dir.path(), &named, now, GRACE, None);
    assert_eq!(swept, Swept { aged: 1, evicted: 0, freed: 10 });
    assert_eq!(left(dir.path()), vec![id(1), id(3)]);
}

#[test]
fn over_the_cap_only_unnamed_images_go_oldest_first() {
    let dir = tempfile::tempdir().unwrap();
    let now = SystemTime::now();
    put(dir.path(), &id(1), 100, 5 * DAY, now); // named: never evicted
    put(dir.path(), &id(2), 100, 4 * DAY, now); // oldest unnamed
    put(dir.path(), &id(3), 100, 3 * DAY, now);
    put(dir.path(), &id(4), 100, Duration::from_secs(60), now); // too young to evict
    let named: HashSet<String> = [id(1)].into();
    let swept = sweep(dir.path(), &named, now, GRACE, Some(250));
    assert_eq!(swept, Swept { aged: 0, evicted: 2, freed: 200 });
    assert_eq!(left(dir.path()), vec![id(1), id(4)]);
    // A cap below what the named ones alone hold deletes nothing more.
    let again = sweep(dir.path(), &named, now, GRACE, Some(1));
    assert_eq!(again.evicted, 0);
    assert_eq!(left(dir.path()), vec![id(1), id(4)]);
}

#[test]
fn other_names_in_the_folder_are_left_alone() {
    let dir = tempfile::tempdir().unwrap();
    let now = SystemTime::now();
    put(dir.path(), &format!("{}.abc.partial", id(1)), 10, 30 * DAY, now);
    put(dir.path(), "notes.txt", 10, 30 * DAY, now);
    sweep(dir.path(), &HashSet::new(), now, GRACE, Some(0));
    assert_eq!(left(dir.path()).len(), 2);
}

#[test]
fn the_references_are_rebuilt_from_the_logs() {
    let store = MemoryStore::default();
    store.save(&meta("a")).unwrap();
    store.save(&meta("b")).unwrap();
    store
        .append("a", &record(1, "user_message", json!({"images": [{"id": id(1)}, {"id": "../x"}]})))
        .unwrap();
    store.append("a", &record(2, "queued", json!({"images": [{"id": id(2)}]}))).unwrap();
    // Another kind that happens to carry an `images` field names nothing.
    store.append("a", &record(3, "agent_message_chunk", json!({"images": [{"id": id(9)}]}))).unwrap();
    store.append("b", &record(1, "user_message", json!({"images": [{"id": id(1)}, {"id": id(3)}]}))).unwrap();
    let named = referenced(&store).unwrap();
    assert_eq!(named, [id(1), id(2), id(3)].into());
}

#[test]
fn a_chat_that_cannot_be_read_ends_the_pass_with_nothing_deleted() {
    struct Unreadable(MemoryStore);
    impl Store for Unreadable {
        fn list(&self) -> anyhow::Result<Vec<SessionMeta>> {
            self.0.list()
        }
        fn unlisted(&self) -> Vec<String> {
            vec!["broken".into()]
        }
        fn load(&self, id: &str) -> anyhow::Result<Option<SessionMeta>> {
            self.0.load(id)
        }
        fn save(&self, meta: &SessionMeta) -> anyhow::Result<()> {
            self.0.save(meta)
        }
        fn append(&self, id: &str, record: &EventRecord) -> anyhow::Result<()> {
            self.0.append(id, record)
        }
        fn events(&self, id: &str, after: u64, limit: usize) -> anyhow::Result<Vec<EventRecord>> {
            self.0.events(id, after, limit)
        }
    }
    assert!(referenced(&Unreadable(MemoryStore::default())).is_err());
}
