# Worst-case inputs for fast paths

Each fast path lists the pathological inputs its bench and its differential
property run. One row per fast path; rows are self-contained.

| Fast path | PR | Worst-case inputs | Bench | Differential / fuzz |
|---|---|---|---|---|
| cmux-git parsers (SWAR NUL/LF/tab search, zero-alloc NUL tokens, single-pass patch + blob-fingerprint sections) | #84266 | one file with a 50 MB hunk body (the section scan must skip it without splitting lines); 100k tiny sections; 1M NUL records cycling token lengths 0..=17 (delimiters in every SWAR lane, tokens straddling 8-byte words); quoted non-UTF-8 paths | `cmux-tui/crates/cmux-git/src/parse_differential_tests.rs` `worst_case_bench` (fast vs reference): `cargo test --release -p cmux-git --lib worst_case_bench -- --ignored --nocapture` | `parse_differential_tests::{worst_case_inputs_match_reference, swar_lengths_exhaustive}` and the proptests (in `cargo test -p cmux-git`), fuzz `cmux-tui/crates/cmux-git/fuzz` targets `nul_records`, `diff_sections` |
| chat-markdown inline + block (openers-bottom table, style marks on delimiter nodes, unclosed backtick-length cache, ASCII line-end trim, borrowed block lines) | #84256 | 4096 unmatched `*a` openers; 2048 `**a* ` partial matches (marks pile on the same nodes); a backtick staircase of runs 1..=200, each unmatched; runs split by an escaped backtick (`\``), which must rescan | `cmux-tui/crates/cmux-chat-markdown/benches/parse.rs`: `cargo bench -p cmux-chat-markdown --bench parse` | `differential_tests::worst_case_inputs_match_reference` and the proptests (in `cargo test -p cmux-chat-markdown`), fuzz `cmux-tui/crates/cmux-chat-markdown/fuzz` target `parse_differential` |
