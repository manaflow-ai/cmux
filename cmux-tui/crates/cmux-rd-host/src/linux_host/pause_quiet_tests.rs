use super::*;

const S: fn(u64) -> Duration = Duration::from_secs;

#[test]
fn a_clock_gap_or_the_bound_ends_the_quiet() {
    // A plain tick: quiet goes on.
    assert!(still_quiet(RESUME_LOOK, RESUME_LOOK, RESUME_LOOK, S(30)));
    // A pause the monotonic clock counts.
    assert!(!still_quiet(RESUME_LOOK, S(1542), S(1542), S(1543)));
    // A pause only the wall clock counts.
    assert!(!still_quiet(RESUME_LOOK, RESUME_LOOK, S(600), S(2)));
    // No resume seen: the bound ends it.
    assert!(!still_quiet(RESUME_LOOK, RESUME_LOOK, RESUME_LOOK, QUIET_BOUND));
    // A wall clock set back is no resume.
    assert!(still_quiet(RESUME_LOOK, RESUME_LOOK, Duration::ZERO, S(2)));
}

#[test]
fn each_new_mark_closes_once_and_an_old_one_never() {
    let t0 = SystemTime::UNIX_EPOCH + S(1_000_000);
    // A mark already there at start is an earlier pause's.
    let mut watch = PauseWatch { seen: Some(t0) };
    assert!(!watch.fresh(Some(t0), t0 + S(1)));
    // No mark: nothing.
    assert!(!watch.fresh(None, t0 + S(1)));
    // A new mark acts once.
    assert!(watch.fresh(Some(t0 + S(10)), t0 + S(10)));
    assert!(!watch.fresh(Some(t0 + S(10)), t0 + S(11)));
    // A mark written long before it is first read (the host was stuck) is no pause now.
    assert!(!watch.fresh(Some(t0 + S(20)), t0 + S(20) + FRESH + S(1)));
    // The next pause acts again.
    assert!(watch.fresh(Some(t0 + S(100)), t0 + S(100)));
    // A first mark with none before it.
    let mut first = PauseWatch { seen: None };
    assert!(first.fresh(Some(t0), t0));
}

#[test]
fn the_mark_is_read_from_its_file() {
    let dir = std::env::temp_dir().join(format!("cmux-rd-pause-quiet-{}", std::process::id()));
    std::fs::create_dir_all(&dir).unwrap();
    let file = dir.join("pausing");
    assert_eq!(mark_at(&file), None);
    let mut watch = PauseWatch::new(&file);
    std::fs::write(&file, b"1").unwrap();
    assert!(watch.fresh(mark_at(&file), SystemTime::now()));
    std::fs::remove_dir_all(&dir).unwrap();
}

#[test]
fn host_watch_wakes_on_pausing_and_identity_and_sleeps_full_ping_when_idle() -> std::io::Result<()>
{
    let base = std::env::temp_dir().join(format!("cmux-rd-host-watch-{}", std::process::id()));
    let run_dir = base.join("run");
    let cfg_dir = base.join("cfg");
    let join_dir = base.join("join");
    std::fs::create_dir_all(&run_dir)?;
    std::fs::create_dir_all(&cfg_dir)?;
    std::fs::create_dir_all(&join_dir)?;
    let mark = run_dir.join("cmux-pausing");

    let mut watch = HostWatch::new(&mark, &cfg_dir, Some(&join_dir));
    assert!(watch.watches_pause());
    assert!(watch.watches_identity());
    assert!(watch.raw_fd().is_some());

    // Idle with healthy inotify: sleeps the full 30 s keepalive interval (not 50 ms, 1 s, or 2 s).
    assert_eq!(
        watch.next_timeout(false, S(30), S(2), S(1)),
        S(30),
        "idle linux-host must sleep until next keepalive ping"
    );
    // Actively serving a session: respects the 1 s consent cadence.
    assert_eq!(watch.next_timeout(true, S(30), S(2), S(1)), S(1));

    // Unrelated file in /run must not trigger a pausing check.
    std::fs::write(run_dir.join("unrelated"), b"x")?;
    let ev = watch.drain();
    assert!(!ev.pause && !ev.dir && !ev.join);

    // Writing the pausing mark sets `pause` immediately.
    std::fs::write(&mark, b"1")?;
    let ev = watch.drain();
    assert!(ev.pause && !ev.dir && !ev.join);

    // Updating a file in cfg_dir or join_dir sets `dir` / `join`.
    std::fs::write(cfg_dir.join("consent.json"), b"{}")?;
    std::fs::write(join_dir.join("machine-credential.json"), b"{}")?;
    let ev = watch.drain();
    assert!(!ev.pause && ev.dir && ev.join);

    std::fs::remove_dir_all(&base)?;
    Ok(())
}

#[test]
fn host_loop_checks_identity_immediately_after_registering_watches() -> std::io::Result<()> {
    let base = std::env::temp_dir().join(format!("cmux-rd-host-loop-init-{}", std::process::id()));
    let run_dir = base.join("run");
    let cfg_dir = base.join("cfg");
    let join_dir = base.join("join");
    std::fs::create_dir_all(&run_dir)?;
    std::fs::create_dir_all(&cfg_dir)?;
    std::fs::create_dir_all(&join_dir)?;
    let mark = run_dir.join("cmux-pausing");

    // Simulate a credential change that already happened before `HostLoop::new` registered watches.
    std::fs::write(join_dir.join("machine-credential.json"), br#"{"revoked":true}"#)?;
    let mut schedule = HostLoop::new(&mark, &cfg_dir, Some(&join_dir), S(30), S(1), S(2));
    assert!(
        schedule.identity_due(),
        "HostLoop must check identity immediately after registering watches"
    );
    assert!(
        schedule.pause_due(),
        "HostLoop must check pausing mark immediately after registering watches"
    );
    std::fs::remove_dir_all(&base)?;
    Ok(())
}
