# The cmux-infra overlay step finds its script in any checkout (2026-12-13)

cmux#75047 moved the body of `Use local cmux-infra scripts/ci (zero network)` (`&ci-infra-scripts-local`)
into `scripts/ci/nightly-steps/use-local-cmux-infra.sh` and ran it by its workspace-root path. Two jobs
that reuse the anchor have no such file at the root:

- `runner-preflight` reads five named files from the host git mirror (no checkout), so the NEXT
  nightly failed at its first gate: run 49089755841 (nightly-next fb8ab9c43f9e, 08:56Z), job
  151003548277, `bash: scripts/ci/nightly-steps/use-local-cmux-infra.sh: No such file or directory`.
- the runner picker checks `scripts/ci` out under `.publish-tooling/`.

Now `runner-preflight` reads the script with its other files, and the step runs the first copy it
finds (the workspace root, else any `scripts/ci` up to four levels down, the depth the script itself
searches for `scripts/ci`; the script sits two levels below it, so `find -maxdepth 6`). The first
version used `-maxdepth 4`, which cannot reach `./.publish-tooling/scripts/ci/nightly-steps/use-local-cmux-infra.sh`
(depth 5), so `test_runs_a_copy_under_a_side_checkout` failed on base, and no workflow ran the test
(cmux#82192 run 49100802330). Now `ci-guards.yml` runs it. With no copy it says so and the job runs its in-tree scripts/ci, which is
what the script does when it finds no overlay source.

Test: `tests/test_nightly_overlay_step_finds_its_script.py`.
