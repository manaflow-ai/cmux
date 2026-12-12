//! Tests of hung_holder.rs.

use super::*;

const S: fn(u64) -> Duration = Duration::from_secs;

fn bounds() -> Bounds {
    Bounds::DEFAULT
}

// (d) A slow-but-alive holder is never judged hung: any recent beat or answer keeps it.
#[test]
fn stalled_needs_both_no_answer_and_no_beat_for_the_phase_bound() {
    let b = bounds();
    // Serving, beat 3 s old (load 60 delays a 2 s tick by a second): kept however long unanswered.
    assert!(!stalled(S(3600), Some((Phase::Serving, S(3))), b));
    // Serving, beat stale but a probe answered 5 s ago: kept.
    assert!(!stalled(S(5), Some((Phase::Serving, S(3600))), b));
    // Serving, both past 15 s: hung.
    assert!(stalled(S(15), Some((Phase::Serving, S(15))), b));
    assert!(stalled(S(29 * 60), Some((Phase::Serving, S(29 * 60))), b));
    // Starting: one start step may take up to two minutes on a loaded Mac.
    assert!(!stalled(S(100), Some((Phase::Starting, S(100))), b));
    assert!(!stalled(S(8 * 60), Some((Phase::Starting, S(1))), b));
    assert!(stalled(S(8 * 60), Some((Phase::Starting, S(8 * 60))), b));
    // No beat at all (an older build): the starting bound, counted from the waiter's own clock.
    assert!(!stalled(S(60), None, b));
    assert!(stalled(STARTING_STALL, None, b));
}

#[test]
fn bounds_are_the_stated_ones() {
    assert_eq!(SERVING_STALL, S(15));
    assert!(BEAT_EVERY * 5 <= SERVING_STALL, "several beats fit in the serving bound");
    assert!(PROBE_BOUND < SERVING_STALL);
    assert!(STARTING_STALL >= S(60));
}

// A starved daemon is not a hung one: on a loaded host the stall bounds stretch with the runnable
// threads per core, so a runtime stall of 18-45 s at load 290 on 15 cores (a 15-core Mac,
// 2026-12-06) is waited out, not replaced by the next CLI that dials.
#[test]
fn stall_bounds_stretch_with_load_per_core() {
    // Idle or unreadable: the stated bounds.
    assert_eq!(Bounds::for_load(None, 15), Bounds::DEFAULT);
    assert_eq!(Bounds::for_load(Some(3.0), 15), Bounds::DEFAULT);
    assert_eq!(Bounds::for_load(Some(f64::NAN), 15), Bounds::DEFAULT);
    assert_eq!(Bounds::for_load(Some(50.0), 0).serving, SERVING_STALL.mul_f64(MAX_STRETCH));
    // Two runnable threads per core: twice the bounds, the probe unchanged.
    let b = Bounds::for_load(Some(30.0), 15);
    assert_eq!(b.serving, S(30));
    assert_eq!(b.starting, S(240));
    assert_eq!(b.probe, PROBE_BOUND);
    // Load 290 on 15 cores: stretched to the cap.
    let b = Bounds::for_load(Some(290.0), 15);
    assert_eq!(b.serving, S(120));
    assert_eq!(b.starting, MAX_STARTING_STALL);
    // Its measured stalls (p50 18 s, max 45 s) no longer read as hung; a 29-minute one still does.
    assert!(!stalled(S(18), Some((Phase::Serving, S(18))), b));
    assert!(!stalled(S(45), Some((Phase::Serving, S(45))), b));
    assert!(stalled(S(29 * 60), Some((Phase::Serving, S(29 * 60))), b));
    assert!(stalled(S(29 * 60), Some((Phase::Starting, S(29 * 60))), b));
    // Before: the same 18 s stall at the fixed bounds was a replace.
    assert!(stalled(S(18), Some((Phase::Serving, S(18))), Bounds::DEFAULT));
}

#[test]
fn beat_of_reads_only_the_named_pid_and_its_phase() {
    let dir = tempfile::tempdir().unwrap();
    let at = now_ms() - 4_000;
    std::fs::write(beat_path(dir.path()), format!(r#"{{"pid":42,"phase":"serving","atMs":{at}}}"#))
        .unwrap();
    let (phase, age) = beat_of(dir.path(), 42).expect("beat");
    assert_eq!(phase, Phase::Serving);
    assert!(age >= S(4) && age < S(30), "{age:?}");
    assert_eq!(beat_of(dir.path(), 43), None, "another pid's beat is none of this one's");
    std::fs::write(beat_path(dir.path()), "not json").unwrap();
    assert_eq!(beat_of(dir.path(), 42), None);
}

/// The beat rewrites its one file in place: no temporary file and no rename, so the home's folder
/// keeps its entries. On macOS the home watch wakes on any entry change of the socket's folder
/// (`home_watch.rs`), and a rename each 2 s woke it and its check about once a second at idle
/// (cmux20-bench, 2026-11-28: an idle acpmux daemon at 11.4 wakeups/s against a 1.0/s budget).
#[cfg(unix)]
#[test]
fn a_beat_rewrites_its_file_in_place_and_reads_back() {
    use std::os::unix::fs::MetadataExt;
    let dir = tempfile::tempdir().unwrap();
    let path = beat_path(dir.path());
    write_beat(&path, Phase::Starting).unwrap();
    let first = std::fs::metadata(&path).unwrap().ino();
    for phase in [Phase::Starting, Phase::Serving, Phase::Serving] {
        write_beat(&path, phase).unwrap();
    }
    assert_eq!(std::fs::metadata(&path).unwrap().ino(), first, "the same file, not a renamed copy");
    let names: Vec<_> =
        std::fs::read_dir(dir.path()).unwrap().map(|e| e.unwrap().file_name()).collect();
    assert_eq!(names, vec![std::ffi::OsString::from("daemon.beat")], "no temporary file beside it");
    let (phase, age) = beat_of(dir.path(), std::process::id()).expect("beat");
    assert_eq!(phase, Phase::Serving);
    assert!(age < S(30), "{age:?}");
}

/// The serving beat is written as the accept loop accepts, at most each [`BEAT_EVERY`]: no timer
/// on an idle daemon (its 2 s beat timer and the home watch's wake for each write were about 1.5
/// wakeups a second, cmux20-bench 2026-11-28), and a waiter's dials (one per probe) keep it fresh.
#[test]
fn an_accept_beats_at_most_every_beat_every() {
    let t0 = std::time::Instant::now();
    let mut beat = AcceptBeat::at(t0);
    assert!(!beat.due(t0 + S(1)), "a second accept within the beat's span writes nothing");
    assert!(beat.due(t0 + BEAT_EVERY));
    assert!(!beat.due(t0 + BEAT_EVERY + S(1)));
    assert!(beat.due(t0 + BEAT_EVERY * 2 + S(1)));
    // A waiter dials each probe (`connect.rs`, `PROBE_BOUND`): its dials keep the beat fresher than
    // the replace bound.
    assert!(BEAT_EVERY.max(PROBE_BOUND) * 2 < SERVING_STALL);
}

struct Child(std::process::Child);

impl Drop for Child {
    fn drop(&mut self) {
        let _ = self.0.kill();
        let _ = self.0.wait();
    }
}

fn alive(child: &mut Child) -> bool {
    child.0.try_wait().unwrap().is_none()
}

// (e) A pid that is not acpmux, or acpmux in another home, is refused and never signalled.
#[test]
fn identity_refuses_a_foreign_process_and_another_homes_acpmux() {
    let home = tempfile::tempdir().unwrap();
    let other = tempfile::tempdir().unwrap();
    let sleep = which_sleep();

    // A foreign executable whose cwd is this very home.
    let mut foreign = Child(
        std::process::Command::new(&sleep).arg("60").current_dir(home.path()).spawn().unwrap(),
    );
    let pid = foreign.0.id();
    assert!(matches!(check_identity(pid, home.path()), Err(Refusal::NotAcpmux(p, _)) if p == pid));

    // An executable named acpmux, running in another home.
    let fake = other.path().join("acpmux");
    std::fs::copy(&sleep, &fake).unwrap();
    let mut elsewhere = Child(
        std::process::Command::new(&fake).arg("60").current_dir(other.path()).spawn().unwrap(),
    );
    let epid = elsewhere.0.id();
    assert!(
        matches!(check_identity(epid, home.path()), Err(Refusal::OtherHome(p, _)) if p == epid),
        "{:?}",
        check_identity(epid, home.path())
    );
    // The same process is its own home's.
    assert_eq!(check_identity(epid, other.path()), Ok(epid));

    // A pid file naming either: no lock holder and no owner record, so verify and replace refuse.
    std::fs::write(home.path().join("daemon.lock"), format!("{pid}\n/x.sock\n")).unwrap();
    assert_eq!(verify(home.path()), Err(Refusal::NoHolder));
    let rt = tokio::runtime::Builder::new_current_thread().enable_all().build().unwrap();
    assert_eq!(rt.block_on(replace(home.path(), "test")), Err(Refusal::NoHolder));
    std::fs::write(other.path().join("daemon.lock"), format!("{epid}\n/x.sock\n")).unwrap();
    assert!(rt.block_on(replace(other.path(), "test")).is_err());

    std::thread::sleep(Duration::from_millis(200));
    assert!(alive(&mut foreign), "the foreign process was signalled");
    assert!(alive(&mut elsewhere), "the other home's process was signalled");
    assert!(!signal(1, 0) && !signal(0, 0), "init and the process group are never signalled");
}

fn which_sleep() -> PathBuf {
    ["/bin/sleep", "/usr/bin/sleep"]
        .into_iter()
        .map(PathBuf::from)
        .find(|p| p.exists())
        .expect("sleep")
}

// (b) at the unit level: one waiter a home, keyed by the home's path (any binary takes the same
// file), released when it drops.
#[test]
fn one_waiter_stands_a_home() {
    let home = tempfile::tempdir().unwrap();
    let first = stand(home.path()).expect("first stands");
    assert!(first.0.is_some());
    // Another open file description, as a second process (or another binary) would have.
    assert_eq!(stand(home.path()).err(), Some(std::process::id()));
    drop(first);
    assert!(stand(home.path()).is_ok(), "released when the waiter drops");
    assert!(says_waiter_stands(r#"{"ready":false,"lockHeld":true,"waiterStands":true}"#));
    assert!(!says_waiter_stands(r#"{"ready":false,"lockHeld":true}"#));
}

// A pid that answers at the socket its lock records is never replaced, beat or none.
#[test]
fn a_holder_answering_at_its_own_socket_is_not_hung() {
    let rt = tokio::runtime::Builder::new_current_thread().enable_all().build().unwrap();
    let home = tempfile::tempdir().unwrap();
    // Nothing listens anywhere: no answer.
    std::fs::write(home.path().join("daemon.lock"), "4242\n/nonexistent/acpmux.sock\n").unwrap();
    assert_eq!(rt.block_on(answers_somewhere(home.path(), 4242)), None);
}

// A stopped process is seen as stopped (it cannot handle SIGTERM); a running one is not.
#[cfg(target_os = "linux")]
#[test]
fn a_stopped_process_is_seen_as_stopped() {
    let mut child = Child(std::process::Command::new(which_sleep()).arg("30").spawn().unwrap());
    let pid = child.0.id();
    assert!(!is_stopped(pid));
    assert!(signal(pid, libc::SIGSTOP));
    let until = std::time::Instant::now() + S(5);
    while !is_stopped(pid) && std::time::Instant::now() < until {
        std::thread::sleep(Duration::from_millis(20));
    }
    assert!(is_stopped(pid));
    assert!(signal(pid, libc::SIGCONT));
    assert!(alive(&mut child));
    assert!(!is_stopped(u32::MAX - 1), "no such process is not stopped");
    assert!(STOPPED_TERM_WAIT < TERM_WAIT);
}

// The candidate probes run together: three silent candidates cost one probe bound, not three.
#[test]
fn candidate_probes_share_one_bound() {
    let rt = tokio::runtime::Builder::new_current_thread().enable_all().build().unwrap();
    let home = tempfile::tempdir().unwrap();
    std::fs::write(home.path().join("daemon.lock"), "4242\n/nonexistent/a.sock\n").unwrap();
    let t = std::time::Instant::now();
    assert_eq!(rt.block_on(answers_somewhere(home.path(), 4242)), None);
    assert!(t.elapsed() < PROBE_BOUND, "{:?}", t.elapsed());
}

#[test]
fn a_bundle_daemon_run_through_the_acpmux_symlink_is_acpmux() {
    // NIGHTLY: `bin/acpmux -> cmux`; the kernel names the holder `.../bin/cmux`.
    let holder = Path::new("/Applications/cmux NIGHTLY.app/Contents/Resources/bin/cmux");
    let started_as = Path::new("/Applications/cmux NIGHTLY.app/Contents/Resources/bin/acpmux");
    let resolved = Path::new("/Applications/cmux NIGHTLY.app/Contents/Resources/bin/cmux");
    assert!(!is_acpmux_exe_of(holder, [started_as]), "the old check: refused");
    assert!(is_acpmux_exe_of(holder, [started_as, resolved]));
    // A holder left at a retired bundle's path after an update is the same program.
    let retired = Path::new(
        "/Users/x/.local/state/nightly-update/backup/retired/cmux NIGHTLY.app.1/Contents/Resources/bin/cmux",
    );
    assert!(is_acpmux_exe_of(retired, [started_as, resolved]));
    assert!(!is_acpmux_exe_of(Path::new("/bin/sleep"), [started_as, resolved]));
}

// The idle census's 3 s budget stretches with the load: a 15-core Mac at load ~195
// (2026-12-07) took 1.8-2.6 s for `ps -axo` alone, so every idle pass missed a fixed 3 s and 532
// of 2,000 idle refusals were "not known".
#[test]
fn the_census_budget_stretches_with_the_load_and_stops_at_the_cap() {
    assert_eq!(stretched(S(3), None, 15), S(3), "an unreadable load: the base");
    assert_eq!(
        stretched(S(3), Some(4.0), 15),
        S(3),
        "under one runnable thread per core: the base"
    );
    assert_eq!(stretched(S(3), Some(45.0), 15), S(9));
    assert_eq!(stretched(S(3), Some(195.0), 15), S(24), "at most 8x");
    assert_eq!(stretched(S(3), Some(f64::NAN), 15), S(3));
}

// A waiter that was not scheduled (the host stalled) reads none of the gap as the holder's: on
// 2026-12-07 05:09:08Z a `gh-read` waiter woke from "this machine did not run for 17s" and
// SIGTERM'd the daemon 90 ms later.
#[test]
fn a_starved_waiter_starts_the_unanswered_window_again() {
    let t0 = std::time::Instant::now();
    let planned = S(5) + Duration::from_millis(250);
    let mut watch = Watch::with_cap(42, t0, t0, BUSY_CAP);
    let (unanswered, why) = watch.look(t0 + S(5), planned, Some(0));
    assert_eq!((unanswered, why), (S(5), None));
    // The waiter's next look comes 18 s later: it did not run.
    let (unanswered, why) = watch.look(t0 + S(23), planned, Some(0));
    assert!(matches!(why, Some(Restarted::WaiterStalled(_))), "{why:?}");
    assert_eq!(unanswered, Duration::ZERO);
    assert!(!stalled(unanswered, Some((Phase::Serving, S(23))), bounds()));
    // Looks on time after it, holder silent and idle: the bound counts from the restart.
    let mut at = t0 + S(23);
    let mut last = Duration::ZERO;
    for _ in 0..4 {
        at += S(4);
        let (u, why) = watch.look(at, planned, Some(0));
        assert_eq!(why, None);
        last = u;
    }
    assert_eq!(last, S(16));
    assert!(stalled(last, Some((Phase::Serving, S(39))), bounds()));
}

// A holder using CPU is busy, not hung, until the cap; then the stall rule applies again.
#[test]
fn a_busy_holder_is_not_hung_until_the_cap() {
    let t0 = std::time::Instant::now();
    let planned = S(5) + Duration::from_millis(250);
    let mut watch = Watch::with_cap(42, t0, t0, BUSY_CAP);
    let mut cpu = 0u64;
    let mut at = t0;
    let _ = watch.look(at, planned, Some(cpu));
    // 4 s turns, 2 s of CPU each: busy.
    while at < t0 + BUSY_CAP - S(4) {
        at += S(4);
        cpu += 2_000_000_000;
        let (u, why) = watch.look(at, planned, Some(cpu));
        assert!(matches!(why, Some(Restarted::HolderBusy(_))), "{why:?}");
        assert_eq!(u, Duration::ZERO);
    }
    // Past the cap a spinning holder counts as unanswered again.
    let mut last = Duration::ZERO;
    for _ in 0..6 {
        at += S(4);
        cpu += 2_000_000_000;
        let (u, why) = watch.look(at, planned, Some(cpu));
        assert_eq!(why, None);
        last = u;
    }
    assert!(last >= SERVING_STALL, "{last:?}");
}

// A holder that uses next to no CPU (a wedged runtime: a timer thread, a sampler) is not busy.
#[test]
fn an_idle_holder_is_not_busy() {
    let t0 = std::time::Instant::now();
    let planned = S(5) + Duration::from_millis(250);
    let mut watch = Watch::with_cap(42, t0, t0, BUSY_CAP);
    let mut cpu = 1_000u64;
    let mut at = t0;
    let _ = watch.look(at, planned, Some(cpu));
    for _ in 0..5 {
        at += S(4);
        cpu += 5_000_000; // 5 ms a turn
        let (_, why) = watch.look(at, planned, Some(cpu));
        assert_eq!(why, None);
    }
    // An unreadable CPU time is no evidence either way.
    let (u, why) = watch.look(at + S(4), planned, None);
    assert_eq!(why, None);
    assert_eq!(u, S(24));
}
