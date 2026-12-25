//! Port of classic cmux's `PredictionBreakPerfTests.swift`
//! (`PredictionBreakPerfTests` and `PredictionBreakPerfBreakdown`).
//!
//! Every read from a remote surface is copied into the inbox on the IO
//! thread and scanned byte by byte on the main actor, whether or not a key
//! is pending. `scan` returns an array with one enum per byte.
//!
//! Measured on an idle M-series mini, `swift test -c release`: scan 54 ms
//! per MiB, `observedOutput` 62 ms per MiB (16 MiB/s), against 0.14 ms to
//! map the same MiB into an enum array. A remote `cat` of a log, or a
//! build streaming over a LAN link, outruns the main actor several times
//! over, and the inbox has no bound while it catches up.

use cmux_terminal_prediction::{
    OutputSignal, PredictionConfiguration, TerminalOutputScanner, TerminalPredictionEngine,
};
use std::hint::black_box;
use std::time::{Duration, Instant};

/// 64 KiB chunks; 16 of them are 1 MiB.
const CHUNKS: u64 = 16;

fn build_log_chunk() -> Vec<u8> {
    let line: &[u8] = b"\x1b[32mCompiling\x1b[0m cmux-terminal-prediction v0.1.0 (/src/Packages/Shared/CmuxTerminalPrediction) target=arm64\r\n";
    let mut chunk = Vec::new();
    while chunk.len() < 65_536 {
        chunk.extend_from_slice(line);
    }
    chunk
}

fn engine() -> TerminalPredictionEngine {
    TerminalPredictionEngine::new(PredictionConfiguration::default(), true, true)
}

fn seconds(body: impl FnOnce()) -> f64 {
    let start = Instant::now();
    body();
    start.elapsed().as_secs_f64()
}

/// Output with nothing in flight must not be classified byte by byte.
/// Measured against touching every byte once in the same build, so the
/// bound holds on a loaded machine and in a debug build alike.
#[test]
#[ignore = "asserts wall-clock time against a calibration loop, which an optimizing build \
            can vectorize past the engine; run with --release --ignored"]
fn scanning_a_remote_build_log_on_the_main_actor() {
    let chunk = build_log_chunk();
    let mut total = 0_usize;
    let touch_every_byte = seconds(|| {
        for _ in 0..CHUNKS {
            for &byte in black_box(&chunk) {
                total = total.wrapping_add(usize::from(byte));
            }
        }
    });
    assert_ne!(black_box(total), 1);
    let mut idle = engine();
    let idle_seconds = seconds(|| {
        for index in 0..CHUNKS {
            idle.observed_output(&chunk, Duration::from_millis(index));
        }
    });
    // One key typed first: its echo never comes, the first chunk
    // withdraws it, and the rest is idle output again.
    let mut typed = engine();
    typed.typed(Some(0x61), Duration::ZERO);
    let typed_seconds = seconds(|| {
        for index in 0..CHUNKS {
            typed.observed_output(&chunk, Duration::from_millis(index + 1));
        }
    });
    println!(
        "PERF 1 MiB: touch every byte {touch_every_byte} s, idle surface {idle_seconds} s, after a key {typed_seconds} s"
    );
    assert!(
        idle_seconds < touch_every_byte,
        "idle output took {idle_seconds} s against {touch_every_byte} s to touch every byte"
    );
    assert!(
        typed_seconds < touch_every_byte,
        "output after a key took {typed_seconds} s against {touch_every_byte} s to touch every byte"
    );
}

fn time(label: &str, body: impl FnOnce()) {
    let start = Instant::now();
    body();
    println!("PERF {label}: {:?}", start.elapsed());
}

/// Prints where the time goes; asserts nothing about it.
#[test]
fn breakdown() {
    let chunk = build_log_chunk();
    time("calibration: sum 1 MiB x16", || {
        let mut total = 0_usize;
        for _ in 0..CHUNKS {
            for &byte in black_box(&chunk) {
                total = total.wrapping_add(usize::from(byte));
            }
        }
        assert_ne!(black_box(total), 1);
    });
    time("calibration: map 1 MiB into [enum] x1", || {
        let mut out = Vec::new();
        for &byte in &chunk {
            out.push(OutputSignal::Printable(byte));
        }
        assert!(!black_box(out).is_empty());
    });
    time("scan 1 MiB", || {
        let mut scanner = TerminalOutputScanner::new();
        let mut signals = 0;
        for _ in 0..CHUNKS {
            signals += scanner.scan(&chunk).len();
        }
        assert!(signals > 0);
    });
    time("engine 1 MiB, never typed", || {
        let mut engine = engine();
        for index in 0..CHUNKS {
            engine.observed_output(&chunk, Duration::from_millis(index));
        }
    });
    time("engine 1 MiB, one key typed first", || {
        let mut engine = engine();
        engine.typed(Some(0x61), Duration::ZERO);
        for index in 0..CHUNKS {
            engine.observed_output(&chunk, Duration::from_millis(index + 1));
        }
    });
}

fn build_full_screen_tui_chunk() -> Vec<u8> {
    let mut chunk = Vec::with_capacity(65_536);
    let mut row = 1u32;
    while chunk.len() < 65_536 {
        let line = format!(
            "\x1b[{row};1H\x1b[38;2;140;210;255m\u{2502}\x1b[0m \x1b[38;2;220;220;220mfn optimize_hot_path(bytes: &[u8]) -> OutputSkim // streaming token {row}\x1b[0m\x1b[K"
        );
        chunk.extend_from_slice(line.as_bytes());
        row = (row % 22) + 1;
    }
    chunk
}

fn build_osc_media_chunk() -> Vec<u8> {
    let mut chunk = Vec::with_capacity(65_536);
    let osc = b"\x1b]8;;https://github.com/manaflow-ai/cmux/pull/88844\x07link-label-text-0123456789\x1b]8;;\x07 \x1b]52;c;YWJjZGVmZ2hpamtsbW5vcHFyc3R1dnd4eXowMTIzNDU2Nzg5\x1b\\\r\n";
    while chunk.len() < 65_536 {
        chunk.extend_from_slice(osc);
    }
    chunk
}

/// Multi-workload throughput benchmark for interleaved before/after comparison.
#[test]
#[ignore = "throughput benchmark; run with --release --ignored --nocapture"]
fn bench_workloads() {
    let log_chunk = build_log_chunk();
    let tui_chunk = build_full_screen_tui_chunk();
    let osc_chunk = build_osc_media_chunk();

    // W1: Primary screen idle build log (4 MiB)
    let w1_us = {
        let mut eng = engine();
        let start = Instant::now();
        for i in 0..(CHUNKS * 4) {
            black_box(eng.observed_output(black_box(&log_chunk), Duration::from_millis(i)));
        }
        start.elapsed().as_secs_f64() * 1e6 / 4.0
    };

    // W2: Primary screen build log after a keystroke (4 MiB)
    let w2_us = {
        let mut eng = engine();
        eng.typed(Some(b'a'), Duration::ZERO);
        let start = Instant::now();
        for i in 0..(CHUNKS * 4) {
            black_box(eng.observed_output(black_box(&log_chunk), Duration::from_millis(i + 1)));
        }
        start.elapsed().as_secs_f64() * 1e6 / 4.0
    };

    // W3: Full-screen TUI truecolor streaming output, idle (4 MiB)
    let w3_us = {
        let cfg = PredictionConfiguration {
            predict_in_full_screen_apps: true,
            ..PredictionConfiguration::default()
        };
        let mut eng = TerminalPredictionEngine::new(cfg, true, true);
        eng.observed_output(b"\x1b[?1049h\x1b[24;1H> \x1b[24;3H", Duration::ZERO);
        let start = Instant::now();
        for i in 0..(CHUNKS * 4) {
            black_box(eng.observed_output(black_box(&tui_chunk), Duration::from_millis(i + 1)));
        }
        start.elapsed().as_secs_f64() * 1e6 / 4.0
    };

    // W4: Full-screen TUI streaming output with active predicted keys on input row (4 MiB)
    let w4_us = {
        let cfg = PredictionConfiguration {
            predict_in_full_screen_apps: true,
            ..PredictionConfiguration::default()
        };
        let mut eng = TerminalPredictionEngine::new(cfg, true, true);
        eng.observed_output(b"\x1b[?1049h\x1b[24;1H> \x1b[24;3H", Duration::ZERO);
        eng.typed(Some(b'a'), Duration::from_millis(1));
        eng.observed_output(b"\x1b[24;3Ha\x1b[24;4H", Duration::from_millis(100));
        eng.typed(Some(b'b'), Duration::from_millis(101));
        eng.observed_output(b"\x1b[24;4Hb\x1b[24;5H", Duration::from_millis(200));
        eng.typed(Some(b'c'), Duration::from_millis(201));
        eng.typed(Some(b'd'), Duration::from_millis(202));
        let start = Instant::now();
        for i in 0..(CHUNKS * 4) {
            black_box(eng.observed_output(black_box(&tui_chunk), Duration::from_millis(210 + i)));
        }
        start.elapsed().as_secs_f64() * 1e6 / 4.0
    };

    // W5: TerminalOutputScanner::skim on OSC/hyperlink/clipboard heavy stream (4 MiB)
    let w5_us = {
        let mut scanner = TerminalOutputScanner::new();
        let start = Instant::now();
        for _ in 0..(CHUNKS * 4) {
            black_box(scanner.skim(black_box(&osc_chunk)));
        }
        start.elapsed().as_secs_f64() * 1e6 / 4.0
    };

    // W6: TerminalOutputScanner::scan on ANSI colored build log (2 MiB)
    let w6_us = {
        let mut scanner = TerminalOutputScanner::new();
        let start = Instant::now();
        for _ in 0..(CHUNKS * 2) {
            black_box(scanner.scan(black_box(&log_chunk)));
        }
        start.elapsed().as_secs_f64() * 1e6 / 2.0
    };

    // W7: Active typing + echo + glyphs() + presented_frame() (20,000 keystrokes)
    let w7_us = {
        let mut eng = engine();
        let start = Instant::now();
        let mut now_ms = 0u64;
        for step in 0..20_000u64 {
            let ch = b'a' + (step % 26) as u8;
            now_ms += 5;
            black_box(eng.typed(Some(ch), Duration::from_millis(now_ms)));
            black_box(eng.glyphs());
            now_ms += 80;
            black_box(eng.observed_output(&[ch], Duration::from_millis(now_ms)));
            black_box(eng.glyphs());
            black_box(eng.presented_frame(Duration::from_millis(now_ms + 1)));
        }
        start.elapsed().as_secs_f64() * 1e6
    };

    println!("BENCH_ROW W1_primary_build_log_idle_us_per_mib {w1_us:.2}");
    println!("BENCH_ROW W2_primary_build_log_after_key_us_per_mib {w2_us:.2}");
    println!("BENCH_ROW W3_fullscreen_tui_idle_us_per_mib {w3_us:.2}");
    println!("BENCH_ROW W4_fullscreen_tui_active_pred_us_per_mib {w4_us:.2}");
    println!("BENCH_ROW W5_scanner_skim_osc_us_per_mib {w5_us:.2}");
    println!("BENCH_ROW W6_scanner_scan_build_log_us_per_mib {w6_us:.2}");
    println!("BENCH_ROW W7_active_typing_20k_us {w7_us:.2}");
}
