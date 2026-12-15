//! What feeding a program's output costs, per MiB, for the kinds of output a
//! session streams (`cargo test --release -p cmux-terminal-projection --test
//! feed_throughput -- --ignored --nocapture`). Each stream goes to a 120 x 40
//! terminal with 10,000 history rows and a phone viewport, in 4 KiB chunks
//! as the link delivers them, the model only (one paint at the end) and
//! painted at every chunk. Prints the median of 7 runs.

use std::time::Instant;

use cmux_terminal_projection::Projection;

const MIB: usize = 1 << 20;

/// `cargo build` like lines: plain ASCII.
fn build_log() -> Vec<u8> {
    let mut out = Vec::new();
    let mut i = 0;
    while out.len() < 4 * MIB {
        out.extend_from_slice(
            format!(
                "   Compiling crate-{i} v0.{i}.0 (/home/user/src/project/crates/crate-{i})\r\n"
            )
            .as_bytes(),
        );
        i += 1;
    }
    out
}

/// `cargo test` / `ls --color` like lines: short ASCII runs between SGRs.
fn colored_log() -> Vec<u8> {
    let mut out = Vec::new();
    let mut i = 0;
    while out.len() < 4 * MIB {
        out.extend_from_slice(
            format!(
                "test \x1b[1mmodule_{i}::case_{i}\x1b[0m ... \x1b[32mok\x1b[0m \x1b[38;5;244m({i} ms)\x1b[0m\r\n"
            )
            .as_bytes(),
        );
        i += 1;
    }
    out
}

/// A full-screen app's frames: cursor moves, styled spans, on the alternate screen.
fn tui_frames() -> Vec<u8> {
    let mut out = b"\x1b[?1049h".to_vec();
    let mut frame = 0;
    while out.len() < 4 * MIB {
        out.extend_from_slice(b"\x1b[?2026h\x1b[H");
        for row in 1..=40 {
            out.extend_from_slice(
                format!(
                    "\x1b[{row};1H\x1b[48;2;30;30;46m\x1b[38;2;205;214;244m {frame:>5} \x1b[0m\x1b[38;5;75mfn\x1b[0m handler_{row}(request: &Request) -> Response {{ todo!() }}\x1b[K"
                )
                .as_bytes(),
            );
        }
        out.extend_from_slice(b"\x1b[?2026l");
        frame += 1;
    }
    out.extend_from_slice(b"\x1b[?1049l");
    out
}

/// Wide glyphs and combining marks: no printable ASCII runs to speak of.
fn cjk_log() -> Vec<u8> {
    let mut out = Vec::new();
    while out.len() < 4 * MIB {
        out.extend_from_slice("\u{4e2d}\u{6587}\u{8f93}\u{51fa} e\u{301} \u{1f44d} \u{65e5}\u{672c}\u{8a9e}\u{306e}\u{30c6}\u{30ad}\u{30b9}\u{30c8}\r\n".as_bytes());
    }
    out
}

fn run(stream: &[u8], paint_each: bool) -> f64 {
    let mut projection = Projection::new(120, 40, 10_000);
    let _ = projection.set_viewport(52, 38);
    let start = Instant::now();
    for chunk in stream.chunks(4096) {
        std::hint::black_box(projection.feed(chunk, paint_each));
    }
    std::hint::black_box(projection.flush());
    start.elapsed().as_secs_f64() * 1e3 * MIB as f64 / stream.len() as f64
}

#[test]
#[ignore = "bench"]
fn feed_throughput() {
    for (name, stream) in [
        ("build_log", build_log()),
        ("colored_log", colored_log()),
        ("tui_frames", tui_frames()),
        ("cjk_log", cjk_log()),
    ] {
        for paint_each in [false, true] {
            let mut runs: Vec<f64> = (0..7).map(|_| run(&stream, paint_each)).collect();
            runs.sort_by(f64::total_cmp);
            let mode = if paint_each { "painted" } else { "model" };
            println!(
                "FEEDBENCH {name} {mode}: median {:.2} ms/MiB (min {:.2}, max {:.2})",
                runs[3], runs[0], runs[6]
            );
        }
    }
}
