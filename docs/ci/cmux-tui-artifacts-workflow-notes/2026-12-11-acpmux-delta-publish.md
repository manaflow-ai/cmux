RFD 0166 step 2: the smaller acpmux update files beside the tree's
binaries, which `acpmux machine self-update` reads before the raw
binary: <name>.zst and <name>.from-<old sha256>.zst, a zstd
--patch-from against the build feat-cmux-next names now (what the
machines run; A1 measured about 11% of the binary). Content-named and
write-once, made only from the bytes tree/<key>/<name> is, and never a
publish failure: the client checks each against the channel's sha256
and falls back to the raw binary, so a missing one costs a request.
Last in the pass, after the waiting tree jobs, the nightly-next marker
and the tick: it took about 5 min of the job's 8 (controller timing
feed, 2026-12-02) and held all three back, so every tree commit
reached the NEXT nightly 5 min later than it had to.
