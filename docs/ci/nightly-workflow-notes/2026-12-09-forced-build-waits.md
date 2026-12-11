# nightly.yml: 2026-12-09-forced-build-waits

Moved from the workflow to keep it under GitHub's file size limit.

A forced build waits its turn; any other run whose source another live run is building is a
duplicate: that run publishes this source, so this one ends now instead of holding a runner and
the feed alarm until it can find the source published. published=true skips the build and retry.
