//! Wall time to clean a harness's stderr line by line, as `StderrTail` does for every line an
//! agent CLI writes (`acpmux::icount::stderr_clean_stream`, `StderrStream::clean_line`).
//!
//! The input is 10,000 lines, 95% plain log lines (what codex and claude print) and 5% with
//! colors or an OSC 8 link. Each sample cleans them all; the bench prints the median ns per line
//! of 31 samples after 5 warm-up runs.
//!
//! ```text
//! cargo bench -p acpmux --bench stderr_clean
//! ```

use std::hint::black_box;
use std::time::Instant;

fn main() {
    let lines: Vec<String> = (0..10_000)
        .map(|index| match index % 20 {
            0 => format!(
                "\x1b[2m2026-11-30T11:58:{:02}Z\x1b[0m \x1b[31mERROR\x1b[0m codex_core::exec: request {index} timed out",
                index % 60
            ),
            _ => format!(
                "2026-11-30T11:58:{:02}.123456Z  INFO codex_core::client: streamed response chunk {index} for turn 7 in 42 ms",
                index % 60
            ),
        })
        .collect();
    let lines: Vec<&str> = lines.iter().map(String::as_str).collect();
    for _ in 0..5 {
        black_box(acpmux::icount::stderr_clean_stream(black_box(&lines)));
    }
    let mut samples: Vec<f64> = (0..31)
        .map(|_| {
            let start = Instant::now();
            black_box(acpmux::icount::stderr_clean_stream(black_box(&lines)));
            start.elapsed().as_nanos() as f64 / lines.len() as f64
        })
        .collect();
    samples.sort_by(f64::total_cmp);
    println!("stderr_clean ns/line: median {:.1}", samples[samples.len() / 2]);
}
