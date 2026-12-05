# nightly.yml pick-nightly-next-signer: a pick whose build job is not listed yet still claims its host

Leo: "within an hour is obviously doable; within 30 minutes should be too with the fleet and the Ultra, publishing and
notarization included."

What happened, 2026-11-29: push runs 46240410133 and 46240936075 started their pick jobs at 08:08:48Z and 08:09:01Z and
gave verdicts at 08:09:40Z and 08:09:46Z. Each read the other run's jobs before that run's nightly-next-one existed, so
both saw "`cmux15-glaeda` on a fleet host: an idle signer with no nightly-next-one for it". The second build then waited 32 min
(08:09:52Z to 08:42:12Z) in the nightly-next-one-push-cmux15 group while ultra1 was wholly free.

Why: `pick()` counted only nightly-next-one jobs as claims. A pick that has run, or is running, but whose run has not
created its nightly-next-one yet, was a claim no listing showed.

Now (`scripts/ci/nightly_next_signer_pick.py`):

- `pending_picks()` finds, in the open loop runs' job listings the pick already reads, each `pick-nightly-next-signer`
  that is running or finished green and whose run has no nightly-next-one yet.
- Only when one exists does the pick read its own run's jobs (one more call) for its own pick's `started_at`.
- Each pending pick that started before this one (ties: the lower job id) takes, in that order, the host the same
  `pick()` gives it, as a waiting claim. Then this run picks. Both racing picks compute the same split: the earlier
  takes the free host first, the later the next.
- A pick that started after this one is not counted (it counts this one). A failed own-run read keeps the old pick
  without pending picks (advisory, like `failed_last`).

Detector: `tests/test_nightly_next_signer_pick.py`
`test_a_pick_whose_build_job_is_not_listed_yet_claims_its_host` (the 08:09Z case), plus the tie, later-pick,
failed-pick and failed-read cases.

Not covered: the hedge still ignores pending picks (it only names a second choice), and a pick job whose own
`started_at` is not set yet keeps the old pick.
