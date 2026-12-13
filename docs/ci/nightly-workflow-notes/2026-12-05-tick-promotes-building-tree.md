# The tick promotes the tip while its cmux-tui tree builds (2026-12-05)

Leo, 2026-12-05: "Go investigate and eliminate unnecessary waiting for intermediate build artifacts in our cmux
nightly pipeline. ... Our nightly should be able to consume an already-produced compatible intermediate artifact
immediately when its actual inputs are unchanged. ... Implement improvements that allow builds to make progress
independently, preserve artifact verification, and avoid indefinite waits."

## Change

`NIGHTLY_NEXT_PROMOTE_BUILDING_TREE` defaults to on in `scripts/cmux-next/request-nightly-next.sh`
(`request_tree_pending`); `0` turns it off. When the feat-cmux-next tip's tree key is a confirmed 404 and a
cmux-tui-artifacts run is building that key, the tick requests the tip at once instead of refusing it until the
tree publishes.

## Why it is safe now

- It was off because the bundle step had no fallback after #69224: NIGHTLY 46565402781 failed its bundle step
  20 min before its tree published.
- Since 2026-12-03 (`2026-12-03-tui-client-fallback.md`) the bundle step waits `CMUX_TUI_TREE_CLIENT_FALLBACK_WAIT_SECONDS`
  (120 in nightly.yml) for the build's own tree, then bundles a published tree only when its client serves every
  cmux subcommand the app spawns (`scripts/ci/app_client_contract.py`) and passes `nightly_fallback_covers.py`.
  A refused fallback waits for the own tree inside `CMUX_TUI_TREE_BUNDLE_WAIT_BUDGET_SECONDS` (1800): bounded.
- `await-tree-marker.sh` publishes a fallback-tree build only after `tree-commit-marker.sh tree-ready` verifies the
  installed tree against its publisher's manifest, and its publisher is the installed client. Verification is
  unchanged.

## Check

After merge: tick runs whose log says "not promoting ...: the nightly cannot resolve a published cmux-tui tree for
it yet" should fall, and the tip should be requested while its tree builds ("tree ... is building in the
cmux-tui-artifacts run of ..."). Nightlies that bundle a fallback tree carry the "cmux-tui fallback tree" warning.
