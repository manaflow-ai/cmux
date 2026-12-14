# 2026-12-12-nightly-next-hedge

Above `runs-on: ${{ startsWith(github.ref, 'refs/heads/rc-dry/') && github.repository_owner == 'manaflow-ai' && 'mac-std' || vars.CI_NIGHTLY_ONLY_RUNNER || 'glaeda-nig` (job `nightly-next-hedge`) in `.github/workflows/nightly.yml`.

The signers only sign (docs/ci/nightly-workflow-notes/2026-12-09-nightly-next-signer-split.md): the hedge compile
runs on the nightly build pool, beside nightly-next-build, never on a signer, so it needs no whole-Mac signing claim.
