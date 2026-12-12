x86_64-apple-darwin builds only where an Intel build ships: main, rc/** and rc-dry/** (the publish-nothing RC
dry run, decide.cjs) pushes and
dispatches from main, whose commit-addressed objects and latest/ the
universal classic app and the RC nightly and release bundle. Pull requests and every other branch
(feat-cmux-next, lanes) build aarch64-apple-darwin only: the NEXT app is
arm64 only, and the Intel leg ran about 24 min (max 38) on every PR
(Leo, 2026-11-12: "WHY DO WE KEEP ... BUILDING INTEL MACS ALL THE ... TIME").
'1' or empty: steps read it as ${CMUX_TUI_DARWIN_X86_64:+...}. Job `with:`
and `if:` cannot read env, so they repeat the expression.
