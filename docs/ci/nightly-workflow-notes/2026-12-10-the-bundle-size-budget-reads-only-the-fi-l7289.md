# nightly.yml: the-bundle-size-budget-reads-only-the-fi

Moved from .github/workflows/nightly.yml to keep it under GitHub's workflow file size limit.

The one-job Nightly runs the advisory bundle size report in the foreground after writing the feed
and before the process check for the optional package. The previous DMG download can then finish
outside the Sparkle signing path. The GitHub release mirror waits for the one-job Nightly, so the
report still compares the current DMG with the previous GitHub release.
