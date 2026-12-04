use super::*;
use std::sync::atomic::{AtomicUsize, Ordering};

/// A push returns before a slow write ends, and changes queued meanwhile go in one batch, in
/// order.
#[test]
fn a_push_never_waits_on_the_disk_and_queued_changes_coalesce() {
    let batches = Arc::new(Mutex::new(Vec::<Vec<u32>>::new()));
    let gate = Arc::new((Mutex::new(false), Condvar::new()));
    let writer = {
        let batches = batches.clone();
        let gate = gate.clone();
        WriteBehind::new(move |batch: Vec<u32>| {
            // The first write holds until the test opens the gate: a disk that is stuck.
            let (open, cv) = &*gate;
            let mut open = open.lock().unwrap();
            while !*open {
                open = cv.wait(open).unwrap();
            }
            batches.lock().unwrap().push(batch);
        })
    };
    let started = Instant::now();
    for change in 0..5 {
        writer.push(change);
    }
    let took = started.elapsed();
    assert!(took < Duration::from_millis(500), "push waited on the write: {took:?}");
    assert!(!writer.flush(Duration::from_millis(20)), "the stuck write is still running");

    *gate.0.lock().unwrap() = true;
    gate.1.notify_all();
    assert!(writer.flush(Duration::from_secs(10)));
    let batches = batches.lock().unwrap().clone();
    assert!(batches.len() <= 2, "five changes during one write took {batches:?}");
    assert_eq!(batches.concat(), [0, 1, 2, 3, 4], "in queue order");
}

/// A write that panics leaves the writer usable.
#[test]
fn a_panicking_write_does_not_wedge_the_writer() {
    let writes = Arc::new(AtomicUsize::new(0));
    let writer = {
        let writes = writes.clone();
        WriteBehind::new(move |batch: Vec<bool>| {
            writes.fetch_add(1, Ordering::SeqCst);
            assert!(!batch.contains(&true), "boom");
        })
    };
    writer.push(true);
    assert!(writer.flush(Duration::from_secs(10)));
    writer.push(false);
    assert!(writer.flush(Duration::from_secs(10)));
    assert_eq!(writes.load(Ordering::SeqCst), 2);
}
