//! `bg_notify.rs`'s idle bench (its doc there).

use super::*;
use std::time::{Duration, Instant};

fn watch_thread_switches() -> u64 {
    let task = std::fs::read_dir("/proc/self/task")
        .unwrap()
        .flatten()
        .find(|t| {
            std::fs::read_to_string(t.path().join("comm"))
                .is_ok_and(|c| c.trim() == "acpmux-bg-watch")
        })
        .expect("the watcher thread runs");
    std::fs::read_to_string(task.path().join("status"))
        .unwrap()
        .lines()
        .filter(|l| l.contains("ctxt_switches:"))
        .filter_map(|l| l.split_whitespace().nth(1)?.parse::<u64>().ok())
        .sum()
}

#[test]
#[ignore = "bench: run alone with --ignored --nocapture"]
fn bg_watch_idle_bench() {
    let dir = cmux_unix_socket::short_test_dir("bg-bench");
    let (tx, rx) = std::sync::mpsc::channel::<Instant>();
    let mut held = Vec::new();
    for i in 0..50 {
        let path = dir.path().join(format!("b{i}.lock"));
        let file = crate::home_fs::create_file(&path).unwrap();
        held.push(
            cmux_file_lock::FileLock::try_take(file, cmux_file_lock::Kind::Exclusive).unwrap(),
        );
        let tx = tx.clone();
        watcher().watch(
            path,
            0xbe_0001,
            "bench".into(),
            || true,
            move || {
                let _ = tx.send(Instant::now());
            },
        );
    }
    std::thread::sleep(Duration::from_secs(2));
    let before = watch_thread_switches();
    std::thread::sleep(Duration::from_secs(10));
    let wakes = watch_thread_switches() - before;
    let mut delays = Vec::new();
    for lock in held.drain(..).take(30) {
        let let_go = Instant::now();
        drop(lock);
        let fired = rx.recv_timeout(Duration::from_secs(60)).expect("its end fired");
        delays.push(fired.duration_since(let_go).as_secs_f64() * 1000.0);
        // Apart from the tick, so each delay is its own.
        std::thread::sleep(Duration::from_millis(137));
    }
    delays.sort_by(f64::total_cmp);
    println!(
        "BENCH bg_watch idle_switches_10s={wakes} end_delay_ms p50={:.3} p90={:.3} max={:.3}",
        delays[delays.len() / 2],
        delays[delays.len() * 9 / 10],
        delays[delays.len() - 1]
    );
}
