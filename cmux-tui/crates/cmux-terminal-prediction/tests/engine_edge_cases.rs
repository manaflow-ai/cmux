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
