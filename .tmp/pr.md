Leo, paraphrased: a worker that makes no progress and does not respond for 10 minutes means something is broken.

A move-ring benchmark stalled for hours on hub-held moves into one lane host. Every move was refused by the source daemon with one of two messages, both about the asker's own key:

- "KEY: this daemon has not read the team hub's machine list since it started", returned after waiting up to 30 s (`FIRST_BOOK_READ_WAIT`)
- "KEY is not one of your machines the team hub lists"

**Cause.** `session move HOST/chat --machine <here>` asks the holder to move the chat to `"local"`. The holder's `MOVE_OUT` handler (`server/mesh_relay.rs`) swaps `"local"` for the hub-stamped sender key, then `move_out` runs `transfer_hub {resolve: key}` against the holder's own cached copy of the hub's machine list. When that copy was cold (a restart whose first book read is slow) or stale, the source refused the machine that was asking it.

**Fix.** When `to` is `"local"`, the target is the asker as the hub stamped it (`{daemonId, host}`, the same shape `resolve` returns). The stamp is the hub's authenticated sender, so this skips the list lookup and the 30 s wait. A named target (`to: "<host>"`) still resolves through the list exactly as before.

**Tests:** `server/mesh_relay_tests.rs`:
- `a_local_move_out_targets_the_stamped_asker`
- `a_local_move_out_does_not_wait_for_or_consult_the_machine_list`: a daemon that never read the list answers a local `move_out` well inside 30 s, and with neither refusal.

**Related:** the benchmark chat also left its ring when a wake placement moved the Auto chat off a past-cap host. That is fixed in the benchmark, which now pins its chat.

Not addressed here: why a book read itself can take up to 20 s (`BOOK_READ_BUDGET`). After this change, a local move no longer depends on it.

🤖 Generated with [Claude Code](https://claude.com/claude-code)
