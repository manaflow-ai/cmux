# 2026-12-12-retry-nightly-next

Above `runs-on: ${{ github.repository_owner != 'manaflow-ai' && 'ubuntu-24.04' || 'cmux-need-secret-nightly' }}` (job `retry-nightly-next`) in `.github/workflows/nightly.yml`.

The release App key (CMUX_RELEASE_APP_, #80259) is a signing-class secret: off owned Macs, on the one-job JIT
VM the nightly's other secret-holding Linux jobs take (tests/test_ci_signing_owned_mac.py ClassificationTests).
