use super::*;

fn at(secs: u64) -> Duration {
    Duration::from_secs(secs)
}

#[test]
fn a_beating_runtime_is_fine() {
    let mut watch = Watch::default();
    for t in 1..100 {
        assert_eq!(
            watch.check(at(t), at(t) - Duration::from_millis(500), Duration::ZERO),
            Step::Fine
        );
    }
}

#[test]
fn a_stale_beat_is_a_stall_captured_once_then_again_at_a_minute_then_recovered() {
    let mut watch = Watch::default();
    // Beats until 10 s, then nothing.
    assert_eq!(watch.check(at(10), at(10), Duration::ZERO), Step::Fine);
    assert_eq!(watch.check(at(14), at(10), Duration::ZERO), Step::Fine);
    assert_eq!(
        watch.check(at(15), at(10), Duration::ZERO),
        Step::Stalled { silent: at(5), capture: true, first: true }
    );
    // Quiet while it goes on.
    for t in 16..70 {
        assert_eq!(watch.check(at(t), at(10), Duration::ZERO), Step::Fine, "t={t}");
    }
    assert_eq!(
        watch.check(at(70), at(10), Duration::ZERO),
        Step::Stalled { silent: at(60), capture: true, first: false }
    );
    // A 20-minute stall takes no third capture.
    for t in 71..1210 {
        assert_eq!(watch.check(at(t), at(10), Duration::ZERO), Step::Fine, "t={t}");
    }
    assert_eq!(
        watch.check(at(1211), at(1210), Duration::ZERO),
        Step::Recovered { stopped: at(1200) }
    );
    assert_eq!(watch.check(at(1212), at(1212), Duration::ZERO), Step::Fine);
}

#[test]
fn the_whole_process_not_running_is_no_stall() {
    let mut watch = Watch::default();
    // Thread and runtime both stopped for 20 minutes (SIGSTOP, a sleeping Mac): the thread's own
    // sleep came back that late, so nothing is captured.
    assert_eq!(watch.check(at(1210), at(10), at(1200)), Step::ProcessLate { gap: at(1200) });
    // The runtime beats right after: fine, no recovery line for a stall never named.
    assert_eq!(watch.check(at(1211), at(1211), Duration::ZERO), Step::Fine);
}

#[test]
fn captures_are_bounded_per_hour() {
    let mut watch = Watch::default();
    let mut captured = 0;
    let mut t = 0;
    // A one-shot 6 s stall every 20 s for an hour: 180 stalls.
    for _ in 0..180 {
        let beat = at(t);
        t += 6;
        if let Step::Stalled { capture: true, .. } = watch.check(at(t), beat, Duration::ZERO) {
            captured += 1;
        }
        t += 14;
        watch.check(at(t), at(t), Duration::ZERO);
    }
    assert_eq!(captured, MAX_CAPTURES_PER_HOUR);
}

#[cfg(unix)]
#[test]
fn stall_threshold_sits_under_the_waiters_replace() {
    // The stacks must be taken before a waiter replaces the silent daemon (`hung_holder.rs`).
    assert!(STALL * 2 < crate::daemon::hung_holder::SERVING_STALL);
    assert!(CHECK_EVERY < STALL);
}

/// An idle daemon's stall watch wakes it at most about once a second in all (cmux20-bench,
/// 2026-11-28: the idle acpmux daemon at 11.4 wakeups/s against a 1.0/s budget; this watch's 2/s
/// beat and 1/s check were 3 of them). The serve loop's tick (`hung_holder::BEAT_EVERY`) is
/// the runtime's beat once it serves, and the check comes each 2.5 s: a stall is still seen
/// within `STALL` plus one check, well before a waiter replaces the daemon.
#[cfg(unix)]
#[test]
fn the_watch_checks_at_most_every_two_and_a_half_seconds() {
    assert!(CHECK_EVERY >= Duration::from_millis(2500), "{CHECK_EVERY:?}");
    // The slowest honest beat, seen one check late, is still not a stall.
    assert!(crate::daemon::hung_holder::BEAT_EVERY + CHECK_EVERY < STALL);
    assert!(STALL + CHECK_EVERY < crate::daemon::hung_holder::SERVING_STALL);
}

/// A parked runtime has nothing to stall on: the watch sleeps until a worker unparks, however
/// long (an idle daemon set no timer for it from 2026-11-28 on), and that sleep is neither the
/// process not running nor a silent runtime (the unpark stamps the beat).
#[test]
fn a_parked_runtimes_rest_is_neither_late_nor_a_stall() {
    use std::cell::Cell;
    let clock = Cell::new(Duration::ZERO);
    let beat = Cell::new(Duration::ZERO);
    let rounds = Cell::new(0);
    let mut steps = Vec::new();
    drive(
        Some(6),
        None,
        || {
            rounds.set(rounds.get() + 1);
            if rounds.get() % 2 == 0 {
                // An hour parked, then a worker unparks and stamps the beat.
                clock.set(clock.get() + at(3600));
                beat.set(clock.get());
                return true;
            }
            false
        },
        |d| {
            clock.set(clock.get() + d);
            // Awake: the workers park and beat now and then.
            beat.set(clock.get());
        },
        || clock.get(),
        || beat.get(),
        |step| steps.push(step),
    );
    assert!(steps.iter().all(|s| *s == Step::Fine), "{steps:?}");
}

/// A rest that ends at its bound, every worker still parked, is a runtime that ran every task it
/// had: the beat is now (cmux20-bench, 2026-11-29: the beat stayed at the last park, so each
/// 30 s rest bound read as a 30 s stall, logged a WARN and ran `sample` on an idle daemon).
#[test]
fn a_rest_that_ends_at_its_bound_on_a_parked_runtime_beats() {
    HOOKED.store(true, Ordering::Relaxed);
    BEAT_MS.store(0, Ordering::Relaxed);
    let before = u64::try_from(origin().elapsed().as_millis()).unwrap();
    assert!(rest_for(Duration::from_millis(50), || true), "it rested");
    let beat = BEAT_MS.load(Ordering::Relaxed);
    assert!(beat >= before + 40, "the beat stayed {beat} ms, the rest began at {before} ms");
}

/// 2026-11-28: all 17 "this whole process did not run" lines came right after a capture that took
/// 5 to 87 s. A capture's own time is the watch's work, not the process stopping.
#[test]
fn a_slow_capture_is_not_read_as_the_process_not_running() {
    use std::cell::Cell;
    let clock = Cell::new(Duration::ZERO);
    let mut steps = Vec::new();
    drive(
        Some(90),
        None,
        || false,
        |d| clock.set(clock.get() + d),
        || clock.get(),
        // The runtime beat once at the start, then stalled.
        || Duration::ZERO,
        |step| {
            if let Step::Stalled { capture: true, .. } = step {
                // The capture takes 15 s on a slow disk.
                clock.set(clock.get() + at(15));
            }
            steps.push(step);
        },
    );
    assert!(!steps.iter().any(|s| matches!(s, Step::ProcessLate { .. })), "{steps:?}");
    let captures =
        steps.iter().filter(|s| matches!(s, Step::Stalled { capture: true, .. })).count();
    assert_eq!(captures, 2, "the first capture and the one at a minute: {steps:?}");
}

/// The process that did stop is still told apart: a sleep that came back 20 s late.
#[test]
fn a_late_sleep_is_still_the_process_not_running() {
    use std::cell::Cell;
    let clock = Cell::new(Duration::ZERO);
    let rounds = Cell::new(0);
    let mut steps = Vec::new();
    drive(
        Some(5),
        None,
        || false,
        |d| {
            rounds.set(rounds.get() + 1);
            let extra = if rounds.get() == 3 { at(20) } else { Duration::ZERO };
            clock.set(clock.get() + d + extra);
        },
        || clock.get(),
        || clock.get(),
        |step| steps.push(step),
    );
    assert_eq!(steps[2], Step::ProcessLate { gap: at(20) }, "{steps:?}");
}

#[test]
fn civil_dates() {
    assert_eq!(civil_from_days(0), (1970, 1, 1));
    // 2026-11-27 is day 20784.
    assert_eq!(civil_from_days(20_784), (2026, 11, 27));
    assert_eq!(civil_from_days(11_016), (2000, 2, 29));
}

#[test]
fn prune_keeps_the_newest() {
    let dir = tempfile::tempdir().unwrap();
    for i in 0..25 {
        std::fs::write(dir.path().join(format!("stall-2026112{}T0000{i:02}Z-1.txt", i / 10)), "x")
            .unwrap();
    }
    std::fs::write(dir.path().join("other.txt"), "x").unwrap();
    prune(dir.path(), 20);
    let mut left: Vec<String> = std::fs::read_dir(dir.path())
        .unwrap()
        .map(|e| e.unwrap().file_name().into_string().unwrap())
        .collect();
    left.sort();
    // The newest 20, the daemon's first capture, and the file that is not a capture.
    assert_eq!(left.len(), 22);
    assert!(left.contains(&"other.txt".to_string()));
    assert!(left.contains(&"stall-20261120T000000Z-1.txt".to_string()));
    assert!(!left.contains(&"stall-20261120T000001Z-1.txt".to_string()));
    assert!(left.contains(&"stall-20261122T000024Z-1.txt".to_string()));
}

/// A daemon restarted again and again (2026-11-28: 28 restarts in four hours, each stalling)
/// keeps the start of each daemon's stall, not only the newest captures.
#[test]
fn prune_keeps_each_daemons_first_capture() {
    let dir = tempfile::tempdir().unwrap();
    // Daemon 7 captured twice at the start, then daemon 9 captured 30 times.
    for name in ["stall-20261128T054534Z-7.txt", "stall-20261128T054629Z-7.txt"] {
        std::fs::write(dir.path().join(name), "x").unwrap();
    }
    for i in 0..30 {
        std::fs::write(dir.path().join(format!("stall-20261128T06{i:02}00Z-9.txt")), "x").unwrap();
    }
    prune(dir.path(), 20);
    let left: Vec<String> = std::fs::read_dir(dir.path())
        .unwrap()
        .map(|e| e.unwrap().file_name().into_string().unwrap())
        .collect();
    assert!(left.contains(&"stall-20261128T054534Z-7.txt".to_string()), "{left:?}");
    assert!(!left.contains(&"stall-20261128T054629Z-7.txt".to_string()), "{left:?}");
    assert!(left.contains(&"stall-20261128T060000Z-9.txt".to_string()), "{left:?}");
    assert_eq!(left.len(), 22, "{left:?}");
}

/// The firsts kept are bounded: only the newest daemons' firsts stay.
#[test]
fn prune_bounds_the_firsts_kept() {
    let dir = tempfile::tempdir().unwrap();
    for pid in 0..(KEEP_FIRSTS + 15) {
        std::fs::write(dir.path().join(format!("stall-20261128T{:06}Z-{pid}.txt", pid * 100)), "x")
            .unwrap();
    }
    prune(dir.path(), 5);
    let left = std::fs::read_dir(dir.path()).unwrap().count();
    assert_eq!(left, KEEP_FIRSTS);
}

#[cfg(all(target_os = "linux", target_arch = "x86_64"))]
#[test]
fn a_syscall_names_its_call_and_fd() {
    // fsync(0x14d), as the 2026-11-28 captures read.
    assert_eq!(
        blocked_on("74 0x14d 0x0 0x0 0x0 0x0 0x0 0x7f2d9b3be5f8 0x7f2da06db30c"),
        Some(Blocked { name: "fsync", fd: Some(0x14d) })
    );
    // mkdirat(AT_FDCWD, ...) has no fd to name.
    assert_eq!(
        blocked_on("258 0xffffffffffffff9c 0x7f00 0x1ff"),
        Some(Blocked { name: "mkdirat", fd: None })
    );
    // A futex wait, a thread in user space, and one that runs name nothing.
    assert_eq!(blocked_on("202 0x4f7d64d1400 0x89 0x4"), None);
    assert_eq!(blocked_on("-1 0x7f2d7f5fd678 0x7f2da066252f"), None);
    assert_eq!(blocked_on("running"), None);
}

/// A capture marks the runtime's workers (they park through [`mark_worker`]) and itself, and names
/// the file a blocked thread's syscall acts on.
#[cfg(all(target_os = "linux", any(target_arch = "x86_64", target_arch = "aarch64")))]
#[test]
fn the_linux_capture_marks_workers_and_names_a_blocked_fd() {
    use std::io::Read;
    let runtime = tokio::runtime::Builder::new_multi_thread()
        .worker_threads(2)
        .on_thread_park(mark_worker)
        .enable_all()
        .build()
        .unwrap();
    // Let both workers park once.
    runtime.block_on(async { tokio::time::sleep(Duration::from_millis(50)).await });
    let worker_tids: Vec<i64> = workers();
    assert!(!worker_tids.is_empty());
    // A thread blocked reading one end of a socket pair (std reads a socket with recvfrom).
    let (mut a, b) = std::os::unix::net::UnixStream::pair().unwrap();
    let (tx, rx) = std::sync::mpsc::channel();
    let reader = std::thread::spawn(move || {
        tx.send(own_tid()).unwrap();
        let mut buf = [0u8; 1];
        let _ = a.read(&mut buf);
    });
    let reader_tid = rx
        .recv_timeout(Duration::from_secs(10))
        .unwrap_or_else(|e| panic!("the reader thread never sent its tid: {e}"))
        .expect("a reader tid");
    std::thread::sleep(Duration::from_millis(200));
    let dir = tempfile::tempdir().unwrap();
    let file = capture_stacks(dir.path()).expect("a capture file");
    let text = std::fs::read_to_string(&file).unwrap();
    drop(b);
    reader.join().unwrap();
    assert!(text.starts_with("# workers marked: "), "{text}");
    let marked = text.lines().filter(|l| l.contains(" role=worker")).count();
    assert!(marked >= 2, "{text}");
    let line_of = |tid: &str| {
        text.lines().find(|l| l.starts_with(&format!("tid={tid} "))).unwrap_or_default().to_string()
    };
    let reader_line = line_of(&reader_tid);
    assert!(reader_line.contains(" call=recvfrom"), "{text}");
    assert!(reader_line.contains(" fd=socket:["), "{text}");
    // The capturing thread is named as itself, never as a thread waiting in read(2).
    let me = line_of(&own_tid().expect("own tid"));
    assert!(me.contains(" role=capture") && !me.contains(" call="), "{text}");
}

/// A runtime whose only worker is blocked is seen by the real thread and named in one capture.
#[test]
fn a_blocked_single_worker_runtime_is_seen() {
    let rt = tokio::runtime::Builder::new_current_thread().enable_time().build().unwrap();
    rt.block_on(async {
        let mut watch = Watch::default();
        stamp();
        let beat = Duration::from_millis(BEAT_MS.load(Ordering::Relaxed));
        // Nothing beats while this blocks the only worker.
        std::thread::sleep(STALL + Duration::from_millis(200));
        let step = watch.check(origin().elapsed(), beat, Duration::ZERO);
        assert!(matches!(step, Step::Stalled { capture: true, first: true, .. }), "{step:?}");
    });
}

/// Linux: the capture names every thread with its state and wait channel, readable without root.
#[cfg(target_os = "linux")]
#[test]
fn the_linux_capture_names_each_thread() {
    let dir = tempfile::tempdir().unwrap();
    let file = capture_stacks(dir.path()).expect("a capture file");
    let text = std::fs::read_to_string(&file).unwrap();
    assert!(text.lines().filter(|l| l.starts_with("tid=")).count() >= 1, "{text}");
    assert!(text.contains("state="), "{text}");
}

/// Linux: the capture takes no lock another home write can hold. It runs when every worker is
/// blocked, before the wedge exit; written through `home_fs::write` it waited on the
/// `dead_temps` stripe of its temp name, which a worker stuck inside another home write (a
/// stuck disk) may hold, and the exit never came (review of #66150). Here the stripe is held
/// for the whole capture, by another thread as such a worker would.
#[cfg(target_os = "linux")]
#[test]
fn the_linux_capture_waits_on_no_home_write_lock() {
    let dir = tempfile::tempdir().unwrap();
    let file = dir.path().join("stall-fixed.txt");
    let tmp = dir.path().join(format!(".stall-fixed.txt.tmp-{}", std::process::id()));
    let (held_tx, held_rx) = std::sync::mpsc::channel();
    let (end_tx, end_rx) = std::sync::mpsc::channel::<()>();
    let holder = std::thread::spawn(move || {
        let _turn = crate::dead_temps::hold(&tmp);
        held_tx.send(()).unwrap();
        // The capture's end, or a bound past the capture's own 10 s wait below.
        let _ = end_rx.recv_timeout(Duration::from_secs(30));
    });
    held_rx.recv_timeout(Duration::from_secs(10)).expect("the holder never took the stripe");
    let (done_tx, done_rx) = std::sync::mpsc::channel();
    let target = file.clone();
    std::thread::spawn(move || {
        let _ = done_tx.send(write_stacks(&target).map_err(|e| e.to_string()));
    });
    let written = done_rx.recv_timeout(Duration::from_secs(10));
    drop(end_tx);
    holder.join().unwrap();
    written.expect("the capture waited on a home write's lock").expect("the capture wrote");
    assert!(std::fs::read_to_string(&file).unwrap().contains("tid="));
}

/// cmux16, 2026-11-29: a daemon wedged on one std mutex ran 22 hours, its stall logged and nothing
/// ended it. A stall held to the exit's bound is [`Step::Wedged`], with a capture of its own.
#[test]
fn a_stall_held_to_the_exit_bound_is_a_wedge() {
    let mut watch = Watch::exiting(Some(STALL_EXIT));
    assert_eq!(watch.check(at(10), at(10), Duration::ZERO), Step::Fine);
    assert!(matches!(
        watch.check(at(15), at(10), Duration::ZERO),
        Step::Stalled { first: true, .. }
    ));
    for t in 16..(10 + STALL_EXIT.as_secs()) {
        let step = watch.check(at(t), at(10), Duration::ZERO);
        assert!(!matches!(step, Step::Wedged { .. }), "t={t}: {step:?}");
    }
    assert_eq!(
        watch.check(at(10) + STALL_EXIT, at(10), Duration::ZERO),
        Step::Wedged { silent: STALL_EXIT, capture: true }
    );
}

/// A stall that recovers under the bound, or a process that did not run, is never a wedge.
#[test]
fn a_recovered_stall_or_a_stopped_process_is_no_wedge() {
    let mut watch = Watch::exiting(Some(STALL_EXIT));
    for t in 15..(STALL_EXIT.as_secs() + 5) {
        let step = watch.check(at(t), at(10), Duration::ZERO);
        assert!(!matches!(step, Step::Wedged { .. }), "t={t}: {step:?}");
    }
    assert!(matches!(watch.check(at(70), at(69), Duration::ZERO), Step::Recovered { .. }));
    // A machine asleep for an hour: this thread did not run either.
    let mut watch = Watch::exiting(Some(STALL_EXIT));
    assert_eq!(watch.check(at(3610), at(10), at(3600)), Step::ProcessLate { gap: at(3600) });
    // No exit bound: the stall is only recorded, however long.
    let mut watch = Watch::exiting(None);
    for t in 15..4000 {
        let step = watch.check(at(t), at(10), Duration::ZERO);
        assert!(!matches!(step, Step::Wedged { .. }), "t={t}: {step:?}");
    }
}

/// The real loop: a beat stuck at the start reaches the wedge within one check of the bound.
#[test]
fn the_watch_loop_exits_a_held_stall_at_its_bound() {
    use std::cell::Cell;
    let clock = Cell::new(Duration::ZERO);
    let mut wedged_at = None;
    drive(
        Some(100),
        Some(STALL_EXIT),
        || false,
        |d| clock.set(clock.get() + d),
        || clock.get(),
        || Duration::ZERO,
        |step| {
            if matches!(step, Step::Wedged { .. }) && wedged_at.is_none() {
                wedged_at = Some(clock.get());
            }
        },
    );
    let at = wedged_at.expect("the held stall never reached the exit");
    assert!(at >= STALL_EXIT && at < STALL_EXIT + CHECK_EVERY, "{at:?}");
}

#[test]
fn the_exit_bound_reads_its_override() {
    assert_eq!(stall_exit_from(None), Some(STALL_EXIT));
    assert_eq!(stall_exit_from(Some("off")), None);
    assert_eq!(stall_exit_from(Some("0")), None);
    assert_eq!(stall_exit_from(Some("120")), Some(Duration::from_secs(120)));
    // Never under the stall's own threshold, and junk is the default.
    assert_eq!(stall_exit_from(Some("1")), Some(STALL));
    assert_eq!(stall_exit_from(Some("soon")), Some(STALL_EXIT));
    // A wedge exits well before a person gives up on a chat, and past the waiter's replace.
    #[cfg(unix)]
    assert!(STALL_EXIT > crate::daemon::hung_holder::SERVING_STALL * 2);
}

/// 2026-12-04: a 17 s freeze whose stripped capture named nothing. The stall's first line names
/// the polls a thread is stuck inside, longest first, and leaves the short ones out.
#[test]
fn a_stall_names_the_polls_threads_are_stuck_inside() {
    let poll = |name: &str, ms: u64| cmux_scope::polling::Polled {
        thread: "tokio-rt-worker".into(),
        name: std::sync::Arc::from(name),
        for_: Duration::from_millis(ms),
    };
    assert_eq!(stuck_polls(&[]), "none named");
    assert_eq!(stuck_polls(&[poll("rpc session/list", 100)]), "none named");
    let named = stuck_polls(&[poll("rpc session/list", 12_300), poll("auto-activate-follow", 600)]);
    assert_eq!(
        named,
        "rpc session/list on tokio-rt-worker for 12.3s; auto-activate-follow on tokio-rt-worker for 0.6s"
    );
    let many: Vec<_> = (0..20).map(|i| poll("t", 1_000 + i)).collect();
    assert_eq!(stuck_polls(&many).matches("; ").count(), STUCK_NAMED - 1);
}

/// The page-in count reads on the platforms the daemon runs on, and only grows.
#[cfg(unix)]
#[test]
fn page_ins_read_and_grow() {
    let first = page_ins().expect("getrusage");
    let second = page_ins().expect("getrusage");
    assert!(second >= first);
}

/// A worker that blocks inside a named poll is named by the stall line's reader from the watch's
/// own thread while it is blocked, as a worker stuck on a page-in or a std lock would be.
#[test]
fn a_worker_blocked_in_a_named_poll_is_named_while_blocked() {
    let runtime = tokio::runtime::Builder::new_multi_thread()
        .worker_threads(2)
        .thread_name("tokio-rt-worker")
        .build()
        .expect("runtime");
    let (inside, entered) = std::sync::mpsc::channel();
    let (release, held) = std::sync::mpsc::channel::<()>();
    let task = runtime.spawn(cmux_scope::polling::named(
        std::sync::Arc::from("rpc test/blocks"),
        async move {
            inside.send(()).expect("send");
            held.recv_timeout(Duration::from_secs(30)).expect("the test never released the poll");
        },
    ));
    entered.recv_timeout(Duration::from_secs(10)).expect("the blocking poll never started");
    std::thread::sleep(STUCK_POLL + Duration::from_millis(100));
    let line = stuck_polls(&cmux_scope::polling::polling_now());
    release.send(()).expect("release");
    runtime.block_on(task).expect("joined");
    assert!(line.contains("rpc test/blocks on tokio-rt-worker for "), "{line}");
}

#[test]
fn stalled_since_ms_reports_only_events_at_or_after_since() {
    assert!(!stalled_since_ms(0, 0));
    assert!(!stalled_since_ms(0, 500));
    // Stored as ms + 1: 1 represents an event at t = 0 ms.
    assert!(stalled_since_ms(1, 0));
    assert!(!stalled_since_ms(1, 1));
    assert!(stalled_since_ms(1001, 1000));
    assert!(stalled_since_ms(1001, 500));
    assert!(!stalled_since_ms(1001, 1001));
}

#[test]
fn should_mark_stall_event_marks_stalled_process_late_and_recovered() {
    assert!(!should_mark_stall_event(&Step::Fine));
    assert!(!should_mark_stall_event(&Step::Wedged {
        silent: Duration::from_secs(60),
        capture: false,
    }));
    assert!(should_mark_stall_event(&Step::Stalled {
        silent: Duration::from_secs(6),
        capture: true,
        first: true,
    }));
    assert!(should_mark_stall_event(&Step::ProcessLate { gap: Duration::from_secs(6) }));
    assert!(should_mark_stall_event(&Step::Recovered { stopped: Duration::from_secs(6) }));
}
