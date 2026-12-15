# Worst-case inputs for fast paths

Leo, 2026-12-15: "there's more wrt optimizing and good code and verification". Each fast path lists the inputs that push it hardest (huge, full rewrite, pathological nesting): where the bench or test that feeds them lives, how to run it, and what passing means. One row per input; rows stand alone.

| Fast path (PR) | Input | Where | Run | Pass condition |
|---|---|---|---|---|
| AgentTurnStateStore bulk replace (#84088) | 10,000 sessions on an empty store, then a fresh random summary for each (full rewrite), then an empty page (all end) | `Packages/macOS/CmuxNext/Tests/CmuxNextAppTests/AgentWatchBulkReplaceDifferentialTests.swift` `tenThousandRecordFullReplaceRewriteAndRemovalMatchOracle` | `cmux-ci run --class light --script scripts/ci/package-test-lane.sh --ref SHA --arg=suite --arg=Packages/macOS/CmuxNext --arg=AgentWatchBulkReplaceDifferentialTests` | store equals the per-record oracle after each round; prints `BENCH-WORST agent_watch_replace` legacy vs fast |
| RemoteAnnexB memchr scan (#83923) | 1 MiB with a 3-byte start code every 4 bytes (1-byte NAL units) | `Packages/macOS/CmuxNext/Tests/CmuxNextRemoteViewTests/RemoteAnnexBDifferentialTests.swift` `worstCaseOneMiBStaysLinearAndEqual("dense-start-codes")` | same, `--arg=RemoteAnnexBDifferentialTests` | parse/scan equal the byte-wise oracle; scan p50 < max(2x byte-wise, 5 ms); prints `BENCH-WORST remote_annexb_*` |
| RemoteAnnexB memchr scan (#83923) | 1 MiB with a 4-byte start code every 5 bytes | same test, `"dense-4-byte-codes"` | same | same |
| RemoteAnnexB memchr scan (#83923) | 1 MiB of zeros (memchr stops on every byte, no NAL unit) | same test, `"all-zeros"` | same | same |
