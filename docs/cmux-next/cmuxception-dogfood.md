# Cmuxception installed-build dogfood

Use this checklist with a leased Mac and the tagged-build, app-try and hot-verify paths in
[Change cmux live](hot-reload.md) and the [tagged-build guide](../../skills/cmux-dev-workflow/references/tagged-builds.md).
The actual embedded-child entry point must come from the implementation under test;
a separate window, a fixture, a projection window or a discovered PID cannot stand in for it.

## Setup

Record the exact parent build tag and full commit, host OS and hardware, run ID, child and
grandchild build commits, and the isolated instance identifiers. Use synthetic data and
explicitly authorized child-window presentation. Reserve the GUI session through the normal
fleet lease; use independent tagged copies and leave the person's app and other agents'
copies alone. Keep a separate synthetic unrelated control instance with a unique state
marker. Record per-instance state, workspace markers and process identities before and after.
Use the existing hot-verify screenshots, video and receipts where appropriate.

## Cases

Each case is a separate observation with elapsed seconds measured using a monotonic clock.
Record the action, expected result, actual result, involved instance IDs, and artifact links.
For failures, record the first divergence, exact build and existing repair owner or PR.

| Case ID | Pass observation |
| --- | --- |
| embedded_launch | The tagged parent opens a real pinned child inside its pane; a frame of the child's actual UI is visible. Record request-to-usable latency. |
| child_input | Click, scroll, type and select a synthetic marker through the pane; read it back in the child. Parent and unrelated control retain their markers. |
| grandchild | Create a child of that child, verify its distinct identity and visible interactive UI, then type a different marker. |
| switch_resize | Switch focus between parent, child and sibling panes; resize in both directions. Input lands only in the focused instance and the child repaints. |
| live_web | Save a visible React edit in the child's own checkout; see it in the child and measure save-to-visible. Parent and sibling stay unchanged. |
| live_swift | Use the existing tagged Swift live path, including its required restart if applicable; verify the visible change and retained session state. |
| live_rust | Use the documented daemon live path and read back an observable change; preserve a terminal marker and verify other instances are unchanged. |
| detach_reattach | Detach to a separate window and reattach the same child, checking its identity and synthetic state. |
| child_crash | Induce a crash only in the leased, owned synthetic child; observe failure and supported recovery while parent and control remain usable. |
| cancel_launch | Cancel at an observable startup phase; confirm no stray owned processes or false ready state. |
| reconnect | Interrupt the test child's presentation connection, reconnect through the supported path and verify state readback. |
| parent_restart | Restart only the tagged parent through the supported lifecycle; verify the documented outcome for transient and pinned children. |
| simultaneous_children | Open at least two children at pinned revisions, exercise each and verify independent markers. |
| resource_pressure | Use bounded pressure on the leased test environment; verify admission, recovery and parent responsiveness. Record the resource budget and measured result. |
| state_isolation | Read back distinct child, grandchild, sibling and parent markers after the edit and lifecycle cases; compare the unrelated control. |
| clean_close | Close owned children according to their documented lifetime; measure time to reap, including helpers, and confirm no owned orphan remains. |
| unrelated_unchanged | Compare the unrelated synthetic control instance before and after; verify state and usability and check that cleanup touched only owned instances. |

Run the first five supported cases as soon as the embedded slice becomes available; preserve
partial results and blockers. Do not invent an entry point or widen capture/input permissions
to get a pass. Use the same case IDs after subsequent NIGHTLY publication, with a new run ID
and the actual installed revision. Keep performance observations separate from targets;
repeat cold/warm launches and 1/2/4/8-child runs when the leased resource budget permits.

## Receipt completeness

Keep the original artifacts in a fresh output directory. Add a `cmuxception.json` in that
directory, with schema 1, run_kind "installed", run_id, parent_tag, parent_commit (full
40-character SHA), and a cases object keyed by the case IDs above. Each case object has
outcome ("pass", "fail", "blocked" or "skipped"), observation (nonempty text),
duration_s (finite nonnegative number), and artifacts (nonempty list of paths relative to
the receipt directory). Attach the native screenshots (PNG), video (MP4), timings,
state readbacks and logs, with no personal data. Include a reason for every incomplete case.

For the detach_reattach and child_crash cases also include a readback object with before
and after snapshots. Each snapshot has parent and child records, each with an instance_id
(the stable logical instance identifier), generation (the observed process-launch identity,
encoded consistently across roles on the test host, for example PID and process start
identity to distinguish PID reuse), and commit (the full installed
build SHA). Attach the underlying identity readbacks to the case's artifacts. Parent and
child identifiers and process-launch identities must be distinct within each snapshot.
The parent identity and pinned commit must remain
unchanged. Detach and reattach must retain the child's logical identity, commit and generation.
Crash and recovery must retain its logical identity and commit while observing a new generation.
Earlier receipts missing these fields are incomplete for these two cases. These checks
validate declared identity consistency; review the original observations to establish it.

Check a complete run against the expected parent commit from the build selection:

```sh
python3 scripts/cmux-next/cmuxception-receipt.py OUT/cmuxception.json --parent-commit EXPECTED_SHA
```

Exit 0 means the required receipt fields and artifact references are complete. Exit 1 lists
missing, failed, skipped, stale or invalid evidence. The checker cannot verify that an
observation is true, that an image contains a real child, or that a video is playable.
A reviewer must inspect original artifacts and the actual build before accepting the run.
This is an opt-in dogfood completeness check, not a new repository-wide merge gate.

Portable checker tests: `python3 tests/test_app_cmuxception_receipt.py`.
These use synthetic fixtures and are never native dogfood evidence.
