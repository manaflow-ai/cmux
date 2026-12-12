# Bun before the Chief build: the memory inspector page (RFD 0048)

See also docs/ci/nightly-workflow-notes.md#note-13 (the pinned Bun restore).

The Bun restore and setup steps run before the OptChat Chief build, not only before the
web bundles: the Chief compiles in its memory inspector page, which is build output
(RFD 0048) and never committed.

The page is made in the foreground by `scripts/ci/nightly-steps/chief-inspector-page.sh`,
so its webviews `bun install` never runs beside the web bundle step's; it exports
`CMUX_NEXT_OPTCHAT_INSPECTOR_PAGE`, and the background Chief build reads that copy.
