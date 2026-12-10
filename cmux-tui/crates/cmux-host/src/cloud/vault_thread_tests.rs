use super::*;

#[test]
fn a_resume_pulls_now_and_queued_wakes_count_as_one() {
    let (wake, woken) = mpsc::sync_channel(1);
    let handle = VaultPull { wake };
    handle.wake();
    handle.wake();
    drop(handle);
    let mut passes = Vec::new();
    run(&woken, |resumed| {
        passes.push(resumed);
        EVERY
    });
    // The first pass at spawn, then one for the queued wake; the dropped handle ends it.
    assert_eq!(passes, [false, true]);
}
