//! Chat metadata through the event journal (always on, R-DURABILITY S3; DESIGN.md 3.3e): a
//! metadata change is a journal record, `session.json` is what a checkpoint writes from it, and a
//! crash at any point leaves the metadata and the log in step.
//!
//! The journal runs on `cmux_journal::SimStorage`; the chat logs are real files whose OS crash
//! follows the syncs that ran (`store/sync_model.rs`).

use super::log_sync::{FAIL_NEXT_LOG_SYNC, NOTE_BEFORE_SYNCS_WAIT};
use super::sync_model;
use super::*;
use cmux_journal::{Crash, SimStorage};
use serde_json::json;
use std::os::unix::fs::PermissionsExt;
use std::sync::Arc;
use std::time::Duration;

const CHAT: &str = "chat-a";
const WAIT: Duration = Duration::from_secs(10);

fn config() -> StoreConfig {
    StoreConfig::default()
}

fn journal_config() -> cmux_journal::Config {
    cmux_journal::Config {
        retry_min: Duration::from_millis(1),
        retry_max: Duration::from_millis(5),
        ..cmux_journal::Config::default()
    }
}

fn open(home: &Path, journal: &SimStorage) -> Box<dyn Store> {
    open_with_journal(&config(), home, Arc::new(journal.clone()), journal_config())
        .unwrap_or_else(|e| panic!("open the store: {e:#}"))
}

/// Opens the store at `home` and returns once its checkpointer went idle: the checkpoint the
/// replay asks for (`JournalStore::open`) has run on its thread. Only a later change wakes it
/// again, one period (30 s) after that change, so the journal keeps the records of the saves
/// that follow until the test's own flush or kill.
fn open_after_replay_checkpoint(home: &Path, journal: &SimStorage) -> Box<dyn Store> {
    open_held_at_idle(home, journal, |idle| {
        idle.recv_timeout(WAIT)
            .unwrap_or_else(|e| panic!("the checkpointer never went idle after the open: {e}"));
    })
}

/// Opens the store at `home` with its checkpointer held once at idle (holding the timer lock),
/// runs `wait_idle` on the hold's arrival, then lets the checkpointer go.
fn open_held_at_idle(
    home: &Path,
    journal: &SimStorage,
    wait_idle: impl FnOnce(&std::sync::mpsc::Receiver<()>),
) -> Box<dyn Store> {
    let (arrived, idle) = std::sync::mpsc::channel();
    let (release, released) = std::sync::mpsc::channel();
    super::journal_store::checkpointer_seams(home, |seams| {
        seams.idle_hold = Some((arrived, released));
    });
    let store = open(home, journal);
    // After the store: a panic in the wait releases before the unwind drops the store.
    let release = super::journal_store::Release::new(release);
    wait_idle(&idle);
    release.now();
    store
}

/// How a body run by `ends_within` ended.
enum Ending {
    Returned,
    /// It panicked, with this payload.
    Panicked(Box<dyn std::any::Any + Send>),
    /// It was still running after the bound: a hang, reported instead of hanging the test.
    Hung,
}

/// Runs `body` on its own thread and returns how it ended within `bound`.
fn ends_within(bound: Duration, body: impl FnOnce() + Send + 'static) -> Ending {
    let (done, ended) = std::sync::mpsc::channel();
    std::thread::spawn(move || {
        let _ = done.send(std::panic::catch_unwind(std::panic::AssertUnwindSafe(body)));
    });
    match ended.recv_timeout(bound) {
        Ok(Ok(())) => Ending::Returned,
        Ok(Err(payload)) => Ending::Panicked(payload),
        Err(_) => Ending::Hung,
    }
}

/// The deliberate panic of the expired wait in
/// `a_wait_that_expires_at_the_idle_hold_fails_instead_of_hanging`, raised with
/// `std::panic::panic_any` so no other panic can pass for it.
struct WaitExpiredAtHold;

/// A panic payload as text, for a verdict's message.
fn panic_text(payload: &(dyn std::any::Any + Send)) -> String {
    if let Some(text) = payload.downcast_ref::<&str>() {
        (*text).to_string()
    } else if let Some(text) = payload.downcast_ref::<String>() {
        text.clone()
    } else if payload.is::<WaitExpiredAtHold>() {
        "WaitExpiredAtHold".to_string()
    } else {
        "a non-text payload".to_string()
    }
}

/// The verdict on the expiring-wait worker (#41816 F1): `Ok` only when it ended in the
/// deliberate `WaitExpiredAtHold` panic after it observed the idle hold. Any panic before the hold
/// (the store's `open`, a hold that never came) or any other panic after it is not the case under
/// test, and a return or a hang fails it too; each `Err` says which.
fn judge_expired_at_hold(hold_seen: bool, ending: Ending) -> Result<(), String> {
    match ending {
        Ending::Hung => Err("it hung: still running after the bound".to_string()),
        Ending::Returned => Err("it returned instead of panicking at the hold".to_string()),
        Ending::Panicked(payload) if !hold_seen => {
            Err(format!("it panicked before the idle hold was observed: {}", panic_text(&*payload)))
        }
        Ending::Panicked(payload) if !payload.is::<WaitExpiredAtHold>() => Err(format!(
            "it panicked after the hold, but not with the deliberate panic: {}",
            panic_text(&*payload)
        )),
        Ending::Panicked(_) => Ok(()),
    }
}

/// #41816 F1: the detector above counts only the deliberate panic after the hold. Before, any
/// panic passed, so a store that failed to open or a hold that never came passed as "fails
/// instead of hanging".
#[test]
fn the_hang_detector_counts_only_the_deliberate_panic_after_the_hold() {
    let deliberate = || Ending::Panicked(Box::new(WaitExpiredAtHold));
    let other = || Ending::Panicked(Box::new("open the store: denied"));
    let cases = [
        ("a panic before the hold", judge_expired_at_hold(false, other())),
        ("the deliberate panic before the hold", judge_expired_at_hold(false, deliberate())),
        ("another panic after the hold", judge_expired_at_hold(true, other())),
        ("a return", judge_expired_at_hold(true, Ending::Returned)),
        ("a hang", judge_expired_at_hold(true, Ending::Hung)),
    ];
    for (case, verdict) in cases {
        assert!(verdict.is_err(), "the hang detector passed {case}");
    }
    assert_eq!(
        judge_expired_at_hold(true, deliberate()),
        Ok(()),
        "the hang detector failed the deliberate panic after the hold"
    );
}

/// #41627 F1: a wait for the idle checkpointer that expires just as the checkpointer reaches its
/// idle hold fails the test; it does not hang it. The checkpointer holds the timer lock in the
/// hold, and the store's drop takes that lock: a release still owed when the unwind drops the
/// store left both waiting on each other forever. Here the wait "expires" (panics) right after
/// the hold arrived, the worst moment.
#[test]
fn a_wait_that_expires_at_the_idle_hold_fails_instead_of_hanging() {
    use std::sync::atomic::{AtomicBool, Ordering};
    let home = tempfile::tempdir().unwrap_or_else(|e| panic!("tempdir: {e}"));
    let journal = SimStorage::new(103);
    let path = home.path().to_path_buf();
    let hold_seen = Arc::new(AtomicBool::new(false));
    let seen = Arc::clone(&hold_seen);
    let ending = ends_within(WAIT * 3, move || {
        let _store = open_held_at_idle(&path, &journal, |idle| {
            idle.recv_timeout(WAIT).unwrap_or_else(|e| panic!("the idle hold never arrived: {e}"));
            seen.store(true, Ordering::SeqCst);
            std::panic::panic_any(WaitExpiredAtHold);
        });
    });
    if let Err(why) = judge_expired_at_hold(hold_seen.load(Ordering::SeqCst), ending) {
        panic!("a wait that expired at the idle hold did not end as intended: {why}");
    }
}

fn meta(id: &str, name: &str, last_seq: u64) -> SessionMeta {
    serde_json::from_value(json!({
        "schema": META_SCHEMA,
        "id": id,
        "name": name,
        "harness": "claude",
        "family": "claude",
        "cwd": "/tmp",
        "status": "idle",
        "createdAt": 1,
        "updatedAt": 1,
        "lastSeq": last_seq,
    }))
    .unwrap_or_else(|e| panic!("a test meta: {e}"))
}

/// A line the daemon logs itself (`Ack`).
fn record(seq: u64, kind: &str) -> EventRecord {
    EventRecord {
        seq,
        at: 1_000 + seq,
        dir: "mux".into(),
        kind: kind.into(),
        msg: json!({ "n": seq }),
        host_seq: None,
    }
}

/// An agent chunk (`Stream`: synced with the next acknowledged record or a second later).
fn chunk(seq: u64) -> EventRecord {
    EventRecord {
        seq,
        at: 1_000 + seq,
        dir: "in".into(),
        kind: "agent_message_chunk".into(),
        msg: json!({ "method": "session/update", "params": { "n": seq } }),
        host_seq: None,
    }
}

fn seqs(store: &dyn Store, id: &str) -> Vec<u64> {
    let events = store.events(id, 0, 10_000).unwrap_or_else(|e| panic!("read {id}: {e:#}"));
    events.iter().map(|record| record.seq).collect()
}

fn session_json(home: &Path, id: &str) -> Option<Value> {
    let bytes = std::fs::read(home.join("sessions").join(id).join("session.json")).ok()?;
    serde_json::from_slice(&bytes).ok()
}

/// E13: the metadata a turn's end saves names the chat's last line. After an OS crash the
/// metadata must never name a line the log lost: on the code before S3, `session.json` was synced
/// at once while the agent's lines waited for the journal's next sync.
#[test]
fn last_seq_never_passes_the_log_after_an_os_crash() {
    let home = tempfile::tempdir().unwrap_or_else(|e| panic!("tempdir: {e}"));
    let journal = SimStorage::new(50);
    let store = open(home.path(), &journal);
    store.save(&meta(CHAT, "chat", 0)).unwrap_or_else(|e| panic!("{e:#}"));
    store.append(CHAT, &record(1, "created")).unwrap_or_else(|e| panic!("{e:#}"));
    assert!(store.wait_durable(WAIT).unwrap_or_else(|e| panic!("{e:#}")), "never durable");
    store.flush().unwrap_or_else(|e| panic!("{e:#}"));
    for seq in 2..=6 {
        store.append(CHAT, &chunk(seq)).unwrap_or_else(|e| panic!("{e:#}"));
    }
    store.save(&meta(CHAT, "chat", 6)).unwrap_or_else(|e| panic!("{e:#}"));
    // An OS crash now, before the journal's next sync.
    let crashed = journal.restart(Crash::Os);
    drop(store);
    sync_model::os_crash(&home.path().join("sessions"));
    let store = open(home.path(), &crashed);
    let last_line = seqs(store.as_ref(), CHAT).last().copied().unwrap_or(0);
    let last_seq = store
        .load(CHAT)
        .unwrap_or_else(|e| panic!("{e:#}"))
        .unwrap_or_else(|| panic!("the chat is gone"))
        .last_seq;
    assert!(
        last_seq <= last_line,
        "the metadata names line {last_seq}, the log ends at {last_line}"
    );
}

/// A metadata change does not write `session.json` on the request path (no file sync per
/// change): the store answers with the change at once, and the next checkpoint writes the file.
#[test]
fn a_metadata_change_is_written_to_session_json_by_the_checkpoint() {
    let home = tempfile::tempdir().unwrap_or_else(|e| panic!("tempdir: {e}"));
    let journal = SimStorage::new(52);
    let store = open(home.path(), &journal);
    store.save(&meta(CHAT, "before", 0)).unwrap_or_else(|e| panic!("{e:#}"));
    store.flush().unwrap_or_else(|e| panic!("{e:#}"));
    store.save(&meta(CHAT, "after", 0)).unwrap_or_else(|e| panic!("{e:#}"));
    let on_disk = session_json(home.path(), CHAT).map(|value| value["name"].clone());
    assert_eq!(on_disk, Some(json!("before")), "session.json was written on the request path");
    let loaded = store.load(CHAT).unwrap_or_else(|e| panic!("{e:#}")).map(|meta| meta.name);
    assert_eq!(loaded.as_deref(), Some("after"), "a read missed a change before its checkpoint");
    let listed: Vec<String> = store
        .list()
        .unwrap_or_else(|e| panic!("{e:#}"))
        .into_iter()
        .filter(|meta| meta.id == CHAT)
        .map(|meta| meta.name)
        .collect();
    assert_eq!(listed, vec!["after".to_owned()], "the list missed a change before its checkpoint");
    store.flush().unwrap_or_else(|e| panic!("{e:#}"));
    let on_disk = session_json(home.path(), CHAT).map(|value| value["name"].clone());
    assert_eq!(on_disk, Some(json!("after")), "the checkpoint did not write session.json");
}

/// A chat made before the checkpoint and deleted is not made again by a replay, even when the
/// crash took its `forget` back (the delete was not acknowledged; S2's rule for folders).
#[test]
fn a_chat_made_before_the_checkpoint_and_deleted_is_not_made_again() {
    let home = tempfile::tempdir().unwrap_or_else(|e| panic!("tempdir: {e}"));
    let journal = SimStorage::new(53);
    let store = open(home.path(), &journal);
    store.save(&meta(CHAT, "chat", 0)).unwrap_or_else(|e| panic!("{e:#}"));
    store.flush().unwrap_or_else(|e| panic!("{e:#}"));
    store.save(&meta(CHAT, "renamed", 0)).unwrap_or_else(|e| panic!("{e:#}"));
    assert!(store.wait_durable(WAIT).unwrap_or_else(|e| panic!("{e:#}")), "never durable");
    journal.set_sync_delay(Duration::from_secs(2));
    // The writer is in chat-b's 2 s sync: the `forget` waits in memory.
    store.append("chat-b", &record(1, "created")).unwrap_or_else(|e| panic!("{e:#}"));
    std::thread::sleep(Duration::from_millis(300));
    store.delete(CHAT).unwrap_or_else(|e| panic!("{e:#}"));
    // A kill now: the folder is gone and the `forget` record is lost.
    let killed = journal.restart(Crash::Process);
    killed.set_sync_delay(Duration::ZERO);
    drop(store);
    let store = open(home.path(), &killed);
    assert!(
        store.load(CHAT).unwrap_or_else(|e| panic!("{e:#}")).is_none(),
        "a deleted chat came back"
    );
    assert!(!home.path().join("sessions").join(CHAT).exists(), "the replay made the folder again");
}

/// A checkpoint writes a metadata image only once its record is durable (it waits for the
/// journal's sync on its own thread), and the replay never writes an older image over a newer
/// `session.json`.
#[test]
fn the_replay_never_writes_an_older_image_over_session_json() {
    let home = tempfile::tempdir().unwrap_or_else(|e| panic!("tempdir: {e}"));
    let journal = SimStorage::new(54);
    let store = open(home.path(), &journal);
    store.save(&meta(CHAT, "one", 0)).unwrap_or_else(|e| panic!("{e:#}"));
    assert!(store.wait_durable(WAIT).unwrap_or_else(|e| panic!("{e:#}")), "never durable");
    store.flush().unwrap_or_else(|e| panic!("{e:#}"));
    journal.set_sync_delay(Duration::from_secs(1));
    // The writer takes "two" into a 1 s sync; "three" waits for the next one.
    store.save(&meta(CHAT, "two", 0)).unwrap_or_else(|e| panic!("{e:#}"));
    std::thread::sleep(Duration::from_millis(300));
    store.save(&meta(CHAT, "three", 0)).unwrap_or_else(|e| panic!("{e:#}"));
    // The checkpoint waits until "three" is durable, then writes it.
    store.flush().unwrap_or_else(|e| panic!("{e:#}"));
    let crashed = journal.restart(Crash::Os);
    crashed.set_sync_delay(Duration::ZERO);
    drop(store);
    let store = open(home.path(), &crashed);
    let name = store.load(CHAT).unwrap_or_else(|e| panic!("{e:#}")).map(|meta| meta.name);
    assert_eq!(name.as_deref(), Some("three"), "the replay wrote an older image over a newer one");
}

// ---------------------------------------------------------------- folders handed out of the store

/// Code outside the store moves chat folders directly (`hub/transfer_in.rs` puts the live folder
/// aside and installs a transferred chat in its place). The image the store holds for the old
/// folder must never land in the new one: not in a read, not at the checkpoint, not in a replay.
#[test]
fn a_folder_replaced_outside_the_store_keeps_its_own_metadata() {
    let home = tempfile::tempdir().unwrap_or_else(|e| panic!("tempdir: {e}"));
    let journal = SimStorage::new(55);
    let store = open(home.path(), &journal);
    store.save(&meta(CHAT, "old", 0)).unwrap_or_else(|e| panic!("{e:#}"));
    store.flush().unwrap_or_else(|e| panic!("{e:#}"));
    store.save(&meta(CHAT, "old-renamed", 0)).unwrap_or_else(|e| panic!("{e:#}"));
    assert!(store.wait_durable(WAIT).unwrap_or_else(|e| panic!("{e:#}")), "never durable");
    // A transfer's swap: the live folder aside, the transferred chat in its place.
    let sessions = home.path().join("sessions");
    std::fs::rename(sessions.join(CHAT), sessions.join(format!(".{CHAT}.replacement-backup")))
        .unwrap_or_else(|e| panic!("{e}"));
    std::fs::create_dir(sessions.join(CHAT)).unwrap_or_else(|e| panic!("{e}"));
    let transferred =
        serde_json::to_vec_pretty(&meta(CHAT, "transferred", 0)).unwrap_or_else(|e| panic!("{e}"));
    std::fs::write(sessions.join(CHAT).join("session.json"), transferred)
        .unwrap_or_else(|e| panic!("{e}"));
    let name = |store: &dyn Store| {
        store.load(CHAT).unwrap_or_else(|e| panic!("{e:#}")).map(|meta| meta.name)
    };
    assert_eq!(
        name(store.as_ref()).as_deref(),
        Some("transferred"),
        "a read saw the old folder's image"
    );
    store.flush().unwrap_or_else(|e| panic!("{e:#}"));
    let on_disk = session_json(home.path(), CHAT).map(|value| value["name"].clone());
    assert_eq!(
        on_disk,
        Some(json!("transferred")),
        "the checkpoint wrote the old image into the new folder"
    );
    let crashed = journal.restart(Crash::Process);
    drop(store);
    let store = open(home.path(), &crashed);
    assert_eq!(
        name(store.as_ref()).as_deref(),
        Some("transferred"),
        "the replay wrote the old image into the new folder"
    );
}

/// The same swap, then a kill before any checkpoint: the replay must not write the old folder's
/// journaled image into the folder that replaced it.
#[test]
fn a_replay_never_writes_an_image_into_a_folder_replaced_since() {
    let home = tempfile::tempdir().unwrap_or_else(|e| panic!("tempdir: {e}"));
    let journal = SimStorage::new(59);
    let store = open(home.path(), &journal);
    store.save(&meta(CHAT, "old", 0)).unwrap_or_else(|e| panic!("{e:#}"));
    store.flush().unwrap_or_else(|e| panic!("{e:#}"));
    store.save(&meta(CHAT, "old-renamed", 0)).unwrap_or_else(|e| panic!("{e:#}"));
    assert!(store.wait_durable(WAIT).unwrap_or_else(|e| panic!("{e:#}")), "never durable");
    let sessions = home.path().join("sessions");
    std::fs::rename(sessions.join(CHAT), sessions.join(format!(".{CHAT}.replacement-backup")))
        .unwrap_or_else(|e| panic!("{e}"));
    std::fs::create_dir(sessions.join(CHAT)).unwrap_or_else(|e| panic!("{e}"));
    let transferred =
        serde_json::to_vec_pretty(&meta(CHAT, "transferred", 0)).unwrap_or_else(|e| panic!("{e}"));
    std::fs::write(sessions.join(CHAT).join("session.json"), transferred)
        .unwrap_or_else(|e| panic!("{e}"));
    let killed = journal.restart(Crash::Process);
    drop(store);
    let store = open(home.path(), &killed);
    let name = store.load(CHAT).unwrap_or_else(|e| panic!("{e:#}")).map(|meta| meta.name);
    assert_eq!(
        name.as_deref(),
        Some("transferred"),
        "the replay wrote the old image into the new folder"
    );
}

/// `session_dir` hands the chat's folder to code that reads its files directly: its
/// `session.json` is current then.
#[test]
fn session_dir_hands_out_a_folder_whose_metadata_is_written() {
    let home = tempfile::tempdir().unwrap_or_else(|e| panic!("tempdir: {e}"));
    let journal = SimStorage::new(56);
    let store = open(home.path(), &journal);
    store.save(&meta(CHAT, "before", 0)).unwrap_or_else(|e| panic!("{e:#}"));
    store.flush().unwrap_or_else(|e| panic!("{e:#}"));
    store.save(&meta(CHAT, "after", 0)).unwrap_or_else(|e| panic!("{e:#}"));
    let dir = store.session_dir(CHAT).unwrap_or_else(|| panic!("no session folder"));
    let bytes = std::fs::read(dir.join("session.json")).unwrap_or_else(|e| panic!("{e}"));
    let value: Value = serde_json::from_slice(&bytes).unwrap_or_else(|e| panic!("{e}"));
    assert_eq!(value["name"], json!("after"), "session_dir handed out a stale session.json");
}

/// `flush_session` makes the chat's log and metadata durable on disk (`Store::flush_session`).
#[test]
fn flush_session_writes_the_chats_metadata() {
    let home = tempfile::tempdir().unwrap_or_else(|e| panic!("tempdir: {e}"));
    let journal = SimStorage::new(57);
    let store = open(home.path(), &journal);
    store.save(&meta(CHAT, "before", 0)).unwrap_or_else(|e| panic!("{e:#}"));
    store.flush().unwrap_or_else(|e| panic!("{e:#}"));
    store.save(&meta(CHAT, "after", 1)).unwrap_or_else(|e| panic!("{e:#}"));
    store.append(CHAT, &record(1, "created")).unwrap_or_else(|e| panic!("{e:#}"));
    store.flush_session(CHAT).unwrap_or_else(|e| panic!("{e:#}"));
    let on_disk = session_json(home.path(), CHAT).map(|value| value["name"].clone());
    assert_eq!(on_disk, Some(json!("after")), "flush_session left the metadata in memory");
}

/// A folder that code outside the store removed is not made again by the checkpoint (S2's rule:
/// recovery and projection never make a folder that is gone).
#[test]
fn the_checkpoint_never_makes_a_folder_removed_outside_the_store_again() {
    let home = tempfile::tempdir().unwrap_or_else(|e| panic!("tempdir: {e}"));
    let journal = SimStorage::new(58);
    let store = open(home.path(), &journal);
    store.save(&meta(CHAT, "chat", 0)).unwrap_or_else(|e| panic!("{e:#}"));
    store.flush().unwrap_or_else(|e| panic!("{e:#}"));
    store.save(&meta(CHAT, "renamed", 0)).unwrap_or_else(|e| panic!("{e:#}"));
    let dir = home.path().join("sessions").join(CHAT);
    std::fs::remove_dir_all(&dir).unwrap_or_else(|e| panic!("{e}"));
    store.flush().unwrap_or_else(|e| panic!("{e:#}"));
    assert!(!dir.exists(), "the checkpoint made a removed folder again");
    assert!(
        store.load(CHAT).unwrap_or_else(|e| panic!("{e:#}")).is_none(),
        "a removed chat still reads"
    );
}

// ---------------------------------------------------------------- the open's syncs

/// An open that replays many chats flushes the drive's cache a bounded number of times, not a
/// few times per chat: on macOS each flush (`F_FULLFSYNC`) costs milliseconds, and at 29 ms per
/// replayed chat (fleet ead05e82, aws-m4pro-5) an open after a kill with 300 active chats took
/// 8.8 s, past the daemon's 8 s start budget. Every file is still made durable (the order of the
/// writes is kept with a barrier sync, and one full flush ends the open).
#[test]
fn an_open_that_replays_many_chats_flushes_the_drive_a_bounded_number_of_times() {
    use super::log_sync::THREAD_FULL_SYNCS;
    let home = tempfile::tempdir().unwrap_or_else(|e| panic!("tempdir: {e}"));
    let journal = SimStorage::new(70);
    let store = open(home.path(), &journal);
    let chats = 40;
    for chat in 0..chats {
        let id = format!("chat-{chat}");
        store.save(&meta(&id, "chat", 0)).unwrap_or_else(|e| panic!("{e:#}"));
        store.append(&id, &record(1, "created")).unwrap_or_else(|e| panic!("{e:#}"));
    }
    assert!(store.wait_durable(WAIT).unwrap_or_else(|e| panic!("{e:#}")), "never durable");
    store.flush().unwrap_or_else(|e| panic!("{e:#}"));
    for chat in 0..chats {
        let id = format!("chat-{chat}");
        store.append(&id, &record(2, "queued")).unwrap_or_else(|e| panic!("{e:#}"));
        store.save(&meta(&id, "renamed", 2)).unwrap_or_else(|e| panic!("{e:#}"));
    }
    assert!(store.wait_durable(WAIT).unwrap_or_else(|e| panic!("{e:#}")), "never durable");
    let killed = journal.restart(Crash::Process);
    drop(store);
    let before = THREAD_FULL_SYNCS.with(std::cell::Cell::get);
    let store = open(home.path(), &killed);
    let flushes = THREAD_FULL_SYNCS.with(std::cell::Cell::get).saturating_sub(before);
    for chat in 0..chats {
        let id = format!("chat-{chat}");
        assert_eq!(seqs(store.as_ref(), &id), vec![1, 2], "{id} lost a line");
    }
    assert!(
        flushes <= 8,
        "the open flushed the drive {flushes} times for {chats} replayed chats (one or two per open, not per chat)"
    );
}

/// The open after a kill syncs nothing per replayed chat before it returns (the daemon binds its
/// socket after it): the log already holds the dead daemon's lines, only the checkpoint needs them
/// durable, and the checkpoint runs on its own thread after the start. At about 8 ordered syncs
/// per chat, an open with 300 chats took 6.1 s on an owned Mac (fleet 59175d6b, 2 ms a sync
/// under load). Every acknowledged line still survives an OS crash after the checkpoint.
#[test]
fn an_open_after_a_kill_syncs_nothing_per_chat_and_the_checkpoint_makes_it_durable() {
    use super::log_sync::ALL_SYNCS;
    let home = tempfile::tempdir().unwrap_or_else(|e| panic!("tempdir: {e}"));
    let journal = SimStorage::new(71);
    let store = open(home.path(), &journal);
    let chats = 40;
    for chat in 0..chats {
        let id = format!("chat-{chat}");
        store.save(&meta(&id, "chat", 0)).unwrap_or_else(|e| panic!("{e:#}"));
        store.append(&id, &record(1, "created")).unwrap_or_else(|e| panic!("{e:#}"));
    }
    assert!(store.wait_durable(WAIT).unwrap_or_else(|e| panic!("{e:#}")), "never durable");
    store.flush().unwrap_or_else(|e| panic!("{e:#}"));
    for chat in 0..chats {
        let id = format!("chat-{chat}");
        store.append(&id, &record(2, "queued")).unwrap_or_else(|e| panic!("{e:#}"));
        store.save(&meta(&id, "renamed", 2)).unwrap_or_else(|e| panic!("{e:#}"));
    }
    assert!(store.wait_durable(WAIT).unwrap_or_else(|e| panic!("{e:#}")), "never durable");
    let killed = journal.restart(Crash::Process);
    drop(store);
    // This thread's syncs: the open's own (the daemon binds its socket on this thread after it).
    let before = ALL_SYNCS.with(std::cell::Cell::get);
    let store = open(home.path(), &killed);
    let syncs = ALL_SYNCS.with(std::cell::Cell::get).saturating_sub(before);
    for chat in 0..chats {
        let id = format!("chat-{chat}");
        assert_eq!(seqs(store.as_ref(), &id), vec![1, 2], "{id} lost a line");
        let name = store.load(&id).unwrap_or_else(|e| panic!("{e:#}")).map(|meta| meta.name);
        assert_eq!(name.as_deref(), Some("renamed"), "{id} lost its metadata");
    }
    assert!(
        syncs <= 4,
        "the open synced {syncs} times for {chats} replayed chats before it returned"
    );
    // The checkpoint (a timer on its own thread; here at once) makes it all durable.
    store.flush().unwrap_or_else(|e| panic!("{e:#}"));
    let crashed = killed.restart(Crash::Os);
    drop(store);
    sync_model::os_crash(&home.path().join("sessions"));
    let store = open(home.path(), &crashed);
    for chat in 0..chats {
        let id = format!("chat-{chat}");
        assert_eq!(seqs(store.as_ref(), &id), vec![1, 2], "{id} lost a line in the OS crash");
    }
}

/// The shutdown's last checkpoint holds the home lock, and the next daemon waits for it. Every chat
/// that stops at the shutdown saves its metadata: on the code before, the seal wrote each image to
/// its `session.json` (two syncs each), one after another, and the god bench's 523 chats held the
/// home 16 s past its deadline; a new line in each chat's log was one more sync each. Its syncs
/// are now as many for 40 chats as for one; the journal holds the lines and the images, and the
/// next open has every change, after an OS crash too.
#[test]
fn the_seal_writes_no_metadata_image_and_the_next_open_has_every_change() {
    use super::log_sync::ALL_SYNCS;
    let home = tempfile::tempdir().unwrap_or_else(|e| panic!("tempdir: {e}"));
    let journal = SimStorage::new(73);
    let store = open(home.path(), &journal);
    let chats = 40;
    for chat in 0..chats {
        let id = format!("chat-{chat}");
        store.save(&meta(&id, "before", 0)).unwrap_or_else(|e| panic!("{e:#}"));
        store.append(&id, &record(1, "created")).unwrap_or_else(|e| panic!("{e:#}"));
    }
    assert!(store.wait_durable(WAIT).unwrap_or_else(|e| panic!("{e:#}")), "never durable");
    store.flush().unwrap_or_else(|e| panic!("{e:#}"));
    // The shutdown: each chat stops and saves its metadata, then the seal.
    for chat in 0..chats {
        let id = format!("chat-{chat}");
        store.append(&id, &record(2, "stopped")).unwrap_or_else(|e| panic!("{e:#}"));
        store.save(&meta(&id, "after", 2)).unwrap_or_else(|e| panic!("{e:#}"));
    }
    let before = ALL_SYNCS.with(std::cell::Cell::get);
    store.seal();
    let syncs = ALL_SYNCS.with(std::cell::Cell::get).saturating_sub(before);
    assert!(
        syncs <= chats / 4,
        "the seal synced {syncs} times for {chats} chats: it wrote their metadata images"
    );
    // `persist_for_handoff`'s flush after the seal: the logs are durable, nothing undone.
    store.flush().unwrap_or_else(|e| panic!("the flush after the seal failed: {e:#}"));
    for chat in 0..chats {
        let id = format!("chat-{chat}");
        let on_disk = session_json(home.path(), &id).map(|value| value["name"].clone());
        assert_eq!(on_disk, Some(json!("before")), "the seal wrote the image of {id}");
    }
    // The next daemon, then an OS crash before its checkpoint ever ran.
    let crashed = journal.restart(Crash::Os);
    drop(store);
    sync_model::os_crash(&home.path().join("sessions"));
    let store = open(home.path(), &crashed);
    for chat in 0..chats {
        let id = format!("chat-{chat}");
        assert_eq!(seqs(store.as_ref(), &id), vec![1, 2], "{id} lost a line");
        let name = store.load(&id).unwrap_or_else(|e| panic!("{e:#}")).map(|meta| meta.name);
        assert_eq!(name.as_deref(), Some("after"), "{id} lost the change it saved at the shutdown");
    }
    // Its checkpoint writes the images the seal left.
    store.flush().unwrap_or_else(|e| panic!("{e:#}"));
    for chat in 0..chats {
        let id = format!("chat-{chat}");
        let on_disk = session_json(home.path(), &id).map(|value| value["name"].clone());
        assert_eq!(on_disk, Some(json!("after")), "the next checkpoint did not write {id}");
    }
}

// ---------------------------------------------------------------- review of #35483 (F1 to F4)

/// F1 (review of #35483): the metadata twin of S2's finding 1a (lines an older build wrote). A
/// kill; an older build (no event journal: a plain `LocalStore`, as a downgrade runs) starts on
/// the home, does not replay this journal and renames the chat in `session.json`; this build
/// starts again. The replay must not write the journal's older image over that change.
#[test]
fn metadata_an_older_build_wrote_after_a_kill_survives_the_replay() {
    let home = tempfile::tempdir().unwrap_or_else(|e| panic!("tempdir: {e}"));
    let journal = SimStorage::new(60);
    let store = open(home.path(), &journal);
    store.save(&meta(CHAT, "one", 0)).unwrap_or_else(|e| panic!("{e:#}"));
    store.append(CHAT, &record(1, "created")).unwrap_or_else(|e| panic!("{e:#}"));
    store.flush().unwrap_or_else(|e| panic!("{e:#}"));
    store.save(&meta(CHAT, "two", 1)).unwrap_or_else(|e| panic!("{e:#}"));
    assert!(store.wait_durable(WAIT).unwrap_or_else(|e| panic!("{e:#}")), "never durable");
    let killed = journal.restart(Crash::Process);
    drop(store);
    let older = LocalStore::new(home.path().join("sessions"), config().segment_bytes)
        .unwrap_or_else(|e| panic!("open the store as an older build: {e:#}"));
    older.save(&meta(CHAT, "three", 1)).unwrap_or_else(|e| panic!("{e:#}"));
    drop(older);
    let store = open(home.path(), &killed);
    let name = store.load(CHAT).unwrap_or_else(|e| panic!("{e:#}")).map(|meta| meta.name);
    assert_eq!(
        name.as_deref(),
        Some("three"),
        "the replay wrote the journal's older image over a change an older build made"
    );
}

/// F1, a delete: a chat made after the checkpoint, a kill, an older build (no event journal)
/// that deletes the chat. The next start must not make the chat again from its journaled records.
#[test]
fn a_chat_an_older_build_deleted_after_a_kill_is_not_made_again() {
    let home = tempfile::tempdir().unwrap_or_else(|e| panic!("tempdir: {e}"));
    let journal = SimStorage::new(63);
    let store = open(home.path(), &journal);
    store.save(&meta("chat-old", "old", 0)).unwrap_or_else(|e| panic!("{e:#}"));
    store.flush().unwrap_or_else(|e| panic!("{e:#}"));
    store.save(&meta(CHAT, "new", 0)).unwrap_or_else(|e| panic!("{e:#}"));
    store.append(CHAT, &record(1, "created")).unwrap_or_else(|e| panic!("{e:#}"));
    store.save(&meta(CHAT, "new", 1)).unwrap_or_else(|e| panic!("{e:#}"));
    assert!(store.wait_durable(WAIT).unwrap_or_else(|e| panic!("{e:#}")), "never durable");
    let killed = journal.restart(Crash::Process);
    drop(store);
    let older = LocalStore::new(home.path().join("sessions"), config().segment_bytes)
        .unwrap_or_else(|e| panic!("open the store as an older build: {e:#}"));
    older.delete(CHAT).unwrap_or_else(|e| panic!("{e:#}"));
    drop(older);
    let store = open(home.path(), &killed);
    assert!(
        store.load(CHAT).unwrap_or_else(|e| panic!("{e:#}")).is_none(),
        "a chat an older build deleted came back"
    );
    assert!(
        !home.path().join("sessions").join(CHAT).exists(),
        "the replay made the folder of a chat an older build deleted again"
    );
}

/// F2: a `session_dir` (or `flush_session`) that read a chat's overlay image before a checkpoint
/// wrote a newer one must not write its older image over the newer file. It reads "one"; "two"
/// is saved, made durable and checkpointed; "three" is saved and stays in memory; then the late
/// write runs. A kill that loses "three" must keep the acknowledged "two".
#[test]
fn a_late_settle_never_writes_an_older_image_over_a_checkpointed_one() {
    const SETTLED: &str = "chat-settled";
    let home = tempfile::tempdir().unwrap_or_else(|e| panic!("tempdir: {e}"));
    let journal = SimStorage::new(61);
    let store: Arc<dyn Store> = Arc::from(open(home.path(), &journal));
    store.save(&meta(SETTLED, "one", 0)).unwrap_or_else(|e| panic!("{e:#}"));
    assert!(store.wait_durable(WAIT).unwrap_or_else(|e| panic!("{e:#}")), "never durable");
    let (arrived_tx, arrived) = std::sync::mpsc::channel();
    let (release, release_rx) = std::sync::mpsc::channel();
    let hold = super::journal_store::on_settle_hold(SETTLED, arrived_tx, release_rx);
    let late = {
        let store = Arc::clone(&store);
        std::thread::spawn(move || store.session_dir(SETTLED))
    };
    arrived.recv_timeout(WAIT).unwrap_or_else(|e| panic!("the settle never read its image: {e}"));
    store.save(&meta(SETTLED, "two", 0)).unwrap_or_else(|e| panic!("{e:#}"));
    assert!(store.wait_durable(WAIT).unwrap_or_else(|e| panic!("{e:#}")), "never durable");
    store.flush().unwrap_or_else(|e| panic!("{e:#}"));
    journal.set_sync_delay(Duration::from_secs(2));
    // The writer is in chat-b's 2 s sync: "three" waits in memory.
    store.append("chat-b", &record(1, "created")).unwrap_or_else(|e| panic!("{e:#}"));
    std::thread::sleep(Duration::from_millis(300));
    store.save(&meta(SETTLED, "three", 0)).unwrap_or_else(|e| panic!("{e:#}"));
    release.send(()).unwrap_or_else(|e| panic!("{e}"));
    let _dir = late.join().unwrap_or_else(|_| panic!("the late settle panicked"));
    drop(hold);
    // A kill now: "three" is lost, "two" was acknowledged.
    let killed = journal.restart(Crash::Process);
    killed.set_sync_delay(Duration::ZERO);
    drop(store);
    let store = open(home.path(), &killed);
    let name = store.load(SETTLED).unwrap_or_else(|e| panic!("{e:#}")).map(|meta| meta.name);
    assert_eq!(
        name.as_deref(),
        Some("two"),
        "a late settle wrote an older image over an acknowledged one"
    );
}

/// F3: a checkpoint that writes a chat's `session.json` and then fails to sync the chat's folder
/// (the rename may be lost in an OS crash) freezes, as a failed log sync does, and keeps the
/// record: the store asks the daemon to stop, and the restart writes the image again.
#[test]
fn a_failed_folder_sync_after_a_metadata_write_freezes_the_checkpoint() {
    let home = tempfile::tempdir().unwrap_or_else(|e| panic!("tempdir: {e}"));
    let journal = SimStorage::new(64);
    let store = open(home.path(), &journal);
    store.save(&meta(CHAT, "before", 0)).unwrap_or_else(|e| panic!("{e:#}"));
    store.flush().unwrap_or_else(|e| panic!("{e:#}"));
    // A draft change: a `meta` record and no log line.
    store.save(&meta(CHAT, "after", 0)).unwrap_or_else(|e| panic!("{e:#}"));
    let folder = home.path().join("sessions").join(CHAT);
    super::log_sync::FAIL_DIR_SYNC.with(|fail| *fail.borrow_mut() = Some(folder));
    let failed = store.flush();
    super::log_sync::FAIL_DIR_SYNC.with(|fail| *fail.borrow_mut() = None);
    assert!(failed.is_err(), "the checkpoint went on past a failed sync of a session.json folder");
    assert!(store.flush().is_err(), "a checkpoint after a failed folder sync went ahead");
    let reason = store.stop_reason().and_then(|reason| reason.borrow().clone());
    assert!(reason.is_some(), "the store did not ask the daemon to stop");
    let killed = journal.restart(Crash::Process);
    drop(store);
    let store = open(home.path(), &killed);
    let name = store.load(CHAT).unwrap_or_else(|e| panic!("{e:#}")).map(|meta| meta.name);
    assert_eq!(name.as_deref(), Some("after"), "the restart lost the image of a frozen checkpoint");
}

/// F4: a chat made after the last checkpoint and deleted by code no client waits for (a purge),
/// then a kill before the group commit takes the `forget`: the next start must not make the chat
/// again from its `created` record.
#[test]
fn a_chat_made_after_the_checkpoint_and_deleted_is_not_made_again() {
    let home = tempfile::tempdir().unwrap_or_else(|e| panic!("tempdir: {e}"));
    let journal = SimStorage::new(62);
    let store = open(home.path(), &journal);
    store.save(&meta("chat-old", "old", 0)).unwrap_or_else(|e| panic!("{e:#}"));
    store.flush().unwrap_or_else(|e| panic!("{e:#}"));
    store.save(&meta(CHAT, "new", 0)).unwrap_or_else(|e| panic!("{e:#}"));
    store.append(CHAT, &record(1, "created")).unwrap_or_else(|e| panic!("{e:#}"));
    store.save(&meta(CHAT, "new", 1)).unwrap_or_else(|e| panic!("{e:#}"));
    assert!(store.wait_durable(WAIT).unwrap_or_else(|e| panic!("{e:#}")), "never durable");
    journal.set_sync_delay(Duration::from_secs(2));
    // The writer is in chat-b's 2 s sync: the `forget` waits in memory.
    store.append("chat-b", &record(1, "created")).unwrap_or_else(|e| panic!("{e:#}"));
    std::thread::sleep(Duration::from_millis(300));
    store.delete(CHAT).unwrap_or_else(|e| panic!("{e:#}"));
    let killed = journal.restart(Crash::Process);
    killed.set_sync_delay(Duration::ZERO);
    drop(store);
    let store = open(home.path(), &killed);
    assert!(
        store.load(CHAT).unwrap_or_else(|e| panic!("{e:#}")).is_none(),
        "a deleted chat came back"
    );
    assert!(
        !home.path().join("sessions").join(CHAT).exists(),
        "the replay made a deleted chat's folder again"
    );
    assert!(
        !store.list().unwrap_or_else(|e| panic!("{e:#}")).iter().any(|meta| meta.id == CHAT),
        "a deleted chat is listed"
    );
}

/// F4 and F1 at the root (review of #35483): the replay never makes a chat's folder again, so a
/// chat removed by any path (a purge, a run without the journal, the transfer recovery) stays
/// removed. That holds only if an OS crash can never take back the folder of a chat a client was
/// told about: a new chat's first record is acknowledged (the durability the outbound gate waits
/// for) only once its folder's entry in `sessions/` is synced too. The model keeps what each
/// folder's last sync held (`sync_model::os_crash_folders`).
#[test]
fn a_new_chat_is_acknowledged_only_once_its_folder_is_durable() {
    let home = tempfile::tempdir().unwrap_or_else(|e| panic!("tempdir: {e}"));
    let journal = SimStorage::new(65);
    let store = open(home.path(), &journal);
    store.save(&meta("chat-old", "old", 0)).unwrap_or_else(|e| panic!("{e:#}"));
    store.flush().unwrap_or_else(|e| panic!("{e:#}"));
    store.save(&meta(CHAT, "new", 0)).unwrap_or_else(|e| panic!("{e:#}"));
    store.append(CHAT, &record(1, "created")).unwrap_or_else(|e| panic!("{e:#}"));
    store.save(&meta(CHAT, "new", 1)).unwrap_or_else(|e| panic!("{e:#}"));
    let durability = store.durability().unwrap_or_else(|| panic!("no durability"));
    let acked = durability.acked.load(std::sync::atomic::Ordering::SeqCst);
    let deadline = std::time::Instant::now() + WAIT;
    while *durability.durable.borrow() < acked {
        assert!(std::time::Instant::now() < deadline, "the chat's records never became durable");
        std::thread::sleep(Duration::from_millis(5));
    }
    let sessions = home.path().join("sessions");
    assert!(
        sync_model::folder_keeps(&sessions, CHAT),
        "the new chat was acknowledged while an OS crash could still take back its folder"
    );
    let crashed = journal.restart(Crash::Os);
    drop(store);
    sync_model::os_crash(&sessions);
    sync_model::os_crash_folders(&sessions);
    let store = open(home.path(), &crashed);
    let loaded = store.load(CHAT).unwrap_or_else(|e| panic!("{e:#}"));
    assert_eq!(
        loaded.map(|meta| (meta.name, meta.last_seq)),
        Some(("new".to_owned(), 1)),
        "an acknowledged chat was lost in an OS crash"
    );
    assert_eq!(seqs(store.as_ref(), CHAT), vec![1]);
}

/// Review of #35483, P3 1: a caller that needs only a chat's folder path (an agent's start, a
/// fixed id's check under the hub's sessions lock) never waits for the journal or the disk; only
/// `session_dir`, for code that reads or moves the chat's files, writes its metadata first.
#[test]
fn session_path_never_waits_for_the_journal() {
    let home = tempfile::tempdir().unwrap_or_else(|e| panic!("tempdir: {e}"));
    let journal = SimStorage::new(66);
    let store = open(home.path(), &journal);
    store.save(&meta(CHAT, "one", 0)).unwrap_or_else(|e| panic!("{e:#}"));
    assert!(store.wait_durable(WAIT).unwrap_or_else(|e| panic!("{e:#}")), "never durable");
    store.flush().unwrap_or_else(|e| panic!("{e:#}"));
    journal.set_sync_delay(Duration::from_secs(2));
    // The writer takes "two" into a 2 s sync.
    store.save(&meta(CHAT, "two", 0)).unwrap_or_else(|e| panic!("{e:#}"));
    let started = std::time::Instant::now();
    let path = store.session_path(CHAT);
    let took = started.elapsed();
    assert_eq!(path, Some(home.path().join("sessions").join(CHAT)));
    assert!(
        took < Duration::from_millis(500),
        "session_path waited {took:?} for the journal and the disk"
    );
    journal.set_sync_delay(Duration::ZERO);
}

// ---------------------------------------------------------------- review of #35562 (the hold)

/// Makes `id`'s first log segment a link to a copy of itself: the store never follows one, so the
/// chat's repair fails at every open (as `one_chat_that_cannot_be_repaired_does_not_stop_the_open`).
fn link_first_segment(home: &Path, id: &str) {
    let segment = home.join("sessions").join(id).join("events").join("000001.ndjson");
    let copy = home.join(format!("{id}-elsewhere.ndjson"));
    std::fs::copy(&segment, &copy).unwrap_or_else(|e| panic!("{e}"));
    std::fs::remove_file(&segment).unwrap_or_else(|e| panic!("{e}"));
    std::os::unix::fs::symlink(&copy, &segment).unwrap_or_else(|e| panic!("{e}"));
}

/// F1 of the review of #35562 (its test): after a failed repair, a checkpoint still writes only
/// metadata images whose records are durable (the file never holds an image a crash can take
/// back, and its `journalLsn` never names a record the journal can lose and give out again).
#[test]
fn a_checkpoint_after_a_failed_repair_writes_only_durable_images() {
    let home = tempfile::tempdir().unwrap_or_else(|e| panic!("tempdir: {e}"));
    let journal = SimStorage::new(70);
    let store = open(home.path(), &journal);
    store.append("chat-b", &record(1, "created")).unwrap_or_else(|e| panic!("{e:#}"));
    assert!(store.wait_durable(WAIT).unwrap_or_else(|e| panic!("{e:#}")), "never durable");
    store.flush().unwrap_or_else(|e| panic!("{e:#}"));
    store.append("chat-b", &record(2, "queued")).unwrap_or_else(|e| panic!("{e:#}"));
    assert!(store.wait_durable(WAIT).unwrap_or_else(|e| panic!("{e:#}")), "never durable");
    // A kill: chat-b's line 2 is past the checkpoint, and its repair fails at the next open.
    let killed = journal.restart(Crash::Process);
    drop(store);
    link_first_segment(home.path(), "chat-b");
    let store = open(home.path(), &killed);
    // A metadata change whose record waits in a 2 s sync, then a checkpoint.
    killed.set_sync_delay(Duration::from_secs(2));
    store.save(&meta(CHAT, "after", 0)).unwrap_or_else(|e| panic!("{e:#}"));
    store.flush().unwrap_or_else(|e| panic!("{e:#}"));
    let written = session_json(home.path(), CHAT).map(|value| value["name"].clone());
    let durable = store.wait_durable(Duration::ZERO).unwrap_or_else(|e| panic!("{e:#}"));
    killed.set_sync_delay(Duration::ZERO);
    assert!(
        written != Some(json!("after")) || durable,
        "the checkpoint wrote an image to session.json before its record was durable"
    );
}

/// A run that a kill ended, with chat-b's repair failing at every later open.
fn killed_run_with_a_broken_chat(home: &Path, save: &[SessionMeta]) {
    let store = super::open(&config(), home).unwrap_or_else(|e| panic!("{e:#}"));
    store.append("chat-b", &record(1, "created")).unwrap_or_else(|e| panic!("{e:#}"));
    for meta in save {
        store.save(meta).unwrap_or_else(|e| panic!("{e:#}"));
    }
    assert!(store.wait_durable(WAIT).unwrap_or_else(|e| panic!("{e:#}")), "never durable");
    drop(store);
    link_first_segment(home, "chat-b");
}

/// The store as the daemon opens it (`store::open`: its journal on the real file system).
fn open_daemon_store(home: &Path) -> Box<dyn Store> {
    super::open(&StoreConfig::default(), home).unwrap_or_else(|e| panic!("{e:#}"))
}

/// The store a build with the journal switch off opened on `home` (as `store::open` did then):
/// the journal's catch-up first, whose failure it only logged, then the logs alone.
fn open_switch_off_build(home: &Path) -> Box<dyn Store> {
    let _ = super::catch_up_journal(&config(), home);
    Box::new(
        LocalStore::new(home.join("sessions"), config().segment_bytes)
            .unwrap_or_else(|e| panic!("open the store as a switch-off build: {e:#}")),
    )
}

/// F2 of the review of #35562 (its test): after a failed repair, a build with the switch off
/// renames the chat without the journal; this build's replay must not write an older journaled
/// image over that rename (DESIGN.md 3.3c: "turning it on again replays nothing old").
#[test]
fn a_rename_a_switch_off_build_made_after_a_failed_repair_survives_the_replay() {
    let home = tempfile::tempdir().unwrap_or_else(|e| panic!("tempdir: {e}"));
    killed_run_with_a_broken_chat(home.path(), &[meta(CHAT, "on", 0)]);
    let off = open_switch_off_build(home.path());
    let mut renamed = off
        .load(CHAT)
        .unwrap_or_else(|e| panic!("{e:#}"))
        .unwrap_or_else(|| panic!("the chat is gone"));
    renamed.name = "off".into();
    off.save(&renamed).unwrap_or_else(|e| panic!("{e:#}"));
    drop(off);
    let store = open_daemon_store(home.path());
    let name = store.load(CHAT).unwrap_or_else(|e| panic!("{e:#}")).map(|meta| meta.name);
    assert_eq!(
        name.as_deref(),
        Some("off"),
        "the replay wrote an older journaled image over a rename made without the journal"
    );
}

/// F2 of the review of #35562 (its test): after a failed repair, a build with the switch off
/// deletes the chat; this build's replay must not make it again.
#[test]
fn a_chat_a_switch_off_build_deleted_after_a_failed_repair_stays_deleted() {
    let home = tempfile::tempdir().unwrap_or_else(|e| panic!("tempdir: {e}"));
    killed_run_with_a_broken_chat(home.path(), &[meta(CHAT, "chat", 0)]);
    let off = open_switch_off_build(home.path());
    off.delete(CHAT).unwrap_or_else(|e| panic!("{e:#}"));
    drop(off);
    let store = open_daemon_store(home.path());
    assert!(
        store.load(CHAT).unwrap_or_else(|e| panic!("{e:#}")).is_none(),
        "a chat deleted without the journal came back"
    );
    assert!(!home.path().join("sessions").join(CHAT).exists(), "the replay made its folder again");
}

// ---------------------------------------------------------------- review of #35483 at 8301994b135 (N1)

#[path = "journal_meta_more_tests.rs"]
mod more;
