use std::fs;
use std::os::fd::AsRawFd;
use std::os::unix::fs::MetadataExt;
use std::sync::atomic::{AtomicU64, Ordering};
use std::thread;
static RECORD_TEMP_SEQUENCE: AtomicU64 = AtomicU64::new(0);
use super::*;

/// Start a wait on the held fence `t`/`i` beside `record`, run `act`
/// when the wait says that it found the fence held, and give the wait's
/// result.
fn wait_and(record: &Path, act: impl FnOnce(&PtyFenceWait)) -> bool {
    let (seen, events) = mpsc::channel();
    let held = seen.clone();
    let wait = PtyFenceWait::observed(move || {
        let _ = held.send(None);
    });
    thread::scope(|scope| {
        scope.spawn(|| {
            let _ = seen.send(Some(wait.wait_released(record, "t", "i")));
        });
        let first = events.recv().unwrap();
        assert!(first.is_none(), "the wait ended before it found the fence held: {first:?}");
        act(&wait);
        events.recv().unwrap().expect("the wait found the fence held 2 times").unwrap()
    })
}

#[test]
fn a_fence_wait_ends_at_the_release_and_at_the_cancel() {
    let _no_fork = crate::fork_tests::no_fork_guard();
    let dir = std::env::temp_dir().join(format!(
        "cmux-pty-lock-wait-{}-{}",
        std::process::id(),
        RECORD_TEMP_SEQUENCE.fetch_add(1, Ordering::Relaxed)
    ));
    fs::create_dir_all(&dir).unwrap();
    let record = dir.join("t.json");
    // A fence with no file and a fence that no host holds: no wait.
    assert!(PtyFenceWait::default().wait_released(&record, "t", "i").unwrap());
    drop(PtyOwnershipLock::acquire(&record, "t", "i").unwrap());
    assert!(PtyFenceWait::default().wait_released(&record, "t", "i").unwrap());

    // The holder lets go: the wait ends and leaves the fence free for
    // the one try of a host.
    let held = PtyOwnershipLock::acquire(&record, "t", "i").unwrap();
    assert!(wait_and(&record, |_| drop(held)), "a released fence read as a cancel");
    let held = PtyOwnershipLock::acquire(&record, "t", "i").unwrap();

    // The cancel ends the wait while the holder keeps the fence, and
    // the handle starts no later wait.
    let mut handle = None;
    let released = wait_and(&record, |wait| {
        wait.cancel();
        handle = Some(wait.clone());
    });
    assert!(!released, "a cancelled wait read as a released fence");
    assert!(!handle.unwrap().wait_released(&record, "t", "i").unwrap());
    // The thread of the cancelled wait ends here.
    drop(held);
    let _ = fs::remove_dir_all(dir);
}

#[test]
fn pty_lock_is_exclusive_and_removed_only_when_released() {
    let _no_fork = crate::fork_tests::no_fork_guard();
    let dir = std::env::temp_dir().join(format!(
        "cmux-pty-lock-{}-{}",
        std::process::id(),
        RECORD_TEMP_SEQUENCE.fetch_add(1, Ordering::Relaxed)
    ));
    fs::create_dir_all(&dir).unwrap();
    let record = dir.join("t.json");
    let held = PtyOwnershipLock::acquire(&record, "t", "i").unwrap();
    let path = lock_path(&record, "t", "i");
    assert_eq!(fs::metadata(&path).unwrap().mode() & 0o777, 0o600);
    // flock locks belong to the open file description: a second open in
    // this process conflicts exactly like another process would.
    assert!(PtyOwnershipLock::acquire(&record, "t", "i").is_err());
    remove_released(&record, "t", "i");
    assert!(path.exists(), "a held fence was removed");
    drop(held);
    let again = PtyOwnershipLock::acquire(&record, "t", "i").unwrap();
    drop(again);
    remove_released(&record, "t", "i");
    assert!(!path.exists());

    // The sweep removes released fences only.
    let held = PtyOwnershipLock::acquire(&record, "t", "held").unwrap();
    drop(PtyOwnershipLock::acquire(&record, "t", "released").unwrap());
    fs::write(dir.join("t.json"), b"{}").unwrap();
    sweep_released_pty_locks(&dir);
    assert!(lock_path(&record, "t", "held").exists(), "the sweep removed a held fence");
    assert!(!lock_path(&record, "t", "released").exists());
    assert!(dir.join("t.json").exists(), "the sweep removed a non-fence file");
    drop(held);
    let _ = fs::remove_dir_all(dir);
}

/// A replacement host that opened a released fence just before the sweep removed it
/// takes its lock on that file, also while a child the server forked meanwhile still has
/// the sweep's descriptor: else its launch fails as "another terminal host still owns the
/// PTY" instead of retrying on the new file.
#[test]
fn a_swept_fence_is_free_while_a_forked_child_keeps_the_sweeps_descriptor() {
    let dir = std::env::temp_dir().join(format!(
        "cmux-pty-lock-fork-{}-{}",
        std::process::id(),
        RECORD_TEMP_SEQUENCE.fetch_add(1, Ordering::Relaxed)
    ));
    fs::create_dir_all(&dir).unwrap();
    let record = dir.join("t.json");
    drop(PtyOwnershipLock::acquire(&record, "t", "i").unwrap());
    let path = lock_path(&record, "t", "i");
    let early = open_lock_file(&path, false).unwrap();
    let sweep = open_lock_file(&path, false).unwrap();
    let keeper = crate::fork_tests::Keeper::fork();
    remove_released_file(sweep, &path);
    // SAFETY: flock on a descriptor `early` keeps open through the call.
    let taken = unsafe { libc::flock(early.as_raw_fd(), libc::LOCK_EX | libc::LOCK_NB) } == 0;
    drop(keeper);
    assert!(!path.exists(), "the sweep removed the released fence");
    assert!(taken, "the sweep's lock stayed held through a forked child's copy");
    let _ = fs::remove_dir_all(dir);
}

/// A dropped PTY ownership lock is free at once, even while a concurrently
/// forked child still holds an inherited copy of its open file description
/// before exec (for example, another thread spawning a subprocess on Linux).
#[test]
fn a_dropped_pty_lock_is_free_while_a_forked_child_keeps_its_descriptor() {
    let dir = std::env::temp_dir().join(format!(
        "cmux-pty-lock-drop-fork-{}-{}",
        std::process::id(),
        RECORD_TEMP_SEQUENCE.fetch_add(1, Ordering::Relaxed)
    ));
    fs::create_dir_all(&dir).unwrap();
    let record = dir.join("t.json");
    let held = PtyOwnershipLock::acquire(&record, "t", "i").unwrap();
    let keeper = crate::fork_tests::Keeper::fork();
    drop(held);
    let reacquired = PtyOwnershipLock::acquire(&record, "t", "i");
    drop(keeper);
    assert!(
        reacquired.is_ok(),
        "a dropped PtyOwnershipLock stayed held through a forked child's copy: {reacquired:?}"
    );
    drop(reacquired);
    let _ = fs::remove_dir_all(dir);
}
