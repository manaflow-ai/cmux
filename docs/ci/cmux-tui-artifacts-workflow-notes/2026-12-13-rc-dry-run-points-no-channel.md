cmux-tui-artifacts.yml: 2026-12-13-rc-dry-run-points-no-channel

The RC Intel dry run (rc-intel-dry-run.yml dispatches this workflow on feat-cmux-next with rc_dry=intel) "signs and
publishes nothing, as an rc-dry/** ref would". An rc-dry/** ref never points the feat-cmux-next channel (both point
conditions need github.ref == refs/heads/feat-cmux-next), but the dispatch runs on feat-cmux-next itself, so it queued
point-feat-channel in the one waiting slot of `cmux-tui-point-feat-refs/heads/feat-cmux-next`. A newer feat-cmux-next
push's point replaced it ("Canceling since a higher priority waiting request ... exists"), GitHub marked the whole run
cancelled after 5 h of built legs, and the dry run's verdict failed: run 49070575878, child 49067183519 (2026-12-13).

Neither the in-job point step of publish-tree-tested nor point-feat-channel runs when inputs.rc_dry == 'intel'. The
point group keeps its one waiting slot (a newer push's point still replaces an older push's pending one: the point is
a forward-only compare-and-swap). Test: tests/test_cmux_tui_dispatch_points_channel.py RcDryRunPointsNoChannel.
