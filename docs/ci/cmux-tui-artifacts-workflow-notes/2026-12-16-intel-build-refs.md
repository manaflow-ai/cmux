# Which refs build x86_64-apple-darwin (`CMUX_TUI_DARWIN_X86_64`)

x86_64-apple-darwin builds only where an Intel build ships: main, feat-cmux-next, rc/** and rc-dry/** (the
publish-nothing RC dry run, decide.cjs) pushes and dispatches, plus `include_intel` dispatches. main's
commit-addressed objects and latest/ feed the universal classic app; feat-cmux-next's feed the RC nightly and
release bundle, since release candidates build from feat-cmux-next pinned by SHA and no rc/* branch is cut
(Leo, 2026-12-16: "WHY A RELEASE BRANCH??? WHY IS THERE A RELEASE BRANCH INSTEAD OF JUST MERGING INTO
FEAT-CMUX-NEXT AS NORMAL!??!?!").

Pull requests and every other branch (lanes) build aarch64-apple-darwin only: the NEXT app is arm64 only, and
the Intel leg ran about 24 min (max 38) on every PR (Leo, 2026-11-12: "WHY DO WE KEEP ... BUILDING INTEL MACS
ALL THE ... TIME").

The value is '1' or empty: steps read it as `${CMUX_TUI_DARWIN_X86_64:+...}`. A job's `with:` and `if:` cannot
read env, so they repeat the expression.
