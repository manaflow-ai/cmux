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

2026-12-25: rc_dry=intel still published the commit's and the tree's files (run 51724684039), which a release prepare
needs and a dry run must not do. The daily dry run now also passes no_publish=true, and no job that holds a publishing
key runs then: tests/test_rc_intel_dry_run_touches_no_channel.py PublishesNothing evaluates every job. An rc-dry/** ref
publishes nothing either. A dry nightly.yml run asks nobody to publish (CMUX_TUI_TREE_NO_REQUEST).
