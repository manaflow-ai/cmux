# Worst-case inputs for the fast paths

Leo, 2026-12-15: "there's more wrt optimizing and good code and verification".

A fast path is fast on the input it was tuned for. Each one also lists its pathological inputs here (huge,
full rewrite, pathological nesting, all-escape, no-match), with a bench that measures exactly that input, so a
later change that falls off the fast path onto a quadratic one is red on its own pull request. The class this
catches: #84160, where a full rewrite of an artifact went from 3.5 ms to 205 ms.

## How the check runs

`scripts/measure/worst-case-bench.py` reads the table below. On a pull request (bench-relevance-pr.yml, the
"worst-case inputs" step), every row whose **Paths** match a changed file runs its **Bench command** at the
pull request's merge commit and at its base (`HEAD^1`, a worktree on the same runner): one warm-up, then 3
timed repeats each, median of each side. The step is red when **head > 2x base** (and at least 1 ms slower).
A row whose command does not run at the base (a bench this pull request adds) is a notice, never red.

Run it by hand (all rows, against a ref):

    python3 scripts/measure/worst-case-bench.py --base-ref origin/feat-cmux-next
    python3 scripts/measure/worst-case-bench.py --base-ref origin/feat-cmux-next --row "artifacts lineDiff"

## The bench contract

- The command runs from the repository root under `bash -c`; it must exit 0.
- It prints one line `worst-case-ms=<number>`: the time of the worst-case input alone (no process start, no
  build, no warm-up). A command that prints several takes the last. A command that prints none is timed by
  its wall clock, which a process start or a build can hide a regression under: print the line.
- Keep it under ~30 s; the pull request step has 15 minutes for every matched row, base and head.

## Rows

Base ms and Head ms record the numbers of the pull request that added the fast path (base: the code before
it; head: the fast path), on the machine named in that PR. The CI compares live numbers, not these.
A row with `pending` in Bench command is listed but not run until its bench lands.

| Fast path | PR | Paths | Input | Base ms | Head ms | Bench command |
|---|---|---|---|---|---|---|
| artifacts lineDiff (Myers) | #84160 | `webviews/src/pages/artifacts/**` | full rewrite, 20k lines | 3.5 | 205 (regressed) | pending |
| streaming Markdown O(1) tail | #84152 | `webviews/src/**/markdown*/**` | one 100k-line fence, delta per line | - | - | pending |
| SealedPages zero-stringify | #84175 | `webviews/src/**` | 10k sealed pages, one edit | - | - | pending |
| ghostty-vt render_cells bulk decode | #84069 | `cmux-tui/crates/ghostty-vt/**` | full-screen redraw, every cell a new style | - | - | pending |
| acpmux log_line reverse scan | #83976 | `cmux-tui/crates/acpmux/**` | 1 MB line with no newline | - | - | pending |
| acpmux HistoryFold turn ring | #84131 | `cmux-tui/crates/acpmux/**` | 100k turns, fold at every turn | - | - | pending |
| terminal-find SIMD literal | #84068 | `cmux-tui/crates/cmux-terminal-find/**` | 10k rows, needle's first byte on every column, no match | - | - | pending |
| cmux-git SWAR scan | #84266 | `cmux-tui/crates/cmux-git/**` | 1 MB of bytes one off the delimiter | - | - | pending |
| chat-markdown fast path | #84256 | `cmux-tui/crates/cmux-chat-markdown/**` | 10k nested emphasis openers | - | - | pending |
| terminal-projection ASCII fast path | #84296 | `cmux-tui/crates/cmux-terminal-projection/**` | every row non-ASCII after one ASCII cell | - | - | pending |

## Inputs and differential coverage per fast path

What each fast path's own PR records about its worst cases and its differential and fuzz checks. worst-case-bench.py reads only the table above (the one with a Bench command column).


| Fast path | PR | Worst-case inputs | Bench | Differential / fuzz |
|---|---|---|---|---|
| cmux-git parsers (SWAR NUL/LF/tab search, zero-alloc NUL tokens, single-pass patch + blob-fingerprint sections) | #84266 | one file with a 50 MB hunk body (the section scan must skip it without splitting lines); 100k tiny sections; 1M NUL records cycling token lengths 0..=17 (delimiters in every SWAR lane, tokens straddling 8-byte words); quoted non-UTF-8 paths | `cmux-tui/crates/cmux-git/src/parse_differential_tests.rs` `worst_case_bench` (fast vs reference): `cargo test --release -p cmux-git --lib worst_case_bench -- --ignored --nocapture` | `parse_differential_tests::{worst_case_inputs_match_reference, swar_lengths_exhaustive}` and the proptests (in `cargo test -p cmux-git`), fuzz `cmux-tui/crates/cmux-git/fuzz` targets `nul_records`, `diff_sections` |
| chat-markdown inline + block (openers-bottom table, style marks on delimiter nodes, unclosed backtick-length cache, ASCII line-end trim, borrowed block lines) | #84256 | 4096 unmatched `*a` openers; 2048 `**a* ` partial matches (marks pile on the same nodes); a backtick staircase of runs 1..=200, each unmatched; runs split by an escaped backtick (`\``), which must rescan | `cmux-tui/crates/cmux-chat-markdown/benches/parse.rs`: `cargo bench -p cmux-chat-markdown --bench parse` | `differential_tests::worst_case_inputs_match_reference` and the proptests (in `cargo test -p cmux-chat-markdown`), fuzz `cmux-tui/crates/cmux-chat-markdown/fuzz` target `parse_differential` |
