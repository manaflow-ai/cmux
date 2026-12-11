# 2026-11-27-check-nightly-app-store-shelf-1

Above `report-nightly-shelf-red:` (job `check-nightly-app-store-shelf`) in `.github/workflows/nightly.yml`.

The App Store shelf is advisory: a red opens or updates an issue and never holds the publish (Leo, 2026-11-25:
"some of these checks are they too frivolous to block nightly on? we need to make sure we can just have stuff be ok").
The shelf step keeps its failure outcome as a job output while continuing the job, so the reporter still opens or updates
the issue without turning the published nightly workflow red. The regression is checked by
`tests/test_nightly_publish_guard.py`.
