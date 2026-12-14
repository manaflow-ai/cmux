# 2026-11-29-cef-shim-pr-compile

Above the output `cef_shim` (job `path_route`), and the `CEF_SHIM_CHANGED` env of `release-compile: Fetch the
Chromium engine`, in `.github/workflows/cmux-next.yml`; the `cef_shim` operand of `release-compile: if`.

`cef_shim` is `true` when a pull request changes what `scripts/cmux-next/build-cef-shim.sh` compiles against the
pinned Chromium engine (`scripts/ci/cmux_next_route.py` `CEF_SHIM_INPUTS`: `CEFShim/src`, the shared C header, the
pin, the build script). No Swift compile reads those files, so the build fleet's app compile passes on a shim that
does not compile, and since 2026-11-27-release-compile-pr-fleet-pass that pass skips the Mac Release compile, the only
job with the shim steps (note-68).

2026-11-29: #66874 changed `CEFShim/src/shim_history_actor.mm` and merged at 15:26Z with "cmux-next app compile
(build fleet)" green and "cmux-next Release compile (Xcode 26)" skipped. The push run's Release compile was skipped
too, so the nightly was the first thing to compile the shim: 8 nightly-next runs from 17:41Z to 19:59Z (46290971884
to 46303913835) failed on `shim_history_actor.mm:9:10: error: use of undeclared identifier 'fork_api'`, until #68324
merged at 19:49Z. That was about the last 3 h of an 11 h gap in the nightly feed (09:33Z to 20:49Z).

So on a same-repository pull request with `cef_shim`, the Mac Release compile runs once the fleet has passed the head
(not on its `fail`, already red, nor on `awaiting_land`, which has no land label yet), the engine is fetched on
whichever Mac took the job, and an engine that cannot be read is an error instead of a notice: the job's green then
means the shim compiled. Cost: 57 commits touched these paths in the 30 days to 2026-11-29, about 2 pull requests a
day, against the 526 Mac compiles a day the fleet-pass rule removed.

Leo, 2026-11-23: "de facto, im asking for 99% fewer minutes of ci time, period." The push run is unchanged.
Tests: `tests/test_cmux_next_route.py` `CefShimInputs`, `tests/test_cmux_next_checks_workflow.py`
`test_a_cef_shim_change_takes_the_mac_after_a_fleet_pass`.
