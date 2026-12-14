# A feat-cmux-next pull request's cmux-next run lays ci-infra/stable in path routing, with no overlay job

Where: `ci-infra-overlay` (now skipped on a pull request into feat-cmux-next or a lane/ branch without full-ci), and
`path_route`'s steps "Lay ci-infra/stable scripts/ci here (pull request)" and "Upload it for this run's jobs".

Why: on a pull request the overlay job is a public, keyless `git fetch` of `ci-infra/stable` (about 5 s of work), but
it was a job of its own, so every check of the run waited for one more Linux pickup before path routing started.
Over the 69 finished cmux-next pull request runs on the 80 newest feat-cmux-next PRs (2026-12-11 01:14Z), the run's
end (the push-to-verdict sample for a head that waits on no compile) was p50 4.2 / p95 83.5 min; the overlay job's
pickup was p50 2.2 / p95 83.3 min of it (mean 14.0 of 17.1), its run 0.1 min, path routing's own pickup p50 0.3 min.

When the overlay job skipped, path routing does the same fetch in its own job and uploads the same
`ci-infra-overlay-cmux-next` artifact, so every job behind it lays it as before. The overlay job still runs where
`checks` (which needs only it) can run on a pull request (another base, or full-ci), and on every push and dispatch
(its keyed `ci-stable` fetch holds the deploy key, which no other job may). A failed fetch is fail-soft as before: the
run uses this commit's own scripts/ci.
