# The golden compile carries its verdict when no compile input changed (2026-12-06)

Leo, 2026-12-05: "Our nightly should be able to consume an already-produced compatible intermediate artifact
immediately when its actual inputs are unchanged. Investigate whether commit-based dependencies can become exact
input-based dependencies ... preserve artifact verification, and avoid indefinite waits."

## Change

`nightly-golden-compile.yml` starts with a `carry` job outside the compile's concurrency group. It reads the files
changed from `refs/golden/compile` to the pushed commit (`scripts/ci/nightly_golden.py carry`). When every one is a
path the Release compile never reads (`INERT_PREFIXES`, root Markdown), the commit gets `nightly-golden/compile`
green at once ("carried from golden ...") and the ref moves; the compile job is skipped. Any other path, a renamed
input, a commit that is not ahead of the golden one, a list the compare API may have cut (300 files) or a failed
read compiles as before.

## Why it is sound

The verdict covers the compile's inputs, and the carried diff touches none of them: the paths were checked against
everything the compile reads (`cmux.xcodeproj`, `cmux.xcworkspace`, every `Package.swift`, the build-phase scripts,
`scripts/ci/nightly-golden-compile.sh` and what it sources). `webviews/`, `cmux-tui/`, `schemas/`, `web/`,
`cloud-ts/` and `scripts/` are read, so they always compile. The diff is from the last golden commit, not the parent,
so an input change anywhere since then compiles. A carry never runs before a compile it depends on: it needs no
running compile, only the recorded ref.

## Check

After merge: a docs-, workers- or iOS-only push shows "golden verdict carry" green in seconds and a skipped compile.
A push touching a compile input compiles as before.
