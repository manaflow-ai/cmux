# nightly.yml, job `runner-preflight`: note moved out of the workflow

This note sat above `runs-on: &nightly-control-runner ${{ (startsWith(github.ref, 'refs/heads/rc-dry/') || inputs.rc_dry == 'intel') && github.repository_owner == 'manaflow-ai' && 'mac-std' || github.repository_owner != 'manaflow-ai' && 'ubuntu-24.04' || vars.CI_NIGHTLY_ONLY_RUNNER || 'glaeda-nightly-only-m4pro' }}` in `.github/workflows/nightly.yml` (moved 2026-12-13 to keep the file under the 480,000-byte guard, tests/test_ci_workflow_file_size.py).

Light, secret-free gate on the nightly-only Mac pool, never cmux-need-xl (RFD 0021 step 2).
