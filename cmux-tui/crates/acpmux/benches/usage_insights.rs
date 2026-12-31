//! Measures the local usage-insights parser's content-blind fast path.
//!
//! The fixture mirrors a Claude transcript with 95% ordinary content lines and 5% usage records.
//! The before case deserializes every line. The after case uses `parse_transcript`, which skips
//! lines without usage, compaction, or shape markers before deserializing them.
//! Each result is the median of 31 timed samples after five warm-up iterations.
//!
//! ```text
//! cargo bench -p acpmux --bench usage_insights
//! ```

use std::hint::black_box;
use std::time::Instant;

use serde_json::Value;

fn fixture() -> Vec<u8> {
    let mut out = Vec::with_capacity(10_000 * 160);
    for index in 0..10_000 {
        if index % 20 == 0 {
            out.extend_from_slice(
                format!(
                    "{{\"type\":\"assistant\",\"timestamp\":\"2026-12-08T12:00:{:02}Z\",\"requestId\":\"r{index}\",\"message\":{{\"model\":\"claude-opus-5-5\",\"usage\":{{\"input_tokens\":3,\"cache_read_input_tokens\":1000,\"cache_creation_input_tokens\":2000}}}}}}\n",
                    index % 60
                )
                .as_bytes(),
            );
        } else {
            out.extend_from_slice(
                format!(
                    "{{\"type\":\"user\",\"message\":{{\"content\":\"ordinary transcript line {index}\"}}}}\n"
                )
                .as_bytes(),
            );
        }
    }
    out
}

fn parse_every_line(input: &[u8]) -> usize {
    input
        .split(|byte| *byte == b'\n')
        .filter(|line| !line.is_empty())
        .filter_map(|line| serde_json::from_slice::<Value>(line).ok())
        .count()
}

fn median(samples: &mut [f64]) -> f64 {
    samples.sort_by(f64::total_cmp);
    samples[samples.len() / 2]
}

fn main() {
    let input = fixture();
    for _ in 0..5 {
        black_box(parse_every_line(black_box(&input)));
        black_box(acpmux::usage_insights::parse_transcript(black_box(input.as_slice())));
    }

    let mut before = Vec::with_capacity(31);
    let mut after = Vec::with_capacity(31);
    for _ in 0..31 {
        let start = Instant::now();
        black_box(parse_every_line(black_box(&input)));
        before.push(start.elapsed().as_nanos() as f64 / 1_000_000.0);

        let start = Instant::now();
        black_box(acpmux::usage_insights::parse_transcript(black_box(input.as_slice())));
        after.push(start.elapsed().as_nanos() as f64 / 1_000_000.0);
    }

    let before_ms = median(&mut before);
    let after_ms = median(&mut after);
    println!(
        "usage_insights fixture_lines=10000 relevant=5% before_ms={before_ms:.3} after_ms={after_ms:.3} speedup={:.2}x",
        before_ms / after_ms
    );
}
