use std::fs;
use std::os::fd::AsRawFd;
use std::thread;
use std::time::{Duration, Instant};

use super::MuxMonitorWaiter;
use crate::remote_cli::daemon_lifecycle::{mux_monitor_disconnected, open_mux_monitor};

#[test]
fn sidecar_mux_monitor_waiter_blocks_silently_and_wakes_on_close_unlink_or_exit() {
    let directory = tempfile::tempdir().unwrap();
    let mux = directory.path().join("mux.sock");
    let listener = std::os::unix::net::UnixListener::bind(&mux).unwrap();
    let (accepted_tx, accepted_rx) = std::sync::mpsc::sync_channel(1);
    let (close_tx, close_rx) = std::sync::mpsc::sync_channel(1);
    let server = thread::spawn(move || {
        let (stream, _) = listener.accept().unwrap();
        accepted_tx.send(()).unwrap();
        close_rx.recv().unwrap();
        drop(stream);
    });
    let mut monitor = open_mux_monitor(&mux).unwrap();
    accepted_rx.recv().unwrap();
    let (runtime_rx, runtime_tx) = std::os::unix::net::UnixStream::pair().unwrap();
    runtime_rx.set_nonblocking(true).unwrap();

    let mut waiter = MuxMonitorWaiter::new(&monitor, &mux, Some(runtime_rx.as_raw_fd()), None);

    // 1. Completely idle for 300ms: zero spurious wakeups (legacy 250ms read timeout woke at 4 Hz).
    let idle_start = Instant::now();
    let woke_while_idle = waiter.wait(Some(Duration::from_millis(300))).unwrap();
    assert!(!woke_while_idle, "waiter woke spuriously while idle");
    assert!(idle_start.elapsed() >= Duration::from_millis(250));

    // 2. Runtime exit pipe closes: wakes immediately without polling.
    let wake_start = Instant::now();
    drop(runtime_tx);
    assert!(waiter.wait(Some(Duration::from_secs(2))).unwrap());
    assert!(
        wake_start.elapsed() < Duration::from_millis(200),
        "runtime exit wake took {:?}",
        wake_start.elapsed()
    );

    // 3. Re-arm with a fresh runtime pipe, then unlink the socket file: directory watch wakes immediately.
    let (runtime_rx2, _runtime_tx2) = std::os::unix::net::UnixStream::pair().unwrap();
    let mut waiter2 = MuxMonitorWaiter::new(&monitor, &mux, Some(runtime_rx2.as_raw_fd()), None);
    let unlink_start = Instant::now();
    fs::remove_file(&mux).unwrap();
    assert!(waiter2.wait(Some(Duration::from_secs(2))).unwrap());
    assert!(
        unlink_start.elapsed() < Duration::from_millis(200),
        "socket unlink wake took {:?}",
        unlink_start.elapsed()
    );
    assert!(mux_monitor_disconnected(&mut monitor, &mux).unwrap());

    // 4. Server closes socket: wakes immediately even if the file path still exists.
    let mux2 = directory.path().join("mux2.sock");
    let listener2 = std::os::unix::net::UnixListener::bind(&mux2).unwrap();
    let (a2_tx, a2_rx) = std::sync::mpsc::sync_channel(1);
    let (c2_tx, c2_rx) = std::sync::mpsc::sync_channel(1);
    let server2 = thread::spawn(move || {
        let (stream, _) = listener2.accept().unwrap();
        a2_tx.send(()).unwrap();
        c2_rx.recv().unwrap();
        drop(stream);
    });
    let mut monitor2 = open_mux_monitor(&mux2).unwrap();
    a2_rx.recv().unwrap();
    let mut waiter3 = MuxMonitorWaiter::new(&monitor2, &mux2, None, None);
    let close_start = Instant::now();
    c2_tx.send(()).unwrap();
    server2.join().unwrap();
    assert!(waiter3.wait(Some(Duration::from_secs(2))).unwrap());
    assert!(
        close_start.elapsed() < Duration::from_millis(200),
        "server close wake took {:?}",
        close_start.elapsed()
    );
    assert!(mux_monitor_disconnected(&mut monitor2, &mux2).unwrap());

    close_tx.send(()).unwrap();
    server.join().unwrap();
}
