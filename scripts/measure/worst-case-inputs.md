# Worst-case inputs for fast paths

Each fast path lists the inputs that cost it most (huge, full rewrite, pathological nesting),
where its bench builds them, and the command that times them. One row per input; every row
stands alone.

Leo, 2026-12-15: "there's more wrt optimizing and good code and verification".

| Fast path | Input | Why it is a worst case | Bench | Run |
|---|---|---|---|---|
| terminal-find literal matcher (#84068) | 100 000 rows x 120 cols, needle not found, case-insensitive | every byte scanned, no early exit; ASCII `memchr2` path | `cmux-tui/crates/cmux-terminal-find/tests/worst_case_bench.rs` | `cd cmux-tui && cargo test --release -p cmux-terminal-find --test worst_case_bench -- --ignored --nocapture` |
| terminal-find literal matcher (#84068) | 100 000 rows, needle not found, case-sensitive | every byte scanned; `memmem` path | same | same |
| terminal-find literal matcher (#84068) | 100 000 rows, every line matches (stops at `MATCH_CAP` 10 000) | a snippet and span mapping per match | same | same |
| terminal-find literal matcher (#84068) | 100 000 rows whose first needle byte hits everywhere but never matches (`ix` in log lines) | `memchr2` stops at every candidate and the tail compare fails | same | same |
| terminal-find rows (#84068) | 100 000 rows soft-wrapped into one logical line, not found | one 12 MB line text built and searched; no per-line early exit | same | same |
| terminal-find matcher fallback (#84068) | 100 000 non-ASCII rows (CJK, `é`, Kelvin sign), case-insensitive, not found and every-line | ASCII fast path off: `regex` per line, spans for wide cells | same | same |
| terminal-find lines (#84068) | 100 000 plain lines, not found | `find_in_lines` over persisted output | same | same |
