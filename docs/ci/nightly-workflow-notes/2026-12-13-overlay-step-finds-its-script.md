# The cmux-infra overlay step finds its script in the declared checkout (2026-12-13)

cmux#75047 moved the body of `Use local cmux-infra scripts/ci (zero network)` (`&ci-infra-scripts-local`)
into `scripts/ci/nightly-steps/use-local-cmux-infra.sh` and ran it by its workspace-root path. Two jobs
that reuse the anchor have no such file at the root:

- `runner-preflight` reads five named files from the host git mirror (no checkout), so the NEXT
  nightly failed at its first gate: run 49089755841 (nightly-next fb8ab9c43f9e, 08:56Z), job
  151003548277, `bash: scripts/ci/nightly-steps/use-local-cmux-infra.sh: No such file or directory`.
- the runner picker checks `scripts/ci` out under `.publish-tooling/`.

#82243 extended the search to six levels, enough to reach the picker script at depth
five. A stale root copy could still win that search. Use only the job's declared path.

The preflight now reads the tracked `scripts/ci-infra-local-overlay` helper with its other files. The picker runs it in
`.publish-tooling` on nightly-next and RC branches. The other jobs use the workspace root.
A job that deliberately skips checkout also skips the overlay. A staged checkout requires
a working helper. If no local cmux-infra source is available, that helper leaves the staged
scripts in place. It never searches or updates a different checkout on the same runner.

Alongside the existing `ci-guards` coverage, the routed `nightly-sim` job runs `tests/test_nightly_overlay_step_finds_its_script.py`
before laying ci-stable. The replay stages only the files declared in the workflow, using
the checked-out commit as the local mirror and sparse checkout source.
