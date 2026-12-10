# nightly.yml: - *ci-infra-scripts

The nightly workflow uses the synchronized `scripts/ci` tree and `.github/ci-infra.pin` already checked into cmux.
Every `*ci-infra-scripts` alias copies that local tree over the active checkout, including after a warm checkout, and
publishes `CI_INFRA_SHA` for the warm-checkout relay. The step has no git, curl, or token-backed fallback, so a nightly
does not download the same cmux-infra tree once per job.

The pin and manifest are maintained by cmux-infra's sync job. Update the source in cmux-infra, run its synchronization,
then review the resulting `scripts/ci` and `.github/ci-infra.pin` changes together.
