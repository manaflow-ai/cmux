# Worst-case inputs for fast paths

Each fast path lists the pathological inputs its bench and its differential
property run. One row per fast path; rows are self-contained.

| Fast path | PR | Worst-case inputs | Bench | Differential / fuzz |
|---|---|---|---|---|
| cmux-git parsers (SWAR NUL/LF/tab search, zero-alloc NUL tokens, single-pass patch + blob-fingerprint sections) | #84266 | one file with a 50 MB hunk body (the section scan must skip it without splitting lines); 100k tiny sections; 1M NUL records cycling token lengths 0..=17 (delimiters in every SWAR lane, tokens straddling 8-byte words); quoted non-UTF-8 paths | `cmux-tui/crates/cmux-git/src/parse_differential_tests.rs` `worst_case_bench` (fast vs reference): `cargo test --release -p cmux-git --lib worst_case_bench -- --ignored --nocapture` | `parse_differential_tests::{worst_case_inputs_match_reference, swar_lengths_exhaustive}` and the proptests (in `cargo test -p cmux-git`), fuzz `cmux-tui/crates/cmux-git/fuzz` targets `nul_records`, `diff_sections` |
| acpmux reverse log scan (reused buffers, memrchr, single-pass head parse) | #83976 | 64 MiB log of 200 B canonical lines; one 32 MiB line with no newline (512 blocks carried, joined once); 64 lines of 300 KiB (5 blocks each); 16 MiB of `\n` only and of `\r\n` only (every line blank) | `cmux-tui/crates/acpmux/benches/fastpath_worst_case.rs` (fast vs reference), feature `reference` | `store::log_line::reference` proptests and edge cases (blocks of 1 B..64 KiB so short inputs cross every boundary), fuzz `cmux-tui/crates/acpmux/fuzz` target `log_line_reverse_scan` |
| acpmux HistoryFold turn ring (O(limit) ring, no full-history clone in `newest`) | #84131 | 200k turns read at limit 1, 20 and 200k (ring vs every turn kept and cloned) | same file as the row above | `hub::history_fold::reference` proptests (ring cap 1..8 for `KEEP_TURNS`, reads and fold resets between records), fuzz `cmux-tui/crates/acpmux/fuzz` target `history_fold` |
