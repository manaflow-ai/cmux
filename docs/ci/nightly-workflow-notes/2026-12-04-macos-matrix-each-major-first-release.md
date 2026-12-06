# macOS VM matrix: each major's first release too (2026-12-04)

Where: `scripts/fuzz/macos-matrix/images.json` (15.0, 26.0, 27.0), `.github/macos-vm-pool.json` affinity,
`scripts/ci/nightly_runner_preflight.py` `VM_LEGS_MAX` 8, nightly.yml `vm_host_6`, `vm_host_7`, `host_6`, `host_7`.

Lawrence asked for every supported macOS release to be checked. A sweep of every release
(`scripts/fuzz/macos-matrix/sweep.sh`) found that the first release of a major can lack what later minors add:
macOS 14.0 does not export `proc_signal_with_audittoken`, and the session daemon stopped there when a hook ended.
The daily gate checked each major's newest release and 14.0 only.

- The gate now has a leg for each major's newest release and for its first release: 14, 14.0, 15, 15.0 (the
  15.0-rc image, 15.0.1), 26, 26.0, 27, 27.0. That is 8 legs; nightly.yml places up to `VM_LEGS_MAX` = 8.
- Affinity: 15.0 with 15 (cmux-macos-vm-2), 27.0 with 26 and 27 (cmux-macos-vm-1), 26.0 on cmux-macos-vm-5.
- The rest of the releases run in the sweep on fleet Tart hosts, not in the nightly: about 35 images, too many to
  pull for one nightly.
- `macos_matrix_gate.py status` prints, for recent nightly.yml runs, whether the matrix was due, its verdict
  (`nothing-checked` when it ended with no build to check) and each leg's result.

Tests: tests/test_nightly_runner_preflight.py (images.json fits the legs), tests/test_ci_macos_matrix_gate.py.
