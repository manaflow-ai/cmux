//! The pathological inputs of two fast paths, timed against the code they replaced
//! (`scripts/measure/worst-case-inputs.md`): the reverse log scan (#83976,
//! `store/log_line_reference.rs`) and the history fold's turn ring (#84131,
//! `hub/history_fold_reference.rs`). Each row prints the fast and the old median of 5 runs and
//! checks they answer the same.
//!
//! `cargo bench -p acpmux --features reference --bench fastpath_worst_case`

use std::time::{Duration, Instant};

use acpmux::hub::history_fold::reference::bench_history;
use acpmux::store::log_line::reference::bench_rev_scan;

fn median(mut run: impl FnMut() -> usize) -> (Duration, usize) {
    let mut times = Vec::new();
    let mut out = 0;
    for _ in 0..5 {
        let start = Instant::now();
        out = std::hint::black_box(run());
        times.push(start.elapsed());
    }
    times.sort();
    (times[2], out)
}

fn row(name: &str, mut fast: impl FnMut() -> usize, mut old: impl FnMut() -> usize) {
    let (fast_time, fast_out) = median(&mut fast);
    let (old_time, old_out) = median(&mut old);
    assert_eq!(fast_out, old_out, "{name}: the fast path and the old one disagree");
    println!(
        "{name:<44} fast {:>9.2} ms  old {:>9.2} ms  ({:.2}x)",
        fast_time.as_secs_f64() * 1e3,
        old_time.as_secs_f64() * 1e3,
        old_time.as_secs_f64() / fast_time.as_secs_f64().max(1e-9),
    );
}

fn main() {
    let line = br#"{"seq":123456,"at":1765000000000,"dir":"in","kind":"session/update","msg":{"params":{"update":{"content":"xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx"}}}}"#;
    let mut huge = Vec::with_capacity(64 << 20);
    while huge.len() < 64 << 20 {
        huge.extend_from_slice(line);
        huge.push(b'\n');
    }
    row(
        "rev scan: 64 MiB log of 200 B lines",
        || bench_rev_scan(&huge, true),
        || bench_rev_scan(&huge, false),
    );
    let giant = vec![b'x'; 32 << 20];
    row(
        "rev scan: one 32 MiB line, no newline",
        || bench_rev_scan(&giant, true),
        || bench_rev_scan(&giant, false),
    );
    let mut giants = Vec::new();
    for _ in 0..64 {
        giants.extend(std::iter::repeat_n(b'y', 300 * 1024));
        giants.push(b'\n');
    }
    row(
        "rev scan: 64 lines of 300 KiB (5 blocks each)",
        || bench_rev_scan(&giants, true),
        || bench_rev_scan(&giants, false),
    );
    let newlines = vec![b'\n'; 16 << 20];
    row(
        "rev scan: 16 MiB of newlines only",
        || bench_rev_scan(&newlines, true),
        || bench_rev_scan(&newlines, false),
    );
    let crlf: Vec<u8> = b"\r\n".repeat(8 << 20);
    row(
        "rev scan: 16 MiB of CRLF only",
        || bench_rev_scan(&crlf, true),
        || bench_rev_scan(&crlf, false),
    );
    row(
        "history: 200k turns, limit 1",
        || bench_history(200_000, 1, true),
        || bench_history(200_000, 1, false),
    );
    row(
        "history: 200k turns, limit 20",
        || bench_history(200_000, 20, true),
        || bench_history(200_000, 20, false),
    );
    row(
        "history: 200k turns, limit 200k",
        || bench_history(200_000, 200_000, true),
        || bench_history(200_000, 200_000, false),
    );
}
