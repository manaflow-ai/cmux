cmux-tui-artifacts.yml: 2026-12-10-every-main-push-that-can-change

Moved from the workflow to keep it under GitHub's file size limit.

Every main push that can change the binaries republishes the immutable
commit-addressed artifacts and the rolling latest/ manifest: cmux Cloud
machines install the daemon from latest/manifest.json and the macOS app
bundles the matching client from it (scripts/install-cmux-tui-client.sh),
so latest must track main. Manual dispatch stays for re-publishing.

cmux-next dogfood, tagged and nightly builds bundle the daemon built from
their own cmux-tui source (scripts/cmux-next/pin-cmux-tui.sh --help): the
tree key is the git tree hash of the cmux-tui tree and the ghostty
gitlink. Trusted pushes to the cmux-next branches publish
cmux-tui/tree/<key>/ after the build and the cmux_next_ daemon tests pass.

Every non-lane branch of this repository publishes its tree on request only
(ci-min-per-pr-30; a pull request head's push was 29.8k runner-min a day,
25.8 per merged PR, 11-22 21Z..11-23 21Z): a dispatch of this workflow on
the branch (the hot verify rust look sends one), a cmux-next dispatch, or
the Cmux-Daemon-Tests: run trailer asks for it, so a same-repository branch
can still repair its own tree without a hand-pushed cmux-tui-pin-* ref. A
dispatch on any branch, lane/ included, publishes what a push would: the
commit manifest, the tree and the commit's mac-live.json (`cmux app try PR`).
vars.CMUX_TUI_BRANCH_ON_REQUEST=0 restores "any open pull request head"
(cx-r2is). tree-preflight's superseded step skips the rest before any build
(scripts/ci/cmux_tui_superseded_push.py). Lane branches are excluded from
this push trigger entirely because their trees have no nightly or release
consumer. The feat-cmux-next tree-request workflow remains the repair path
for a missing tree. Forks never push here. Pull requests do not publish
synthetic merge trees: path routing skips a cold own tree with a named
reason until a trusted feat-cmux-next publication exists. A branch push
whose tree key is already published spends no macOS time (run_macos=false)
and publishes nothing.
