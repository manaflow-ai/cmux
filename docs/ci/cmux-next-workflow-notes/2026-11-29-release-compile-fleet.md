# release-compile-fleet: the PR Release compile runs as one fleet step

Leo, 2026-11-29 (paraphrased): single-label runners must stop taking over entire Macs; follow CI v2 / RFD 0030.

On a same-repository pull request, `cmux-next Release compile (Xcode 26)` took a whole mini whenever the
build fleet's app compile (`app-compile-fleet`) gave no verdict. `release-compile-fleet` now runs first, on a
Linux gateway runner, in exactly those cases (`mac_release`, not at land, no app-compile-fleet pass, fail or
awaiting_land, no compile-status pass). It sends `scripts/ci/cmux-next-steps/release-compile-fleet-step.sh`
to the fleet with `cmux-ci run --class isolated` at the PR head, so the controller's capacity ledger admits
it on a Mac with room, and waits.

The step runs the job's checks in its order: select the CI Xcode, `check-release-compile.sh` (per-step
DerivedData), the advisory bundle notice scan, then the CEF shim compile and the Chromium Objective-C
contract when the pinned engine is readable.

- verdict `pass` or `fail`: the Mac job skips. A fail turns this job red.
  `compile-status-handoff` reads this verdict as the Mac result.
- verdict `unavailable` (no client, no route, queue past 20 min, the step never finished): the Mac job runs
  as before.

The Mac path stays for forks, other owners, no `CMUX_FLEET_CONTROLLER`, pushes (`release-compile-fast`
already covers feat-cmux-next pushes), full-ci on other bases, and `vars.CI_CMUX_NEXT_RELEASE_COMPILE_STEP = '0'`
(the undo).
