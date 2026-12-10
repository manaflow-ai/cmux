#![cfg(acpmux_tests_rest)]

//! An append's own closes (an eviction, a full segment's rotation) sync after the writers' lock
//! (`store/segment_writer.rs`, `Closing`): another chat's append never waits on that sync.

use super::*;
use std::sync::Arc;

/// How long a test waits for a thread before it fails instead of hanging.
const WAIT: std::time::Duration = std::time::Duration::from_secs(30);

fn store() -> (tempfile::TempDir, Arc<LocalStore>) {
    let home = tempfile::tempdir().unwrap_or_else(|e| panic!("tempdir: {e}"));
    let store = LocalStore::new(home.path().join("sessions"), 64 * 1024)
        .unwrap_or_else(|e| panic!("store: {e:#}"));
    (home, Arc::new(store))
}

fn line(n: usize) -> Vec<u8> {
    let mut line = format!("{{\"pad\":\"{}\"}}", "x".repeat(n)).into_bytes();
    line.push(b'\n');
    line
}

/// Chat A fills its first segment (the store's smallest, 64 KiB); its next append rotates it and is held right before the old segment's sync, as
/// a slow disk would hold it. Chat B's append must still return meanwhile; then A's close
/// completes, synced, with no failure noted.
#[test]
fn another_chats_append_never_waits_on_a_rotations_sync() {
    let (_home, store) = store();
    store.append_line("a", &line(70 * 1024)).unwrap_or_else(|e| panic!("{e:#}"));
    let (arrived_tx, arrived) = std::sync::mpsc::channel();
    let (release, release_rx) = std::sync::mpsc::channel();
    let rotating = {
        let store = Arc::clone(&store);
        std::thread::spawn(move || {
            super::log_sync::HOLD_BEFORE_DEFERRED_CLOSE_SYNC
                .with(|hold| *hold.borrow_mut() = Some((arrived_tx, release_rx)));
            store.append_line("a", &line(10))
        })
    };
    arrived
        .recv_timeout(WAIT)
        .unwrap_or_else(|e| panic!("A's rotation never reached its sync: {e}"));
    let (done_tx, done) = std::sync::mpsc::channel();
    let other = {
        let store = Arc::clone(&store);
        std::thread::spawn(move || {
            let result = store.append_line("b", &line(10));
            let _ = done_tx.send(());
            result
        })
    };
    done.recv_timeout(WAIT)
        .unwrap_or_else(|e| panic!("B's append waited on A's held rotation sync: {e}"));
    other.join().unwrap_or_else(|_| panic!("B panicked")).unwrap_or_else(|e| panic!("{e:#}"));
    let _ = release.send(());
    rotating.join().unwrap_or_else(|_| panic!("A panicked")).unwrap_or_else(|e| panic!("{e:#}"));
    assert!(!store.close_sync_failed(), "the deferred close noted a failed sync");
    let events = store.dir("a").join("events");
    let segments =
        std::fs::read_dir(&events).unwrap_or_else(|e| panic!("{}: {e}", events.display())).count();
    assert_eq!(segments, 2, "A's full segment did not rotate");
}

/// A failed sync of an append's deferred close is still noted for the checkpoint.
#[test]
fn a_deferred_close_whose_sync_fails_is_noted() {
    let (_home, store) = store();
    store.append_line("a", &line(70 * 1024)).unwrap_or_else(|e| panic!("{e:#}"));
    super::log_sync::FAIL_NEXT_LOG_SYNC.with(|fail| fail.set(true));
    store.append_line("a", &line(10)).unwrap_or_else(|e| panic!("{e:#}"));
    super::log_sync::FAIL_NEXT_LOG_SYNC.with(|fail| fail.set(false));
    assert!(store.close_sync_failed(), "the failed deferred sync was not noted");
}
