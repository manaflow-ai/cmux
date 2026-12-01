//! RFD 0125 D8 step 3, uid on the wire: two devices sync page history through an in-memory store that runs the
//! sealed store's rule (last writer wins per (profile, collection, record) by (updatedAtMs, device); tombstones
//! kept; only a strictly newer write revives), each against a real cmux-history visit log.

use std::cell::RefCell;
use std::collections::BTreeMap;

use cmux_browser_sync::history::{
    HistoryActor, HistoryChange, HistoryVisit, LocalHistoryChange, ProfileKeys, sync_history_once,
};
use cmux_browser_sync::keys::ProfileKey;
use cmux_browser_sync::sealed::{
    self, HISTORY, SealedPull, SealedRecord, SealedSyncState, SealedTransport, wins,
};
use cmux_history::{NewVisit, RemoteVisitChange, SyncedVisit, VisitActor, VisitStore};

/// The store's page: at most this many records per answer, the cursor the last revision in the page.
const PAGE: usize = 1000;

/// The store's rule, in memory.
#[derive(Default)]
struct FakeStore {
    revision: RefCell<u64>,
    records: RefCell<BTreeMap<(String, String, String), SealedRecord>>,
    calls: RefCell<usize>,
}

impl SealedTransport for FakeStore {
    async fn exchange(&self, since: u64, push: &[SealedRecord]) -> anyhow::Result<SealedPull> {
        assert!(push.len() <= sealed::MAX_PUSH);
        *self.calls.borrow_mut() += 1;
        let mut records = self.records.borrow_mut();
        for incoming in push {
            assert!(incoming.revision.is_none(), "the client never sends a revision");
            let key =
                (incoming.profile.clone(), incoming.collection.clone(), incoming.record.clone());
            if records.get(&key).is_none_or(|current| wins(incoming, current)) {
                let mut revision = self.revision.borrow_mut();
                *revision += 1;
                let mut kept = incoming.clone();
                kept.revision = Some(*revision);
                records.insert(key, kept);
            }
        }
        let mut out: Vec<SealedRecord> =
            records.values().filter(|r| r.revision.unwrap() > since).cloned().collect();
        out.sort_by_key(|r| r.revision);
        out.truncate(PAGE);
        let cursor = out.last().and_then(|r| r.revision).unwrap_or(since);
        Ok(SealedPull { cursor, records: out })
    }
}

struct Device {
    name: &'static str,
    store: VisitStore,
    mark: i64,
    state: SealedSyncState,
}

#[rustfmt::skip] // keeps the struct-literal-ok note on the literal's first line, where the check reads it
fn to_wire(visit: &SyncedVisit) -> HistoryVisit {
    HistoryVisit { // struct-literal-ok: the wire conversion carries every field, so a new one must be mapped here
        uid: visit.uid.clone(),
        url: visit.url.clone(),
        title: visit.title.clone(),
        visited_at_ms: visit.at_ms,
        actor: match &visit.actor {
            VisitActor::Person => HistoryActor::Person,
            VisitActor::Agent { session_id } => {
                HistoryActor::Agent { session_id: session_id.clone() }
            }
        },
    }
}

#[rustfmt::skip] // keeps the struct-literal-ok note on the literal's first line, where the check reads it
fn from_wire(visit: HistoryVisit) -> SyncedVisit {
    SyncedVisit { // struct-literal-ok: the wire conversion carries every field, so a new one must be mapped here
        uid: visit.uid,
        url: visit.url,
        title: visit.title,
        at_ms: visit.visited_at_ms,
        actor: match visit.actor {
            HistoryActor::Person => VisitActor::Person,
            HistoryActor::Agent { session_id } => VisitActor::Agent { session_id },
        },
    }
}

impl Device {
    fn new(name: &'static str) -> Self {
        Self {
            name,
            store: VisitStore::open_in_memory().unwrap(),
            mark: 0,
            state: SealedSyncState::default(),
        }
    }

    #[rustfmt::skip] // keeps the struct-literal-ok note on the literal's first line, where the check reads it
    fn local(&self) -> Vec<LocalHistoryChange> {
        self.store
            .sync_changes(self.mark, 10_000)
            .unwrap()
            .iter()
            .map(|change| LocalHistoryChange { // struct-literal-ok: maps every field of the store's change
                profile: "default".into(),
                uid: change.uid.clone(),
                updated_at_ms: u64::try_from(change.at_ms).unwrap(),
                visit: change.visit.as_ref().map(to_wire),
            })
            .collect()
    }

    /// What the daemon adapter will do: feed, round, apply, ack.
    async fn sync(&mut self, server: &FakeStore, keys: &ProfileKeys) -> usize {
        let feed = self.store.sync_changes(self.mark, 10_000).unwrap();
        let local = self.local();
        let round =
            sync_history_once(server, keys, self.name, &local, &mut self.state).await.unwrap();
        assert_eq!(round.unreadable, 0);
        let remote: Vec<RemoteVisitChange> = round
            .remote
            .into_iter()
            .map(|change| match change.change {
                HistoryChange::Visit(visit) => RemoteVisitChange::Put(from_wire(visit)),
                HistoryChange::Tombstone { uid } => RemoteVisitChange::Tombstone { uid },
            })
            .collect();
        self.store.apply_synced(&remote).unwrap();
        if let Some(last) = feed.last() {
            self.store.ack_sync_changes(last.seq).unwrap();
            self.mark = last.seq;
        }
        round.pushed
    }
}

fn keys() -> ProfileKeys {
    let mut keys = ProfileKeys::default();
    keys.insert("default", 1, ProfileKey::generate().unwrap());
    keys
}

#[rustfmt::skip] // keeps the struct-literal-ok note on the literal's first line, where the check reads it
fn visit(url: &str, at_ms: i64, actor: Option<VisitActor>) -> NewVisit {
    NewVisit { // struct-literal-ok: the fixture sets every field sync carries, so a new one is set on purpose
        url: url.into(),
        title: Some(format!("T {url}")),
        tab: Some("mac/1".into()),
        actor,
        at_ms,
    }
}

#[tokio::test]
async fn visits_cross_devices_with_their_uid_and_actor_and_removals_follow() {
    let server = FakeStore::default();
    let keys = keys();
    let mut mac = Device::new("mac");
    let mut laptop = Device::new("laptop");

    let person = mac.store.record(&visit("https://a.example/", 10, None)).unwrap();
    let agent = mac
        .store
        .record(&visit(
            "https://b.example/",
            11,
            Some(VisitActor::Agent { session_id: Some("session-7".into()) }),
        ))
        .unwrap();
    let person_uid = mac.store.visit(person).unwrap().unwrap().uid;
    let agent_uid = mac.store.visit(agent).unwrap().unwrap().uid;

    assert_eq!(mac.sync(&server, &keys).await, 2);
    laptop.sync(&server, &keys).await;
    let there = laptop.store.visit_by_uid(&person_uid).unwrap().expect("the uid crossed");
    assert_eq!(there.url, "https://a.example/");
    assert_eq!(there.title.as_deref(), Some("T https://a.example/"));
    assert_eq!(there.at_ms, 10);
    assert_eq!(there.tab, None, "a tab handle stays on its device");
    let agent_there = laptop.store.visit_by_uid(&agent_uid).unwrap().unwrap();
    assert_eq!(agent_there.actor, VisitActor::Agent { session_id: Some("session-7".into()) });

    // Syncing again sends nothing back and duplicates nothing.
    assert_eq!(laptop.sync(&server, &keys).await, 0);
    mac.sync(&server, &keys).await;
    assert_eq!(mac.store.count().unwrap(), 2);
    assert_eq!(laptop.store.count().unwrap(), 2);

    // The laptop removes the person's visit; the Mac drops the same uid.
    laptop.store.remove_visit(there.id, "b1").unwrap();
    assert_eq!(laptop.sync(&server, &keys).await, 1);
    mac.sync(&server, &keys).await;
    assert!(mac.store.visit_by_uid(&person_uid).unwrap().is_none());
    assert!(mac.store.visit_by_uid(&agent_uid).unwrap().is_some());

    // A restore on the laptop writes it again, newer: it comes back on the Mac with the same uid.
    std::thread::sleep(std::time::Duration::from_millis(5));
    laptop.store.restore("b1").unwrap();
    laptop.sync(&server, &keys).await;
    mac.sync(&server, &keys).await;
    assert_eq!(mac.store.visit_by_uid(&person_uid).unwrap().unwrap().url, "https://a.example/");
}

#[tokio::test]
async fn a_tombstone_beats_a_stale_add() {
    let server = FakeStore::default();
    let keys = keys();
    let (key_version, key) = keys.get("default").unwrap();
    let uid = "00112233445566778899aabbccddeeff";
    let wire = HistoryVisit {
        uid: uid.into(),
        url: "https://stale.example/".into(),
        visited_at_ms: 1,
        ..Default::default()
    };
    let tomb = SealedRecord::tombstone("default", HISTORY, uid, key_version, "phone", 200);
    let stale = wire.seal(key, "default", key_version, "zeta", 100).unwrap();
    let mut state = SealedSyncState::default();
    sealed::exchange(&server, &mut state, &[tomb]).await.unwrap();
    // A device that was offline sends its older add (an even greater device id does not help an older stamp).
    sealed::exchange(&server, &mut state, &[stale]).await.unwrap();

    let mut fresh = Device::new("fresh");
    fresh.sync(&server, &keys).await;
    assert!(fresh.store.visit_by_uid(uid).unwrap().is_none());
    let kept = server.records.borrow().values().next().cloned().unwrap();
    assert!(kept.deleted);

    // Only a strictly newer write revives it.
    let newer = wire.seal(key, "default", key_version, "phone", 201).unwrap();
    sealed::exchange(&server, &mut state, &[newer]).await.unwrap();
    fresh.sync(&server, &keys).await;
    assert!(fresh.store.visit_by_uid(uid).unwrap().is_some());
}

#[test]
fn a_moved_or_altered_body_does_not_open() {
    let keys = keys();
    let (key_version, key) = keys.get("default").unwrap();
    let wire = HistoryVisit {
        uid: "00112233445566778899aabbccddeeff".into(),
        url: "https://secret.example/".into(),
        visited_at_ms: 1,
        ..Default::default()
    };
    let sealed = wire.seal(key, "default", key_version, "mac", 1).unwrap();
    assert_eq!(HistoryVisit::open(&sealed, key).unwrap(), wire);
    assert!(!sealed.body.contains("secret"));

    let mut moved = sealed.clone();
    moved.record = "ffeeddccbbaa99887766554433221100".into();
    assert!(HistoryVisit::open(&moved, key).is_err(), "another uid");
    let mut other_profile = sealed.clone();
    other_profile.profile = "work".into();
    assert!(HistoryVisit::open(&other_profile, key).is_err(), "another profile");
    let mut other_version = sealed.clone();
    other_version.key_version = 2;
    assert!(HistoryVisit::open(&other_version, key).is_err(), "another key version");
    let mut other_collection = sealed.clone();
    other_collection.collection = sealed::BOOKMARKS.into();
    assert!(other_collection.open(key).is_err(), "another collection");
    let wrong_key = ProfileKey::generate().unwrap();
    assert!(HistoryVisit::open(&sealed, &wrong_key).is_err(), "another key");
}

#[tokio::test]
async fn unreadable_records_are_skipped_and_other_collections_handed_back() {
    let server = FakeStore::default();
    let keys = keys();
    let (key_version, key) = keys.get("default").unwrap();
    let mut good = HistoryVisit {
        uid: "00112233445566778899aabbccddeeff".into(),
        url: "https://ok.example/".into(),
        visited_at_ms: 1,
        ..Default::default()
    }
    .seal(key, "default", key_version, "mac", 1)
    .unwrap();
    let mut tampered = good.clone();
    tampered.record = "ffeeddccbbaa99887766554433221100".into();
    good.revision = None;
    let tabs = cmux_browser_sync::envelope::OpenTabs {
        device: "mac".into(),
        captured_at_ms: 5,
        ..Default::default()
    }
    .seal_record(key, "default", key_version)
    .unwrap();
    let mut state = SealedSyncState::default();
    sealed::exchange(&server, &mut state, &[good, tampered, tabs]).await.unwrap();

    let mut state = SealedSyncState::default();
    let round = sync_history_once(&server, &keys, "laptop", &[], &mut state).await.unwrap();
    assert_eq!(round.remote.len(), 1);
    assert_eq!(round.unreadable, 1);
    assert_eq!(round.other.len(), 1);
    assert_eq!(
        cmux_browser_sync::envelope::OpenTabs::open_record(&round.other[0], key).unwrap().device,
        "mac"
    );
    assert_eq!(state.cursor, 3);
}

#[tokio::test]
async fn a_failed_round_keeps_the_cursor() {
    struct Down;
    impl SealedTransport for Down {
        async fn exchange(&self, _: u64, _: &[SealedRecord]) -> anyhow::Result<SealedPull> {
            anyhow::bail!("offline")
        }
    }
    let mut state = SealedSyncState { cursor: 42 };
    assert!(sync_history_once(&Down, &keys(), "mac", &[], &mut state).await.is_err());
    assert_eq!(state.cursor, 42);
}

#[tokio::test]
async fn a_large_first_sync_goes_in_chunks() {
    let server = FakeStore::default();
    let keys = keys();
    let mut mac = Device::new("mac");
    for i in 0..1201 {
        mac.store.record(&visit(&format!("https://e.example/{i}"), i, None)).unwrap();
    }
    assert_eq!(mac.sync(&server, &keys).await, 1201);
    let mut laptop = Device::new("laptop");
    laptop.sync(&server, &keys).await;
    assert_eq!(laptop.store.count().unwrap(), 1201);
}

#[tokio::test]
async fn a_pull_follows_the_store_pages_until_an_empty_one() {
    let server = FakeStore::default();
    let keys = keys();
    let mut mac = Device::new("mac");
    for i in 0..1500 {
        mac.store.record(&visit(&format!("https://p.example/{i}"), i, None)).unwrap();
    }
    assert_eq!(mac.sync(&server, &keys).await, 1500);
    *server.calls.borrow_mut() = 0;
    let mut laptop = Device::new("laptop");
    laptop.sync(&server, &keys).await;
    assert_eq!(laptop.store.count().unwrap(), 1500);
    // A page of 1000, a page of 500, then the empty page that ends the round.
    assert_eq!(*server.calls.borrow(), 3);
    assert_eq!(laptop.state.cursor, 1500);
}

#[tokio::test]
async fn a_full_store_is_a_typed_error_and_keeps_the_cursor() {
    use tokio::io::{AsyncReadExt as _, AsyncWriteExt as _};
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let port = listener.local_addr().unwrap().port();
    let served = tokio::spawn(async move {
        let (mut socket, _) = listener.accept().await.unwrap();
        let mut seen = Vec::new();
        let mut buf = [0u8; 4096];
        // Read the head and the declared body, then answer.
        loop {
            let n = socket.read(&mut buf).await.unwrap();
            seen.extend_from_slice(&buf[..n]);
            let text = String::from_utf8_lossy(&seen).to_lowercase();
            if let Some(end) = text.find("\r\n\r\n") {
                let length = text
                    .lines()
                    .find_map(|line| line.strip_prefix("content-length:"))
                    .map_or(0, |v| v.trim().parse::<usize>().unwrap());
                if seen.len() >= end + 4 + length {
                    break;
                }
            }
            if n == 0 {
                break;
            }
        }
        let body = r#"{"code":"sync.sealed_full"}"#;
        let answer = format!(
            "HTTP/1.1 409 Conflict\r\ncontent-type: application/json\r\ncontent-length: {}\r\nconnection: close\r\n\r\n{body}",
            body.len()
        );
        socket.write_all(answer.as_bytes()).await.unwrap();
    });
    let transport =
        sealed::HttpSealedTransport::new(&format!("http://127.0.0.1:{port}"), "t").unwrap();
    let mac = Device::new("mac");
    mac.store.record(&visit("https://full.example/", 1, None)).unwrap();
    let local = mac.local();
    let mut state = SealedSyncState { cursor: 7 };
    let error =
        sync_history_once(&transport, &keys(), "mac", &local, &mut state).await.unwrap_err();
    assert!(sealed::is_store_full(&error), "{error:#}");
    assert_eq!(state.cursor, 7);
    served.await.unwrap();
}

#[test]
fn a_body_over_16_kib_is_refused_before_it_is_sent() {
    let keys = keys();
    let (key_version, key) = keys.get("default").unwrap();
    let big = HistoryVisit {
        uid: "00112233445566778899aabbccddeeff".into(),
        url: format!("https://big.example/{}", "a".repeat(17 * 1024)),
        visited_at_ms: 1,
        ..Default::default()
    };
    assert!(big.seal(key, "default", key_version, "mac", 1).is_err());
    let mut forged = SealedRecord::tombstone("default", HISTORY, &big.uid, key_version, "mac", 1);
    forged.deleted = false;
    forged.body = "A".repeat(4 * 5462);
    assert!(sealed::validate(&forged).is_err());
}
