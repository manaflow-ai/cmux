use super::*;

#[test]
fn conflicts_post_once_and_alerts_dedupe() {
    let mut notices = Notices::default();
    let mut posted = Vec::new();
    let conflict = Event::Conflict { path: "a.txt".into(), copy: "a (Mac).txt".into() };
    let alert = Event::Alert { reason: "skipped big.bin: over 512 MB".into() };
    for _ in 0..3 {
        notices.see(&conflict, |t, b| posted.push(format!("{t}: {b}")));
        notices.see(&alert, |t, b| posted.push(format!("{t}: {b}")));
    }
    assert_eq!(posted.len(), 2, "{posted:?}");
    assert!(posted[0].contains("a (Mac).txt"));
}

#[test]
fn short_outage_is_not_posted() {
    let mut notices = Notices::default();
    let mut posted = Vec::new();
    notices.see(&Event::Offline { reason: "dial".into() }, |_, _| {});
    assert!(!notices.tick("dial", |t, _| posted.push(t.to_string())));
    notices.see(&Event::Online { paths: 0, took: Duration::ZERO }, |t, _| {
        posted.push(t.to_string());
    });
    assert!(posted.is_empty(), "{posted:?}");
}

#[test]
fn refusals_that_stop() {
    assert!(final_refusal(&std::io::Error::other("sync.denied: no")));
    assert!(!final_refusal(&std::io::Error::other("sync.busy: later")));
    assert!(!final_refusal(&std::io::Error::other("connection refused")));
}
