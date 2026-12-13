A Team-signed copy of this push's darwin tree build, for hot-apply into a Team-signed app (a
NIGHTLY, cmuxterm-hq#11364): cmux-tui-team-signed.yml signs it with the NEXT nightly's identity,
which only ref nightly-next can hold, so this asks for a run there. It holds nothing: no job
needs it, it never fails the run, and a missing workflow on nightly-next (before a promotion
carries it) is a warning. A feat-cmux-next dispatch asks too: the windowed tree build
(request-nightly-next.sh, publish-bot-head-tree.sh) is a dispatch, and the pushes of its key
deferred before it published, so a push-only request left that tree unsigned for good and its
daemon never hot-applied into a NIGHTLY (05817a1d2d3a, run 44978301534, 2026-11-22).
