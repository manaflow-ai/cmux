# Worst-case inputs for fast paths

Each fast path lists the pathological inputs its bench and its differential
property run. One row per fast path; rows are self-contained.

| Fast path | PR | Worst-case inputs | Bench | Differential / fuzz |
|---|---|---|---|---|
| ghostty-vt frame build (bulk `GhosttyCellsView` decode, per-row style-id cache, next-dirty partial frames) | #84069 | full-screen dirty every frame (200x50); every cell a distinct 24-bit fg+bg style (>32 styles per row, every style-cache slot collides); huge scrollback (200k lines, viewport moved +-4000 rows each frame) | `cmux-tui/crates/ghostty-vt/tests/frame_build_bench.rs` (`worst-*` workloads): `cargo test --release -p ghostty-vt --test frame_build_bench -- --ignored --nocapture` | `ghostty_vt::render_differential::worst_case_programs` (in `cargo test -p ghostty-vt`), proptest `fast_frames_match_reference`, fuzz `cmux-tui/crates/ghostty-vt/fuzz` target `render_frame_diff` |
