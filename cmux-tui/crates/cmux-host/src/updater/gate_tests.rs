use super::*;
use std::os::unix::io::AsRawFd as _;
use std::path::Path;

/// Forks a child that keeps a copy of every descriptor of this process until [`end`].
pub(in crate::updater) fn forked_keeper() -> libc::pid_t {
    // SAFETY: the child calls only pause, which is async-signal-safe, until SIGKILL ends it.
    let child = unsafe { libc::fork() };
    assert!(child >= 0, "fork failed");
    if child == 0 {
        loop {
            // SAFETY: as above.
            unsafe { libc::pause() };
        }
    }
    child
}

pub(in crate::updater) fn end(child: libc::pid_t) {
    let mut status = 0;
    // SAFETY: `child` is this test's own child and `status` outlives the call.
    unsafe {
        libc::kill(child, libc::SIGKILL);
        libc::waitpid(child, &mut status, 0);
    }
}

/// Whether an exclusive flock on a description of its own is taken now; one taken is
/// unlocked before the close, so a child another test forks meanwhile keeps nothing.
fn free(path: &Path) -> bool {
    let file = fs::OpenOptions::new().write(true).open(path).unwrap();
    // SAFETY: flock on a descriptor `file` keeps open through both calls.
    unsafe {
        let taken = libc::flock(file.as_raw_fd(), libc::LOCK_EX | libc::LOCK_NB) == 0;
        if taken {
            libc::flock(file.as_raw_fd(), libc::LOCK_UN);
        }
        taken
    }
}

/// The gate's flock is free once its holder lets go, also while a child the service
/// forked meanwhile (a session host, `wg`, systemctl) still has the descriptor: else the
/// next bind's hold, flip or `service_started` waits for that child.
#[test]
fn a_dropped_gate_lock_is_free_while_a_forked_child_keeps_its_descriptor() {
    let dir = tempfile::tempdir().unwrap();
    let gate = Gate::new(&Paths::new(dir.path()));
    let path = gate.paths.at(GATE_LOCK);
    let locked = gate.lock().unwrap();
    assert!(!free(&path), "the gate took its lock");
    let child = forked_keeper();
    drop(locked);
    let freed = free(&path);
    end(child);
    assert!(freed, "a dropped gate lock stayed held through a forked child's copy");
}

/// A stop's hold outlasts the connect hold: a paused machine woken past five minutes still
/// refuses an update's flip (run 46271926674: a flip 30 min into a 1 h pause restarted its
/// agent), and the flip runs once the pause-wake hold is over.
#[test]
fn a_pause_wake_hold_refuses_a_flip_past_the_connect_hold_and_clears() {
    let dir = tempfile::tempdir().unwrap();
    let paths = Paths::new(dir.path());
    let gate = Gate::new(&paths);
    let t0 = 1_000_000;
    assert!(hold_pause_wake(&paths, t0).unwrap(), "no restart was pending");
    let past_connect = t0 + CONNECT_HOLD.as_millis() as u64 + 1_000;
    match gate.run(past_connect, Honor::All, |_| ()) {
        Err(Refused::Held(left)) => assert!(left > Duration::ZERO, "held with time left"),
        other => panic!("a flip past the connect hold ran under the pause-wake hold: {other:?}"),
    }
    let past_wake = t0 + PAUSE_WAKE_HOLD.as_millis() as u64 + 1_000;
    assert!(gate.run(past_wake, Honor::All, |_| ()).is_ok(), "the flip runs once the hold is over");
}

/// A connect hold alone still lapses at [`CONNECT_HOLD`]: the longer hold is a stop's only.
#[test]
fn a_connect_hold_still_lapses_at_the_connect_hold() {
    let dir = tempfile::tempdir().unwrap();
    let paths = Paths::new(dir.path());
    let t0 = 1_000_000;
    assert!(hold_connects(&paths, t0, HoldKind::Resume).unwrap());
    let past_connect = t0 + CONNECT_HOLD.as_millis() as u64 + 1_000;
    assert!(Gate::new(&paths).run(past_connect, Honor::All, |_| ()).is_ok());
}
