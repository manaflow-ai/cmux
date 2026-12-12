# nightly.yml: control jobs' timeout-minutes cover the cmux-infra overlay

Leo: never cancel a started nightly. Of 107 nightly-next runs in the 24 h to 2026-12-10 18:00Z, 14 ended
"cancelled". The ones read had no cancel from a person or a tool: GitHub records a job that hits its own
timeout-minutes as cancelled, and that sets the run's conclusion.

- pick-nightly-next-signer (budget 3 min), run 48514857455: the overlay step (`&ci-infra-scripts`, its own bound
  3 min, fail-soft) ran 09:36:52Z to 09:38:49Z, the pick started 09:38:51Z and was cut at 09:39:11Z. Same in run
  48460581581. The pick is continue-on-error, so nightly-next-one went on with the fallback signer, not the picked one.
- runner-preflight (budget 3 min), run 48492388290: cut while its overlay fetch failed.

Every job with the overlay now has timeout-minutes >= the overlay's bound + 3 (runner setup, checkout, own steps):
3 -> 6 (runner-preflight, release-unadopted-nightly-next-source), 3 -> 8 (pick-nightly-next-signer: two 1-min token
steps and a 2-min pick), 5 -> 6 (four more), 5 -> 15 (shadow-release-publisher, the same value as cmux#75799).
Detector: tests/test_nightly_job_budget_covers_overlay.py (ci-guards, group ci).
