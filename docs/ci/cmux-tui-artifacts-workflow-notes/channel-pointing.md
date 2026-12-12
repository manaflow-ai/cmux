# `cmux-tui-artifacts.yml` channel-pointing jobs

Notes moved out of `.github/workflows/cmux-tui-artifacts.yml` to keep the workflow file comfortably under GitHub's 500 KB limit.

## `publish-tree-tested` (`Point the feat-cmux-next channel at this tree`)

The `feat-cmux-next` channel moves right after the daemon-tests marker, not in `point-feat-channel`'s own job: that job's runner setup and checkout took about 2.5 of its 3 minutes on the path from a merge to every Linux host (run 45557717558: marker 06:37:09Z, channel written 06:40:37Z; goal `fleet-core-skew`, RFD 0178: "fixes hot-swap to every session on merge"). The same script provides the same daemon-tested check, forward-only compare-and-swap, signed envelope publish, and git fallback. A failed point leaves `pointed` unset so `point-feat-channel` tries.

## `keep-feat-channel`

Linux hosts keep their daemon on the newest `feat-cmux-next` build by themselves (`acpmux host self-update`, run by `acpmux-update.timer`): they read `cmux-tui/channels/feat-cmux-next.signed.json` (and legacy `.json`), the tree key, commit, and acpmux sha256s of the newest `feat-cmux-next` push whose tree is published and daemon-tested. Every such push points it there, including one whose tree another run tested (`publish-tree-tested` is then skipped); the script checks the marker and moves the pointer only forward, failing closed.

No concurrency group on per-push jobs would drop older pushes? Runs that overlap are safe because the write is a compare-and-swap (`tests/test_cmux_tui_point_channel.py`). A tested tree from an earlier run can advance the channel while this window's publisher is still building/testing. Keep `keep-feat-channel` independent of `coalesce` and `publish-tree-tested`: otherwise every skipped push waits for the same window that stranded the channel (2026-11-27). The marker job still points immediately on a pass; `point-feat-channel` remains its fallback.

## `point-feat-channel`

A dispatch on `feat-cmux-next` points too: pushes coalesce into one build an hour, so a merged acpmux fix waited up to an hour (or a failed hour, two) before Linux hosts could install it. The script records `GITHUB_SHA`, the commit this run checked out, and moves only forward past the channel's commit, only to a daemon-tested tree, so a dispatch of an older or untested commit leaves the channel as it is. A run that wrote the marker already pointed in `publish-tree-tested` (`outputs.pointed`); this job runs for a tree another run tested (`publish-tree-tested` skipped) or when that point step failed.

The channel keeper step points the channel at the newest published, daemon-tested tree it skipped, whichever run published or tested it (preventing a tested tree whose run never pointed from holding the channel behind).

## `point-windows-channel`

The Windows join line (`cmux-tui/scripts/machine-join.ps1`) installs acpmux from `cmux-tui/channels/windows-feat-cmux-next.json` (and `.signed.json`): the tree key, commit, and Windows acpmux sha256 of the newest `feat-cmux-next` dispatch with `include_windows` whose Windows build reached the tree (pushes never build Windows). Uses the same forward-only compare-and-swap and concurrency serialization as `point-feat-channel`, running after `publish-tree-tested` whatever its result because the script checks for the daemon-tests marker directly.

