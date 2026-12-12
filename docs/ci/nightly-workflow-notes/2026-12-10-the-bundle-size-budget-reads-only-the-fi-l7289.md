# nightly.yml: the-bundle-size-budget-reads-only-the-fi

Moved from .github/workflows/nightly.yml to keep it under GitHub's workflow file size limit.

The one-job Nightly runs the advisory bundle size report in the foreground after writing the feed,
signing the optional package, and releasing the build source reservation. The appcast saved by the successful feed
write identifies the previous public Nightly. The report uses that build's immutable DMG for the
size and file comparisons. If the appcast lacks a predecessor receipt, the report shows the current
bundle sizes without a comparison.
