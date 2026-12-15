Any OS: the Linux gate's pass marks the tree (Leo, 2026-10-26), and the
marker names the OS it ran on.
The marker records only that this key's daemon tests passed, so it is written on a pass whether or not the
tree is published yet, by this run or any other. Every reader checks publication itself first
(completion.json or source.json: cmux-tui-point-channel.sh, cmux_tui_channel_keeper.py tree_state,
tree-commit-marker.sh daemon_tested, and the tree_ready-gated preflight and owner-wait reads). Gating the
write on publication lost the marker for good: run 46255018654 passed at 11:30Z, a same-key run published
at 14:04Z, after this run had ended, and the feat-cmux-next channel sat on beeabbc2 for 7 h (2026-11-29).
always(), not !cancelled(): a run cancelled after the tests passed (its darwin build superseded or timed
out) still writes it. A superseded test job has no key output, so the key match keeps it from marking.
A pull_request run keeps the earlier publication gate (it never publishes, and a fork's run has no R2
secrets), so the widening adds no event that reaches the artifacts environment.
