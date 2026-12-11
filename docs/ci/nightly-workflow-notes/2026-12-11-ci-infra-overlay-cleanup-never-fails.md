# The cmux-infra overlay's cleanup never fails the step

Run 48865806823 (2026-12-11, `nightly App Store shelf` on ovh-4): `Run cmux-infra's CI scripts at ci-stable` laid
the scripts over the checkout, then its EXIT trap `rm -rf "$work"` failed with "rm: cannot remove
.../ci-infra.XXXXXXXX/tree: Directory not empty". Under `set -e` a failed command in an EXIT trap sets the shell's
exit status to 1 even after `exit 0`, so a finished overlay turned the job red and the NIGHTLY feed held on it.

The trap now retries the remove once and then only warns: the runner's job-completed hook trims `_temp`. The scratch
repository's git runs with `gc.auto=0` and `maintenance.auto=false`, so no detached auto-maintenance process keeps
writing in the tree while the trap removes it. The same fix goes to cmux-infra `cmux/scripts/ci/ci_infra_overlay.sh` (manaflow-ai/cmux-infra lane/fire63-ci-infra-trap) and the
zero-network local overlay step.

Detector: `tests/test_ci_infra_overlay_cleanup.py`.
