# supersede-queued-nightly-next runs cmux-infra's current script (2026-12-16)

The job ran `scripts/ci/nightly_next_supersede_queued.py` from this repository's checkout. That copy predates
cmux-infra#7681 (2026-12-13), which taught the script that `nightly-handoff-gate`, `pick-nightly-build-runner`,
"nightly-next checks before the signer" and `fixit-handoff` hold no signer and no build tree. The stale copy kept every
older run with "job nightly-handoff-gate / nightly-handoff-gate already started" and cancelled none: on 2026-12-16 runs
49699117993, 49700951202, 49702289267 and 49703518477 each waited 18 to 27 min for the one nightly-next builder behind
older runs the newer push already contained.

The job now lays the runner's local ci-infra/stable `scripts/ci` over its checkout (`&ci-infra-scripts-local`, RFD
0284, zero network), as decide, pick-nightly-build-runner and the other control jobs already do, so it runs the current
script. When no local copy is present the step keeps the in-tree script.
