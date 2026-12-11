# nightly.yml: one ci-infra/stable commit per run

Moved from .github/workflows/nightly.yml to keep it under its size budget (tests/test_ci_workflow_file_size.py).

Design: cmuxterm-hq docs/design/cmux-ci-live-infra-ref.md. cmux CI runs cmux-infra's scripts at the live ref
ci-infra/stable (vars.CI_INFRA_PIN freezes it); there is no pin bump, and "the resolved sha goes to the job summary
and to `CI_INFRA_SHA`, so any run can be reproduced". This change keeps that ref and that trust: the commit is still
ci-infra/stable's (or the pin's), resolved by the overlay step itself, never by an input, head ref or event field.

What changed: each job used to resolve ci-infra/stable when it started, so two jobs of one run could lay different
cmux-infra commits. Run 48757528629 (2026-12-11) did: nightly-next-build laid cmux-infra 2dd140dd, which did not
publish the R2 prebuild handoff, and nightly-next-one laid f02b26f5, which waited for it. The signer waited out its
budget on a handoff the producer never published and failed.

Now decide records the ci-infra/stable commit its overlay step laid (CI_INFRA_REF_SHA, output ci_infra_ref), and the
handoff jobs (nightly-next-one, nightly-next-prebuild, nightly-next-build, nightly-next-hedge, through `&one-env`)
pass it as CI_INFRA_RUN_REF. The overlay step fetches that commit instead of the live ref, so producer and signer run
the same scripts. Order: a full-sha vars.CI_INFRA_PIN wins (the design's emergency freeze), then CI_INFRA_RUN_REF,
then ci-infra/stable. A run ref GitHub no longer has falls back to ci-infra/stable as a missing pin does. When decide
could not name the commit (the codeload fallback), the output is empty and each job resolves the live ref as before.

Test: tests/test_nightly_one_ci_infra_ref.py.
