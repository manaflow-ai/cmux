# nightly.yml: CMUX_TUI_TREE_SEARCH_COMMITS: "300"

The resolver bounds: NIGHTLY_TREE_MATCH asks the same search before building the tip. Both the pending step and the resolve step use the same value.

300 commits, not 50: a tree takes 1.5-2 h to publish and feat-cmux-next lands about 40 commits an hour, so the newest published tree commit is 60-100 commits behind the tip. At 50 the search found none (run 48370324090, 2026-12-09); the tip built, waited 30 min for its own tree and failed. The 24 h age bound and the same-paths rule still hold.
