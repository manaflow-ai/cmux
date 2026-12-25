//! Regression tests for edge cases uncovered by stateful QuickCheck differential testing.

use cmux_terminal_prediction::{PredictionConfiguration, Status, TerminalPredictionEngine};
use std::time::Duration;

#[test]
fn line_erase_never_draws_erased_glyphs_for_undisplayed_entries() {
    let cfg = PredictionConfiguration::default();
    let mut engine = TerminalPredictionEngine::new(cfg, true, true);
    let now = Duration::ZERO;

    // 1. Alternate screen with full-screen prediction disabled (3-op shrunk reproducer).
    engine.observed_output(b"\x1b[?47h", now);
    engine.typed(Some(b'v'), now);
    engine.typed_line_erase(now);
    assert_eq!(engine.status(now), Status::AlternateScreen);
    assert!(
        engine.glyphs().is_empty(),
        "line erase must not draw Erased glyphs while in AlternateScreen with full-screen off"
    );

    // 2. Concealed / Listening state (e.g. password prompt): typing + Ctrl-U must never
    // paint Erased overlay cells that reveal how many characters were typed.
    let mut concealed = TerminalPredictionEngine::new(cfg, true, true);
    concealed.observed_output(b"\x1b[8m", now);
    concealed.typed(Some(b's'), now);
    concealed.typed(Some(b'e'), now);
    concealed.typed(Some(b'c'), now);
    concealed.typed_line_erase(now);
    assert!(
        concealed.glyphs().is_empty(),
        "line erase must not draw Erased glyphs for undisplayed/concealed keystrokes"
    );
}

#[test]
fn mid_chunk_alternate_screen_exit_matches_split_chunk_delivery() {
    let cfg = PredictionConfiguration {
        predict_in_full_screen_apps: true,
        ..PredictionConfiguration::default()
    };
    let mut whole = TerminalPredictionEngine::new(cfg, true, true);
    let mut split = TerminalPredictionEngine::new(cfg, true, true);
    let now = Duration::ZERO;

    for engine in [&mut whole, &mut split] {
        engine.typed(Some(b'w'), now);
        engine.typed_line_erase(now);
        engine.seed_alternate_screen(true);
        engine.observed_output(b"\x1a", now);
    }

    // Whole chunk vs split at the alternate-screen exit boundary must yield identical state.
    whole.observed_output(b"\x1b[?47lp\x13", now);
    split.observed_output(b"\x1b[?47l", now);
    split.observed_output(b"p\x13", now);

    assert_eq!(whole.glyphs(), split.glyphs());
    assert_eq!(whole.status(now), split.status(now));
    assert_eq!(whole.holds_layout_until_frame(), split.holds_layout_until_frame());
    assert_eq!(whole.next_expiry(), split.next_expiry());
}

#[test]
fn full_screen_fast_paths_are_chunk_boundary_invariant() {
    let mut frame: Vec<u8> = Vec::new();
    frame.extend_from_slice(b"\x1b[?1049h\x1b[2J\x1b[1;1H");
    frame.extend_from_slice(b"\x1b]0;Claude Code - streaming response\x07");
    frame.extend_from_slice(
        b"\x1b[38;2;120;200;255mStreaming transcript line 0123456789abcdef\x1b[0m\r\n",
    );
    frame.extend_from_slice(
        "\x1b[38:2:255:128:64mWide: 日本語 🚀 combining e\u{0301}\x1b[0m\r\n".as_bytes(),
    );
    // Edge-case CSI params: empty, colon, overflow, negative, invalid UTF-8, >64 bytes.
    frame.extend_from_slice(b"\x1b[;H\x1b[5:3H\x1b[9999999999C\x1b[-2D\x1b[1;\xffH");
    frame.extend_from_slice(
        b"\x1b[0;0;0;0;0;0;0;0;0;0;0;0;0;0;0;0;0;0;0;0;0;0;0;0;0;0;0;0;0;0;0;0;0;0;0;0;0;0;0m",
    );
    frame.extend_from_slice(b"\x1b[s\x1b[10;20Hstatus\x1b[u");
    frame.extend_from_slice(b"\x1b[24;1H> \x1b[24;3H");

    let cfg = PredictionConfiguration {
        predict_in_full_screen_apps: true,
        ..PredictionConfiguration::default()
    };

    let run_with_chunk_size = |chunk_size: usize| {
        let mut engine = TerminalPredictionEngine::new(cfg, true, true);
        for chunk in frame.chunks(chunk_size) {
            engine.observed_output(chunk, Duration::from_millis(10));
        }
        engine.typed(Some(b'a'), Duration::from_millis(20));
        for chunk in b"\x1b[24;3H\x1b[38;2;255;255;255ma\x1b[0m\x1b[24;4H".chunks(chunk_size) {
            engine.observed_output(chunk, Duration::from_millis(120));
        }
        engine.typed(Some(b'b'), Duration::from_millis(130));
        for chunk in b"\x1b[24;4Hb\x1b[24;5H".chunks(chunk_size) {
            engine.observed_output(chunk, Duration::from_millis(230));
        }
        engine.typed(Some(b' '), Duration::from_millis(240));
        engine.typed(Some(b'c'), Duration::from_millis(250));
        engine.typed(Some(b'd'), Duration::from_millis(260));
        let drawn_before = engine.glyphs();
        let update =
            b"\x1b[5;1H\x1b[32mThinking... 0123456789abcdef\x1b[0m\x1b]0;busy\x1b\\\x1b[24;6Hc\x1b[24;7H";
        for chunk in update.chunks(chunk_size) {
            engine.observed_output(chunk, Duration::from_millis(350));
        }
        (drawn_before, engine.glyphs(), engine.status(Duration::from_millis(350)))
    };

    let reference = run_with_chunk_size(1);
    assert_eq!(reference.0.len(), 3, "space + c + d should be predicted before echo");
    for chunk_size in [2, 3, 5, 7, 16, 64, 4096] {
        assert_eq!(
            run_with_chunk_size(chunk_size),
            reference,
            "full-screen state diverged at chunk_size={chunk_size}"
        );
    }
}

#[test]
fn prompt_learning_survives_split_crlf_and_osc_in_row_text() {
    let cfg = PredictionConfiguration::default();
    let run_with_chunk_size = |chunk_size: usize| {
        let mut engine = TerminalPredictionEngine::new(cfg, true, true);
        let prompt = b"build ok\r\n\x1b]0;shell\x07\x1b[32muser@host\x1b[0m$ ";
        for chunk in prompt.chunks(chunk_size) {
            engine.observed_output(chunk, Duration::from_millis(0));
        }
        engine.typed(Some(b'l'), Duration::from_millis(10));
        engine.observed_output(b"l", Duration::from_millis(110));
        engine.typed(Some(b's'), Duration::from_millis(120));
        engine.observed_output(b"s", Duration::from_millis(220));
        engine.typed(None, Duration::from_millis(230));
        let response = b"\r\nfile1 file2\r\n\x1b]0;shell\x07\x1b[32muser@host\x1b[0m$ ";
        for chunk in response.chunks(chunk_size) {
            engine.observed_output(chunk, Duration::from_millis(330));
        }
        engine.status(Duration::from_millis(330))
    };

    assert_eq!(run_with_chunk_size(1), Status::Predicting);
    for chunk_size in [2, 3, 5, 9, 10, 64] {
        assert_eq!(
            run_with_chunk_size(chunk_size),
            Status::Predicting,
            "prompt re-arm diverged at chunk_size={chunk_size}"
        );
    }
}
