use std::cell::RefCell;
use std::collections::HashMap;

use super::*;

/// A host that records calls and answers from a table.
#[derive(Default)]
struct FakeHost {
    newest: RefCell<(u64, String, u64)>,
    dead_sockets: RefCell<Vec<String>>,
    stopped: RefCell<Vec<String>>,
    commits: RefCell<HashMap<String, String>>,
    calls: RefCell<Vec<String>>,
    swap_relaunches: bool,
    reset_fails: bool,
}

impl Host for FakeHost {
    fn launch(&self, name: &str) -> Result<String, String> {
        self.calls.borrow_mut().push(format!("launch {name}"));
        self.commits.borrow_mut().insert(name.to_owned(), "golden".to_owned());
        self.stopped.borrow_mut().retain(|stopped| stopped != name);
        Ok(format!("/tmp/{name}.sock"))
    }
    fn commit(&self, name: &str) -> Option<String> {
        self.commits.borrow().get(name).cloned()
    }
    fn swap(&self, name: &str) -> Result<bool, String> {
        self.calls.borrow_mut().push(format!("swap {name}"));
        let commit = self.newest.borrow().1.clone();
        self.commits.borrow_mut().insert(name.to_owned(), commit);
        Ok(!self.swap_relaunches)
    }
    fn answers(&self, socket: &str) -> bool {
        !self.dead_sockets.borrow().iter().any(|dead| dead == socket)
    }
    fn running(&self, name: &str) -> bool {
        !self.stopped.borrow().iter().any(|stopped| stopped == name)
    }
    fn reset(&self, name: &str) -> Result<(), String> {
        self.calls.borrow_mut().push(format!("reset {name}"));
        if self.reset_fails { Err("workspace list: no answer".into()) } else { Ok(()) }
    }
    fn newest(&self) -> Result<(u64, String, u64), String> {
        Ok(self.newest.borrow().clone())
    }
}

fn host_at(at: u64, commit: &str) -> FakeHost {
    let host = FakeHost::default();
    *host.newest.borrow_mut() = (at, commit.to_owned(), at + 60);
    host
}

fn store() -> (tempfile::TempDir, Store) {
    let dir = tempfile::tempdir().unwrap();
    let store = Store { root: dir.path().to_path_buf() };
    (dir, store)
}

fn words(text: &str) -> Vec<String> {
    text.split_whitespace().map(str::to_owned).collect()
}

#[test]
fn parses_every_form() {
    assert_eq!(parse(&[]), Ok(Action::Lease { holder: None }));
    assert_eq!(parse(&words("--as lane-1")), Ok(Action::Lease { holder: Some("lane-1".into()) }));
    assert_eq!(parse(&words("--drop")), Ok(Action::Drop { slot: None }));
    assert_eq!(parse(&words("--drop tip-2")), Ok(Action::Drop { slot: Some("tip-2".into()) }));
    assert_eq!(parse(&words("--status")), Ok(Action::Status));
    assert_eq!(parse(&words("status")), Ok(Action::Status));
    assert_eq!(parse(&words("--keep")), Ok(Action::Keep { size: DEFAULT_SIZE, once: false }));
    assert_eq!(parse(&words("--keep --size 2 --once")), Ok(Action::Keep { size: 2, once: true }));
    assert!(parse(&words("--drop --keep")).is_err());
    assert!(parse(&words("--size 2")).is_err());
    assert!(parse(&words("--keep --size 0")).is_err());
    assert!(parse(&words("tip-1")).is_err());
    assert!(parse(&words("--bogus")).is_err());
}

#[test]
fn the_top_level_parser_routes_tip() {
    assert_eq!(
        super::super::parse(&words("tip --drop tip-1")).unwrap(),
        super::super::Command::Tip(Action::Drop { slot: Some("tip-1".into()) })
    );
}

#[test]
fn keeper_fills_the_pool_then_swaps_live() {
    let (_dir, store) = store();
    let host = host_at(100, "aaa");
    keep_once(&store, &host, 3).unwrap();
    let pool = store.read().unwrap();
    assert_eq!(pool.slots.len(), 3);
    assert!(pool.slots.iter().all(|slot| slot.state == State::Idle && slot.launches == 1));
    // A launch from the golden copy is not known to carry the publication, so the next pass swaps it in.
    assert!(pool.slots.iter().all(|slot| slot.publication.is_none()));
    keep_once(&store, &host, 3).unwrap();
    let pool = store.read().unwrap();
    assert!(pool.slots.iter().all(|slot| slot.publication == Some(100) && slot.live_swaps == 1));
    assert!(pool.slots.iter().all(|slot| slot.commit.as_deref() == Some("aaa")));
    // Nothing new: the pass does no work.
    host.calls.borrow_mut().clear();
    keep_once(&store, &host, 3).unwrap();
    assert!(host.calls.borrow().is_empty());
}

#[test]
fn consecutive_publications_need_no_relaunch() {
    let (_dir, store) = store();
    let host = host_at(100, "aaa");
    keep_once(&store, &host, 2).unwrap();
    for at in 101..106 {
        *host.newest.borrow_mut() = (at, format!("c{at}"), at + 30);
        keep_once(&store, &host, 2).unwrap();
    }
    let value = status(&store).unwrap();
    assert_eq!(value["updates"]["count"], 10);
    assert_eq!(value["updates"]["no_relaunch_streak"], 10);
    assert_eq!(value["updates"]["relaunched"], 0);
    let pool = store.read().unwrap();
    assert!(pool.slots.iter().all(|slot| slot.launches == 1 && slot.live_swaps == 5));
}

#[test]
fn a_swap_that_relaunched_breaks_the_streak() {
    let (_dir, store) = store();
    let mut host = host_at(100, "aaa");
    host.swap_relaunches = true;
    keep_once(&store, &host, 1).unwrap();
    keep_once(&store, &host, 1).unwrap();
    let value = status(&store).unwrap();
    assert_eq!(value["updates"]["no_relaunch_streak"], 0);
    assert_eq!(value["updates"]["relaunched"], 1);
}

#[test]
fn lease_takes_the_freshest_idle_slot_and_records_phases() {
    let (_dir, store) = store();
    let host = host_at(100, "aaa");
    keep_once(&store, &host, 3).unwrap();
    keep_once(&store, &host, 3).unwrap();
    let first = lease(&store, &host, Some("me".into())).unwrap();
    assert_eq!(first["copy"], "tip-1");
    assert_eq!(first["stale"], false);
    assert!(first.pointer("/lease/phases_ms/total").and_then(Value::as_u64).is_some());
    let second = lease(&store, &host, None).unwrap();
    assert_eq!(second["copy"], "tip-2");
    let pool = store.read().unwrap();
    assert_eq!(pool.slots[0].state, State::Leased);
    assert_eq!(pool.slots[0].holder.as_deref(), Some("me"));
    let value = status(&store).unwrap();
    assert_eq!(value["leases"]["count"], 2);
    assert!(value["leases"]["p95_ms"].as_u64().is_some());
}

#[test]
fn a_leased_slot_takes_the_publication_after_drop() {
    let (_dir, store) = store();
    let host = host_at(100, "aaa");
    keep_once(&store, &host, 1).unwrap();
    keep_once(&store, &host, 1).unwrap();
    lease(&store, &host, None).unwrap();
    *host.newest.borrow_mut() = (200, "bbb".into(), 260);
    host.calls.borrow_mut().clear();
    keep_once(&store, &host, 1).unwrap();
    // Never swapped under its holder.
    assert!(host.calls.borrow().is_empty());
    drop_slot(&store, None).unwrap();
    assert_eq!(store.read().unwrap().slots[0].state, State::Dirty);
    keep_once(&store, &host, 1).unwrap();
    keep_once(&store, &host, 1).unwrap();
    let slot = &store.read().unwrap().slots[0];
    assert_eq!(slot.state, State::Idle);
    assert_eq!(slot.publication, Some(200));
    assert_eq!(slot.commit.as_deref(), Some("bbb"));
}

#[test]
fn a_slot_that_stops_answering_is_skipped_and_reset() {
    let (_dir, store) = store();
    let host = host_at(100, "aaa");
    keep_once(&store, &host, 2).unwrap();
    keep_once(&store, &host, 2).unwrap();
    host.dead_sockets.borrow_mut().push("/tmp/tip-1.sock".into());
    let leased = lease(&store, &host, None).unwrap();
    assert_eq!(leased["copy"], "tip-2");
    assert_eq!(store.read().unwrap().slots[0].state, State::Missing);
}

#[test]
fn a_stopped_idle_slot_is_relaunched() {
    let (_dir, store) = store();
    let host = host_at(100, "aaa");
    keep_once(&store, &host, 1).unwrap();
    host.stopped.borrow_mut().push("tip-1".into());
    keep_once(&store, &host, 1).unwrap();
    let slot = &store.read().unwrap().slots[0];
    assert_eq!(slot.state, State::Idle);
    assert_eq!(slot.launches, 2);
}

#[test]
fn an_empty_pool_says_how_to_fill_it() {
    let (_dir, store) = store();
    let host = host_at(100, "aaa");
    let error = lease(&store, &host, None).unwrap_err();
    assert!(error.contains("--keep"), "{error}");
}

#[test]
fn drop_needs_a_name_when_two_are_leased() {
    let mut pool = Pool::default();
    pool.sized(3);
    pool.slots[0].state = State::Leased;
    pool.slots[2].state = State::Leased;
    assert!(pool.to_drop(None, None).is_err());
    assert_eq!(pool.to_drop(Some("tip-3"), None), Ok(2));
    assert!(pool.to_drop(Some("tip-9"), None).is_err());
}

#[test]
fn abandoned_leases_go_back() {
    let mut pool = Pool::default();
    pool.sized(2);
    pool.slots[0].state = State::Leased;
    pool.slots[0].leased_at = Some(0);
    pool.slots[1].state = State::Leased;
    pool.slots[1].leased_at = Some(LEASE_MAX_SECS * 2);
    assert_eq!(pool.abandoned(LEASE_MAX_SECS * 2 + 10), vec![0]);
}

#[test]
fn p95_is_nearest_rank() {
    assert_eq!(p95(&[]), None);
    assert_eq!(p95(&[7]), Some(7));
    let values: Vec<u64> = (1..=20).collect();
    assert_eq!(p95(&values), Some(19));
    let values: Vec<u64> = (1..=100).collect();
    assert_eq!(p95(&values), Some(95));
}

fn leased_then_dropped(host: &FakeHost) -> (tempfile::TempDir, Store) {
    let (dir, store) = store();
    keep_once(&store, host, 1).unwrap();
    keep_once(&store, host, 1).unwrap();
    lease(&store, host, None).unwrap();
    *host.newest.borrow_mut() = (200, "bbb".into(), 260);
    drop_slot(&store, None).unwrap();
    host.calls.borrow_mut().clear();
    (dir, store)
}

#[test]
fn a_dropped_copy_is_reset_in_place_without_a_relaunch() {
    let host = host_at(100, "aaa");
    let (_dir, store) = leased_then_dropped(&host);
    keep_once(&store, &host, 1).unwrap();
    assert_eq!(*host.calls.borrow(), ["reset tip-1", "swap tip-1"]);
    let pool = store.read().unwrap();
    let copy = &pool.slots[0];
    assert_eq!(copy.state, State::Idle);
    assert_eq!(copy.launches, 1);
    assert_eq!(copy.publication, Some(200));
    assert_eq!(copy.commit.as_deref(), Some("bbb"));
    let launches = store.tail("launches.jsonl");
    let last = launches.last().unwrap();
    assert_eq!(last["kind"], "reset");
    assert_eq!(last["relaunched"], false);
    // Clean and current: the next pass does nothing.
    host.calls.borrow_mut().clear();
    keep_once(&store, &host, 1).unwrap();
    assert!(host.calls.borrow().is_empty());
}

#[test]
fn a_reset_that_fails_falls_back_to_a_relaunch() {
    let mut host = host_at(100, "aaa");
    host.reset_fails = true;
    let (_dir, store) = leased_then_dropped(&host);
    keep_once(&store, &host, 1).unwrap();
    assert_eq!(*host.calls.borrow(), ["reset tip-1", "launch tip-1"]);
    let pool = store.read().unwrap();
    assert_eq!(pool.slots[0].launches, 2);
    assert_eq!(store.tail("launches.jsonl").last().unwrap()["kind"], "launch");
}

#[test]
fn a_swap_that_relaunched_after_a_reset_counts_as_a_launch() {
    let mut host = host_at(100, "aaa");
    host.swap_relaunches = true;
    let (_dir, store) = leased_then_dropped(&host);
    keep_once(&store, &host, 1).unwrap();
    assert_eq!(*host.calls.borrow(), ["reset tip-1", "swap tip-1", "launch tip-1"]);
}

#[test]
fn a_dropped_copy_that_stopped_is_relaunched() {
    let host = host_at(100, "aaa");
    let (_dir, store) = leased_then_dropped(&host);
    host.stopped.borrow_mut().push("tip-1".into());
    keep_once(&store, &host, 1).unwrap();
    assert_eq!(*host.calls.borrow(), ["launch tip-1"]);
}

#[test]
fn workspace_ids_are_read_from_any_reply_shape() {
    let reply = serde_json::json!({ "value": { "workspaces": [
        { "id": "ws_a", "name": "Home", "screens": [{ "id": "sc_1" }] },
        { "id": "ws_b", "tabs": [{ "id": "tab_1", "workspace": { "id": "ws_b" } }] },
    ]}});
    let mut ids = Vec::new();
    workspace_ids(&reply, &mut ids);
    assert_eq!(ids, ["ws_a", "ws_b"]);
}
