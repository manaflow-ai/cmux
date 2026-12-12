use super::*;

#[test]
fn only_a_last_handed_off_line_hands_off() {
    assert!(handed_off("o/r#1 requested\nacpmux: handed off: the land queue tells you\n\n"));
    assert!(!handed_off("acpmux: handed off: x\nthen it failed"));
    assert!(!handed_off("o/r#1 requested; the daemon takes it next tick"));
    assert!(!handed_off(""));
}

#[test]
fn a_handed_off_end_into_an_idle_chat_is_dropped() {
    let dir = tempfile::tempdir().unwrap();
    let mut out = bg_run::Spool::create(dir.path(), "t1", 1 << 20).unwrap();
    out.write(b"o/r#1 requested\nacpmux: handed off: the land queue tells you\n").unwrap();
    let mark = dir.path().join("t1.notified");
    assert!(!drops_end(dir.path(), "t1", false, true, &mark), "a failure is news");
    assert!(!drops_end(dir.path(), "t1", true, false, &mark), "a running turn takes it");
    assert!(!mark.exists());
    assert!(drops_end(dir.path(), "t1", true, true, &mark));
    assert!(mark.exists(), "a dropped end counts as sent");
    let mut plain = bg_run::Spool::create(dir.path(), "t2", 1 << 20).unwrap();
    plain.write(b"done\n").unwrap();
    assert!(!drops_end(dir.path(), "t2", true, true, &dir.path().join("t2.notified")));
}
