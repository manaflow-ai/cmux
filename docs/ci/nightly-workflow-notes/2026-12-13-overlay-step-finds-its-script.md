# The cmux-infra overlay step runs without a root checkout (2026-12-13)

cmux#75047 moved the body of `Use local cmux-infra scripts/ci (zero network)` (`&ci-infra-scripts-local`)
into `scripts/ci/nightly-steps/use-local-cmux-infra.sh` and ran it by its workspace-root path. Two jobs
that reuse the anchor have no such file at the root:

- `runner-preflight` reads five named files from the host git mirror (no checkout), so the NEXT
  nightly failed at its first gate: run 49089755841 (nightly-next fb8ab9c43f9e, 08:56Z), job
  151003548277, `bash: scripts/ci/nightly-steps/use-local-cmux-infra.sh: No such file or directory`.
- the runner picker checks `scripts/ci` out under `.publish-tooling/`.

The first fix staged the helper for preflight and searched the workspace for other copies. The
picker's `.publish-tooling/scripts/ci/nightly-steps/use-local-cmux-infra.sh` is five levels deep,
beyond that search's four-level limit. A leftover root helper could also run in place of the
workflow commit's code.

The shared step now carries the overlay logic itself. It looks for `scripts/ci` directories,
including `.publish-tooling/scripts/ci`, and keeps the in-tree files when no local overlay exists.
The two decision checkouts share one sparse input list to stay within the workflow size budget.

Test: `tests/test_nightly_overlay_step_finds_its_script.py`.
