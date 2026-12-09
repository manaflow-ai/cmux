use super::Mutex;
use std::sync::Arc;
use std::time::{Duration, Instant};

/// The slow holder seam: a thread holds the lock for 2 s. Eight tasks wait on it on a
/// two-worker runtime, and another task (a hello, a `status`) still runs in under 500 ms.
/// With a std mutex, both workers park and it waits the whole 2 s.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn waiters_leave_the_workers_free() {
    let lock = Arc::new(Mutex::new(0u32));
    let (held_tx, held_rx) = std::sync::mpsc::channel();
    let holder = std::thread::spawn({
        let lock = lock.clone();
        move || {
            let _held = lock.lock().unwrap();
            held_tx.send(()).unwrap();
            std::thread::sleep(Duration::from_secs(2));
        }
    });
    held_rx.recv_timeout(Duration::from_secs(10)).expect("the slow holder never took the lock");
    let waiters: Vec<_> = (0..8)
        .map(|_| {
            let lock = lock.clone();
            tokio::spawn(async move { *lock.lock().unwrap() += 1 })
        })
        .collect();
    tokio::time::sleep(Duration::from_millis(100)).await;
    let started = Instant::now();
    tokio::time::timeout(Duration::from_secs(5), tokio::spawn(async {})).await.unwrap().unwrap();
    let took = started.elapsed();
    assert!(took < Duration::from_millis(500), "a task waited {took:?} for a free worker");
    for waiter in waiters {
        tokio::time::timeout(Duration::from_secs(5), waiter).await.unwrap().unwrap();
    }
    holder.join().unwrap();
    assert_eq!(*lock.lock().unwrap(), 8);
}

/// A writer waits behind a long reader, and on macOS every new reader queues behind that
/// writer: those readers' waits leave the workers too.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn rwlock_waiters_leave_the_workers_free() {
    let lock = Arc::new(super::RwLock::new(()));
    let (held_tx, held_rx) = std::sync::mpsc::channel();
    let reader = std::thread::spawn({
        let lock = lock.clone();
        move || {
            let _held = lock.read().unwrap();
            held_tx.send(()).unwrap();
            std::thread::sleep(Duration::from_secs(2));
        }
    });
    held_rx.recv_timeout(Duration::from_secs(10)).expect("the slow holder never took the lock");
    let writer = tokio::spawn({
        let lock = lock.clone();
        async move { drop(lock.write().unwrap()) }
    });
    tokio::time::sleep(Duration::from_millis(50)).await;
    let readers: Vec<_> = (0..8)
        .map(|_| {
            let lock = lock.clone();
            tokio::spawn(async move { drop(lock.read().unwrap()) })
        })
        .collect();
    tokio::time::sleep(Duration::from_millis(100)).await;
    let started = Instant::now();
    tokio::time::timeout(Duration::from_secs(5), tokio::spawn(async {})).await.unwrap().unwrap();
    let took = started.elapsed();
    assert!(took < Duration::from_millis(500), "a task waited {took:?} for a free worker");
    tokio::time::timeout(Duration::from_secs(5), writer).await.unwrap().unwrap();
    for reader in readers {
        tokio::time::timeout(Duration::from_secs(5), reader).await.unwrap().unwrap();
    }
    reader.join().unwrap();
}

#[test]
fn a_poisoned_lock_still_answers() {
    let lock = Arc::new(Mutex::new(()));
    let poisoner = lock.clone();
    let _ = std::thread::spawn(move || {
        let _held = poisoner.lock().unwrap();
        panic!("poison it");
    })
    .join();
    assert!(lock.lock().is_err());
    drop(lock.lock().unwrap_or_else(std::sync::PoisonError::into_inner));
}

/// Starts a thread that holds a read of `lock` until `done` is dropped; returns once it holds it.
fn hold_read(
    lock: &Arc<super::RwLock<()>>,
) -> (std::thread::JoinHandle<()>, std::sync::mpsc::Sender<()>) {
    let (held_tx, held_rx) = std::sync::mpsc::channel();
    let (done_tx, done_rx) = std::sync::mpsc::channel::<()>();
    let holder = std::thread::spawn({
        let lock = lock.clone();
        move || {
            let _held = lock.read().unwrap();
            held_tx.send(()).unwrap();
            let _ = done_rx.recv_timeout(Duration::from_secs(30));
        }
    });
    held_rx.recv_timeout(Duration::from_secs(10)).expect("the long read never took the lock");
    (holder, done_tx)
}

/// Behind a long (background) read, `write_unless` stays out of the lock's queue: reads that
/// come after it still get in (a queued `write` holds them all until the long read ends), and
/// the writer takes the lock once the long read is done.
#[test]
fn a_writer_behind_a_slow_read_holds_no_reader_behind_it() {
    let lock = Arc::new(super::RwLock::new(()));
    let slow = Arc::new(std::sync::atomic::AtomicBool::new(true));
    let (long_read, done) = hold_read(&lock);
    let (wrote_tx, wrote_rx) = std::sync::mpsc::channel();
    let writer = std::thread::spawn({
        let (lock, slow) = (lock.clone(), slow.clone());
        move || {
            let guard = lock
                .write_unless(
                    || slow.load(std::sync::atomic::Ordering::SeqCst),
                    Duration::from_secs(60),
                )
                .unwrap();
            drop(guard);
            wrote_tx.send(()).unwrap();
        }
    });
    for _ in 0..40 {
        assert!(lock.0.try_read().is_ok(), "a read queued behind the writer");
        std::thread::sleep(Duration::from_millis(5));
    }
    assert!(wrote_rx.try_recv().is_err(), "the writer took the lock under the long read");
    slow.store(false, std::sync::atomic::Ordering::SeqCst);
    drop(done);
    long_read.join().unwrap();
    wrote_rx.recv_timeout(Duration::from_secs(10)).expect("the writer never took the lock");
    writer.join().unwrap();
}

/// Behind short reads only, `write_unless` queues at once as `write` does (new reads wait
/// behind it), so reads that keep overlapping never starve it.
#[test]
fn a_writer_behind_short_reads_queues_at_once() {
    let lock = Arc::new(super::RwLock::new(()));
    let (read, done) = hold_read(&lock);
    let writer = std::thread::spawn({
        let lock = lock.clone();
        move || drop(lock.write_unless(|| false, Duration::from_secs(60)).unwrap())
    });
    let deadline = Instant::now() + Duration::from_secs(10);
    while lock.0.try_read().is_ok() && Instant::now() < deadline {
        std::thread::sleep(Duration::from_millis(5));
    }
    let queued = lock.0.try_read().is_err();
    drop(done);
    read.join().unwrap();
    writer.join().unwrap();
    assert!(queued, "the writer did not queue behind a short read");
}

/// `qos::background` marks its thread for `write_unless`'s callers, and puts it back after.
#[test]
fn background_work_is_marked_on_its_thread() {
    assert!(!crate::qos::in_background());
    assert!(crate::qos::background(crate::qos::in_background));
    assert!(!crate::qos::in_background());
}

/// A read `read_held` took in background work counts as slow while it lives: `write_unless_slow`
/// stays out of the queue behind it, and the count is back to none once it is let go.
#[test]
fn a_background_read_held_keeps_the_writer_out_of_the_queue() {
    let lock = Arc::new(super::RwLock::new(()));
    let (held_tx, held_rx) = std::sync::mpsc::channel();
    let (done_tx, done_rx) = std::sync::mpsc::channel::<()>();
    let checkpoint = std::thread::spawn({
        let lock = lock.clone();
        move || {
            crate::qos::background(|| {
                let _held = lock.read_held();
                held_tx.send(()).unwrap();
                let _ = done_rx.recv_timeout(Duration::from_secs(30));
            })
        }
    });
    held_rx.recv_timeout(Duration::from_secs(10)).expect("the checkpoint never took the lock");
    assert_eq!(lock.1.load(std::sync::atomic::Ordering::SeqCst), 1);
    let (wrote_tx, wrote_rx) = std::sync::mpsc::channel();
    let writer = std::thread::spawn({
        let lock = lock.clone();
        move || {
            drop(lock.write_unless_slow().unwrap());
            wrote_tx.send(()).unwrap();
        }
    });
    for _ in 0..40 {
        drop(lock.read_held());
        std::thread::sleep(Duration::from_millis(5));
    }
    assert!(wrote_rx.try_recv().is_err(), "the writer took the lock under the checkpoint's read");
    drop(done_tx);
    checkpoint.join().unwrap();
    wrote_rx.recv_timeout(Duration::from_secs(10)).expect("the writer never took the lock");
    writer.join().unwrap();
    assert_eq!(lock.1.load(std::sync::atomic::Ordering::SeqCst), 0);
}
