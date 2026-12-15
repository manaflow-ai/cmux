# Worst-case inputs for fast paths

Each fast path lists the pathological inputs its bench and its differential
property run. One row per fast path; rows are self-contained.

| Fast path | PR | Worst-case inputs | Bench | Differential / fuzz |
|---|---|---|---|---|
| cmux-git parsers (SWAR NUL/LF/tab search, zero-alloc NUL tokens, single-pass patch + blob-fingerprint sections) | #84266 | one file with a 50 MB hunk body (the section scan must skip it without splitting lines); 100k tiny sections; 1M NUL records cycling token lengths 0..=17 (delimiters in every SWAR lane, tokens straddling 8-byte words); quoted non-UTF-8 paths | `cmux-tui/crates/cmux-git/src/parse_differential_tests.rs` `worst_case_bench` (fast vs reference): `cargo test --release -p cmux-git --lib worst_case_bench -- --ignored --nocapture` | `parse_differential_tests::{worst_case_inputs_match_reference, swar_lengths_exhaustive}` and the proptests (in `cargo test -p cmux-git`), fuzz `cmux-tui/crates/cmux-git/fuzz` targets `nul_records`, `diff_sections` |
| terminal-find literal matcher, ASCII offsets and snippets, scratch reuse (memmem / memchr2 case-folding) | #84068 | 100k rows x 120 cols needle not found (case-insensitive and case-sensitive); every line matches up to MATCH_CAP 10 000; first needle byte hits everywhere but never matches; 100k rows soft-wrapped into one logical line; 100k non-ASCII rows (regex fallback); 100k plain lines via find_in_lines | `cmux-tui/crates/cmux-terminal-find/tests/worst_case_bench.rs` (`cd cmux-tui && cargo test --release -p cmux-terminal-find --test worst_case_bench -- --ignored --nocapture`) | `src/differential_tests.rs` vs `src/reference.rs`; `fuzz/fuzz_targets/find_differential.rs`; replays `tests/fuzz_regressions/find_differential/` |
