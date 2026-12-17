# nightly.yml: a-forced-build-waits-its-turn-any-other

Moved from .github/workflows/nightly.yml to keep it under GitHub's workflow file size limit.

A forced build waits its turn; any other run whose source another live run is building is a
duplicate: that run publishes this source, so this one ends now instead of holding a runner and
the feed alarm until it can find the source published. published=true skips the build and retry.
A plain string, not an array: bash 3.2 (a macOS runner's /bin/bash) treats an empty array as unbound under set -u.
