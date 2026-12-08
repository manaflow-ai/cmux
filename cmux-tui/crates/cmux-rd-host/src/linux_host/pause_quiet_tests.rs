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
