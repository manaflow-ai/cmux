# Worst-case inputs of the fast paths

Leo, 2026-12-15: "there's more wrt optimizing and good code and verification".

Each fast path lists the pathological inputs its bench times, the bench that holds them, and the
differential that checks the fast path against the code it replaced. Rows are self-contained:
append yours, keep the columns.

| Fast path | Worst-case input | Bench (how to run) | Differential / fuzz target |
|---|---|---|---|
| acpmux reverse log scan (#83976, `for_each_line_rev_between`) | 64 MiB log of 200 B canonical lines | `cd cmux-tui && cargo bench -p acpmux --features reference --bench fastpath_worst_case` | `store::log_line::reference` proptests; fuzz `cmux-tui/crates/acpmux/fuzz` target `log_line_reverse_scan` |
| acpmux reverse log scan (#83976) | one 32 MiB line, no newline (512 blocks carried, joined once) | same bench | same; the property runs blocks of 1..100 B so tiny inputs cross every boundary |
| acpmux reverse log scan (#83976) | 64 lines of 300 KiB (each spans 5 blocks) | same bench | same |
| acpmux reverse log scan (#83976) | 16 MiB of `\n` only; 16 MiB of `\r\n` only (every line blank) | same bench | same |
| acpmux history fold ring (#84131, `HistoryFold::apply_bounded`, `newest`, `history_turns`) | 200k turns, limit 1 / 20 / 200k (ring O(limit) vs every turn kept and cloned) | same bench | `hub::history_fold::reference` proptests (ring cap 1..8 for `KEEP_TURNS`, reads and fold resets between records); fuzz target `history_fold` |
