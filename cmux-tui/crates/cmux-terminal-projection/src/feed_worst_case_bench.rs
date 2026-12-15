//! The feed's worst cases, the row-at-a-time feed against the byte-at-a-time one in the same
//! process (`cargo test --release -p cmux-terminal-projection --lib feed_worst_case -- --ignored
//! --nocapture`); listed in scripts/measure/worst-case-inputs.md. Each stream goes to a
//! 120 x 40 terminal with 10 000 history rows and a phone viewport, in 4 KiB chunks, painted
//! at every chunk. Prints the median of 5 runs per side, in ms per MiB.

use std::time::Instant;

use crate::Projection;

const MIB: usize = 1 << 20;

fn repeat(mut line: impl FnMut(usize) -> Vec<u8>) -> Vec<u8> {
    let mut out = Vec::new();
    let mut i = 0;
    while out.len() < MIB {
        out.extend_from_slice(&line(i));
        i += 1;
    }
    out
}

fn median_ms_per_mib(stream: &[u8], fast: bool) -> f64 {
    let mut runs: Vec<f64> = (0..5)
        .map(|_| {
            let mut projection = Projection::new(120, 40, 10_000);
            let _ = projection.set_viewport(52, 38);
            let started = Instant::now();
            for chunk in stream.chunks(4096) {
                std::hint::black_box(if fast {
                    projection.feed(chunk, true)
                } else {
                    projection.feed_reference(chunk, true)
                });
            }
            started.elapsed().as_secs_f64() * 1e3 * MIB as f64 / stream.len() as f64
        })
        .collect();
    runs.sort_by(f64::total_cmp);
    runs[2]
}

#[test]
#[ignore = "bench"]
fn feed_worst_case() {
    let streams: Vec<(&str, Vec<u8>)> = vec![
        // An SGR every two glyphs: the shortest runs, where a run's setup costs most.
        (
            "1 MiB colored log, SGR every 2 glyphs",
            repeat(|i| format!("\x1b[3{}mab\x1b[0m", i % 8).into_bytes()),
        ),
        (
            "1 MiB colored log, cargo test lines",
            repeat(|i| {
                format!("test \x1b[1mmod_{i}::case\x1b[0m ... \x1b[32mok\x1b[0m\r\n").into_bytes()
            }),
        ),
        // Full-screen redraws: every row rewritten each frame, synchronized.
        (
            "full-screen redraws, 120x40 frames",
            repeat(|frame| {
                let mut out = b"\x1b[?2026h\x1b[H".to_vec();
                for row in 1..=40 {
                    out.extend_from_slice(
                        format!("\x1b[{row};1H{:<120}", format!("frame {frame} row {row}"))
                            .as_bytes(),
                    );
                }
                out.extend_from_slice(b"\x1b[?2026l");
                out
            }),
        ),
        // Lines of exactly the width: every one ends on the margin with a pending wrap.
        ("lines of exactly 120 columns", repeat(|i| format!("{i:<120}").into_bytes())),
        // One 1 MiB line: wraps at the margin 8 700 times, scrolls into history every row.
        ("one 1 MiB line, no newline", repeat(|_| b"0123456789abcdef".to_vec())),
        // Insert mode on: the fast path steps aside for every byte.
        ("insert mode, 1 MiB of ASCII", {
            let mut out = b"\x1b[4h".to_vec();
            out.extend(repeat(|i| format!("{i} inserted text\r\n").into_bytes()));
            out
        }),
        // No ASCII runs at all.
        ("CJK only", repeat(|_| "\u{4e2d}\u{6587}\u{8f93}\u{51fa}\r\n".as_bytes().to_vec())),
    ];
    for (name, stream) in streams {
        let fast = median_ms_per_mib(&stream, true);
        let slow = median_ms_per_mib(&stream, false);
        println!(
            "FEEDWORST {name}: row-at-a-time {fast:.2} ms/MiB, byte-at-a-time {slow:.2} ms/MiB ({:.2}x)",
            slow / fast
        );
    }
}
