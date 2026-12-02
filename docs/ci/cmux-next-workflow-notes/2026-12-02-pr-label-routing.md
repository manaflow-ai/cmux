# PR label routing and concurrency

In `.github/workflows/cmux-next.yml`, see `path_route: EVENT_LABELS` and workflow concurrency.

The first attempt for an unlabeled opening into `feat-cmux-next` uses the
event labels when the PR fast tier and one-shot full CI are enabled. Other
PR runs read live labels, with the event as a fallback. The path router
exports the result as `needs.path_route.outputs.labels` (`,a,b,`).

A delayed synchronize event once carried an older label snapshot and cancelled
the full-ci run in the shared concurrency group (cmux#56909). Full-ci and
ready-to-land additions now queue in separate groups keyed by label and head.
A later opening or synchronize can no longer cancel either handoff. Reruns
still read live labels so they pick up a dev-build request added after opening.
