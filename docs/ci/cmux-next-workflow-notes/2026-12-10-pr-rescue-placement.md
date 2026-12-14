# macOS placement for pull request reruns

The `macos-placement` job and the jobs that consume its runner selection.

A bot rerun can use a macOS slot that placement found in the current attempt
when PR rescue is enabled. The runner selectors check the placement attempt and
the job's membership in the selected pool before taking that label.

When a PR-origin same-tree dispatch has a ready daemon tier, include it among
the placement candidates. Daemon and generated-file jobs assigned to a shorter
owned queue use the label returned for that queue.

`tests/test_ci_next_macos_cascade.py` evaluates the workflow expressions against
placement results, including stale attempts and dispatches outside PR rescue.
`tests/test_ci_side_lane_placement.py` checks the owned queue assignment.
