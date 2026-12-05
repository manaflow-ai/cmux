use super::super::*;
use super::*;
use crate::session_identity::SessionReceipt;
use std::sync::mpsc;
use std::time::Duration;

fn row(peer: &str, mux: &str) -> (String, RemoteSession) {
    let receipt = SessionReceipt::new(peer, mux, None, 0);
    let summary = json!({"sessionId": mux, "peer": peer, "status": "running"});
    (receipt.qualified_id(), RemoteSession { peer: peer.into(), summary: summary.into(), receipt })
}

fn table_of(peers: usize, per_peer: usize) -> RemoteTable {
    let table = RemoteTable::default();
    {
        let mut rows = table.write();
        for p in 0..peers {
            for s in 0..per_peer {
                let (key, r) = row(&format!("peer-{p}"), &format!("s{s}"));
                rows.insert(key, r);
            }
        }
    }
    table
}

/// cmux#40935's class: a reader in the middle of a walk over 12,000 rows, as long as it
/// likes, never holds up a write. Under the old mutex the write below waited forever.
#[test]
fn a_slow_reader_never_stalls_a_writer() {
    let table = Arc::new(table_of(30, 400));
    let (started_tx, started) = mpsc::channel();
    let (release, release_rx) = mpsc::channel::<()>();
    let reader = {
        let table = table.clone();
        std::thread::spawn(move || {
            let rows = table.read();
            started_tx.send(()).unwrap();
            // Still "walking" until released.
            release_rx.recv().unwrap();
            rows.len()
        })
    };
    started
        .recv_timeout(std::time::Duration::from_secs(30))
        .expect("the reader never started its walk");
    let (done_tx, done) = mpsc::channel();
    let writer = {
        let table = table.clone();
        std::thread::spawn(move || {
            let (key, r) = row("peer-new", "s0");
            table.write().insert(key, r);
            done_tx.send(()).unwrap();
        })
    };
    let finished = done.recv_timeout(Duration::from_secs(5));
    // Released either way, so a failure reports instead of hanging.
    release.send(()).unwrap();
    assert!(finished.is_ok(), "a write waited behind a reader holding a snapshot");
    writer.join().unwrap();
    assert_eq!(reader.join().unwrap(), 12_000, "the reader kept the version it loaded");
    assert_eq!(table.read().len(), 12_001, "the write is published");
}

/// Writers take turns, each starting from the one before's table: none is lost.
#[test]
fn writers_serialize_and_publish_in_order() {
    let table = Arc::new(RemoteTable::default());
    let writers: Vec<_> = ["a", "b"]
        .into_iter()
        .map(|peer| {
            let table = table.clone();
            std::thread::spawn(move || {
                for s in 0..1_000 {
                    let (key, r) = row(peer, &format!("s{s}"));
                    table.write().insert(key, r);
                }
            })
        })
        .collect();
    for w in writers {
        w.join().unwrap();
    }
    let rows = table.read();
    assert_eq!(rows.len(), 2_000);
    assert_eq!(rows.writes, 2_000);
    assert_eq!(rows.peer_counts().get("a"), Some(&1_000));
}

/// A fence waits for a writer in flight and holds the next one off; `settled` sees every
/// write that published before it.
#[test]
fn a_fence_orders_against_writers() {
    let table = Arc::new(table_of(1, 1));
    let fence = table.fence();
    assert!(table.try_write().is_none(), "a fence keeps writers out");
    let writer = {
        let table = table.clone();
        std::thread::spawn(move || {
            let (key, r) = row("peer-1", "s0");
            table.write().insert(key, r);
        })
    };
    std::thread::sleep(Duration::from_millis(50));
    assert_eq!(table.read().len(), 1, "no write lands while the fence is held");
    drop(fence);
    writer.join().unwrap();
    assert_eq!(table.settled().len(), 2);
    assert!(table.try_write().is_some());
}

/// a fleet host, 2026-11-27: with the writer lock held by a preempted thread, every peer's
/// notice loop that wanted it parked its tokio worker on the mutex, and with every worker parked
/// nothing else on the runtime ran (an inbox read hung 60 s, admission leases lapsed). Here two
/// workers and eight waiting writers: a task that takes no lock (an inbox read's stand-in) must
/// still answer while the lock is held. Waited for in place, both workers park and it never runs.
#[test]
fn writers_waiting_on_a_held_lock_never_park_the_runtime() {
    let table = Arc::new(RemoteTable::default());
    let rt =
        tokio::runtime::Builder::new_multi_thread().worker_threads(2).enable_all().build().unwrap();
    let held = table.fence();
    let before = RemoteTable::contended();
    let waiters: Vec<_> = (0..8)
        .map(|_| {
            let table = Arc::clone(&table);
            rt.spawn(async move {
                drop(table.write());
            })
        })
        .collect();
    // The waiters reach the lock first.
    std::thread::sleep(Duration::from_millis(100));
    let (tx, rx) = mpsc::channel();
    let started = std::time::Instant::now();
    rt.spawn(async move {
        tokio::task::yield_now().await;
        let _ = tx.send(());
    });
    let answered = rx.recv_timeout(Duration::from_secs(2));
    let took = started.elapsed();
    drop(held);
    for w in waiters {
        rt.block_on(w).unwrap();
    }
    assert!(answered.is_ok(), "a task that takes no lock waited {took:?} behind a held rows lock");
    assert!(took < Duration::from_millis(500), "it answered in {took:?}");
    assert!(RemoteTable::contended() - before >= 8);
}

/// A write wakes the lane-death watch (`lane_death_watch.rs`), which waits for one with no
/// timer: one stored wake, so a write made while the watch is busy is not lost.
#[tokio::test]
async fn idle_wake_a_write_wakes_the_change_watch() {
    let table = RemoteTable::default();
    let changes = table.changes();
    {
        let (key, r) = row("peer-a", "s1");
        table.write().insert(key, r);
    }
    tokio::time::timeout(Duration::from_secs(5), changes.notified())
        .await
        .expect("a published write did not wake the watch");
    assert!(
        tokio::time::timeout(Duration::from_millis(50), changes.notified()).await.is_err(),
        "one write woke the watch twice"
    );
}
