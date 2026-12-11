# 2026-12-09-nightly-next-one-overlap-keyless-deltas

Above the step "Start the nearest deltas and the notes fetch (no key, no token)" (job `nightly-next-one`) in `.github/workflows/nightly.yml`.

Added by #78155 (one DMG submission for nightly-next notarization). The nearest deltas and the
release-notes fetch need no signing key and no token, so they start here and overlap notarization
instead of waiting for it (`one-job.sh deltas-start`). Skipped on fast builds, paused or test
notarization, and when the run left its slot.
