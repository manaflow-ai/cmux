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
        stopper: Arc::new(Mutex::new(None)),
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

#[test]
fn run_loop_stopper_eliminates_idle_wakeups_and_wakes_immediately() {
    let stop = Arc::new(AtomicBool::new(false));
    let stopper: Arc<Mutex<Option<RunLoopStopper>>> = Arc::new(Mutex::new(None));
    let wakeups = Arc::new(std::sync::atomic::AtomicUsize::new(0));
    let (ready_tx, ready_rx) = std::sync::mpsc::channel();
    let (done_tx, done_rx) = std::sync::mpsc::channel();

    let stop_t = stop.clone();
    let stopper_t = stopper.clone();
    let wakeups_t = wakeups.clone();
    let handle = std::thread::spawn(move || {
        let mode = Cf::string("com.cmuxterm.cu.watch.test").expect("cf mode string");
        let rl = unsafe { CFRunLoopGetCurrent() };
        let (h, src) = RunLoopStopper::attach(rl, &mode).expect("attach stopper");
        *stopper_t.lock().unwrap() = Some(h);
        let _ = ready_tx.send(());
        while !stop_t.load(Ordering::Acquire) {
            unsafe { CFRunLoopRunInMode(mode.ptr(), EVENT_DRIVEN_SLICE_SECS, 0) };
            wakeups_t.fetch_add(1, Ordering::Relaxed);
        }
        *stopper_t.lock().unwrap() = None;
        unsafe {
            CFRunLoopRemoveSource(rl, src.ptr(), mode.ptr());
            CFRunLoopSourceInvalidate(src.ptr());
        }
        let _ = done_tx.send(());
    });

    ready_rx.recv_timeout(Duration::from_secs(2)).expect("run loop ready");
    // Idle for 250ms: legacy 50ms polling woke 5 times; event-driven wakes 0 times.
    std::thread::sleep(Duration::from_millis(250));
    assert_eq!(
        wakeups.load(Ordering::Relaxed),
        0,
        "event-driven run loop must not wake while idle"
    );

    let t0 = Instant::now();
    stop.store(true, Ordering::Release);
    stopper.lock().unwrap().as_ref().unwrap().signal();
    done_rx.recv_timeout(Duration::from_secs(2)).expect("run loop stopped");
    let wake_latency = t0.elapsed();
    handle.join().expect("thread joined");

    assert_eq!(wakeups.load(Ordering::Relaxed), 1, "expected exactly one wake on stop");
    assert!(
        wake_latency < Duration::from_millis(50),
        "event-driven stop took {wake_latency:?} (should be sub-millisecond)"
    );
}

#[test]
fn run_loop_stopper_signaled_before_run_never_loses_wakeup() {
    let mode = Cf::string("com.cmuxterm.cu.watch.presignal").expect("cf mode string");
    let rl = unsafe { CFRunLoopGetCurrent() };
    let (h, src) = RunLoopStopper::attach(rl, &mode).expect("attach stopper");
    // Signal BEFORE entering CFRunLoopRunInMode: sticky version-0 source must fire immediately.
    h.signal();
    let t0 = Instant::now();
    unsafe { CFRunLoopRunInMode(mode.ptr(), EVENT_DRIVEN_SLICE_SECS, 0) };
    let elapsed = t0.elapsed();
    drop(h);
    unsafe {
        CFRunLoopRemoveSource(rl, src.ptr(), mode.ptr());
        CFRunLoopSourceInvalidate(src.ptr());
    }
    assert!(elapsed < Duration::from_millis(50), "pre-signaled run loop blocked for {elapsed:?}");
}
