# nightly.yml: the ci-infra overlay's cleanup waits for the writer

Nightly run 48865806823 (nightly App Store shelf) laid the overlay, then failed on its own cleanup:
`rm: cannot remove '.../_temp/ci-infra.HbrohIBf/tree': Directory not empty`. The EXIT trap's `rm -rf` was the
step's last command, so its status became the step's.

The writer: `git fetch` starts auto maintenance detached (`maintenance.autoDetach`, on by default in current git),
and that child still writes under `$work/tree/.git` when the trap runs. Two changes:

- Every git call on the overlay tree (`g()` and the bounded fetch) runs with `-c gc.auto=0 -c maintenance.auto=false`,
  so nothing writes into the tree in the background.
- The trap retries the removal for up to 10 s, then keeps the step's own exit status. `$work` is a per-step
  `mktemp -d` under `$RUNNER_TEMP`, never shared, and the runner sweeps `$RUNNER_TEMP` after the job.
