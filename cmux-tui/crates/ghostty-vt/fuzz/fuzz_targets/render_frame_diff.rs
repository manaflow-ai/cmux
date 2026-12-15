//! Differential fuzz target for the fast frame path (#84069): any terminal
//! program decoded from the input builds the same frames and walks through
//! `RenderState::build_frame` / `walk_rows` as through the pre-#84069
//! per-cell reference, and as a fresh full read. Property and byte format:
//! `ghostty_vt::render_differential`. Crashes land in
//! `tests/fuzz_regressions/render_frame_diff/` and replay in `cargo test`.
//!
//! cargo +nightly fuzz run render_frame_diff -- -max_total_time=300
#![no_main]

use libfuzzer_sys::fuzz_target;

fuzz_target!(|data: &[u8]| {
    if let Err(diff) = ghostty_vt::render_differential::check_bytes(data) {
        panic!("fast frame path diverged from the reference: {diff}");
    }
});
