use super::*;

/// Model a worker whose AX teardown cannot finish until the test releases it.
/// The return signal must arrive before that release. The timeout is only a
/// deadlock watchdog, not a performance threshold.
#[test]
fn dropping_a_watch_leaves_cleanup_to_its_capped_worker() {
    let pid = -10101;
    let place = Place::take(pid).expect("test worker slot");
    let stop = Arc::new(AtomicBool::new(false));
    let (release_tx, release_rx) = std::sync::mpsc::channel();
    let (clean_tx, clean_rx) = std::sync::mpsc::channel();
    let thread = std::thread::spawn(move || {
        let _ = release_rx.recv();
        drop(place);
        let _ = clean_tx.send(());
    });
    let watch = AxWatch {
        signals: Arc::new(Mutex::new(Signals::default())),
        changed: Arc::new(Condvar::new()),
        stop: stop.clone(),
        listening: true,
        started: Instant::now(),
        thread: Some(thread),
    };
    let (returned_tx, returned_rx) = std::sync::mpsc::channel();
    let caller = std::thread::spawn(move || {
        drop(watch);
        let _ = returned_tx.send(());
    });
    let returned = returned_rx.recv_timeout(Duration::from_secs(5));
    let stopped = stop.load(Ordering::Acquire);
    let occupied = live().get(&pid).copied();
    // Always let the worker and caller finish, including on a regression.
    let _ = release_tx.send(());
    clean_rx.recv_timeout(Duration::from_secs(5)).expect("worker released its slot");
    caller.join().expect("caller returned");
    assert!(returned.is_ok(), "the action waited for observer cleanup");
    assert!(stopped, "the observer was asked to stop");
    assert_eq!(occupied, Some(1), "cleanup still owns the per-app slot");
    assert_eq!(live().get(&pid).copied(), None);
}
