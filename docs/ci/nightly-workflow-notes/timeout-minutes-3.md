# nightly.yml: timeout-minutes: 3

Leo, 2026-12-09: "man ok i want us to not need ot rely on this tho" (the pin bump). cmux-infra's scripts/ci,
as publish_stable.py publishes them to this repo's public ci-infra/stable (RFD 0284), is laid over each cmux
checkout, so a CI fix there reaches this workflow with no cmux PR. Read anonymously: no secret in any job.
The ref is never a pull request's: ci-infra/stable, or vars.CI_INFRA_PIN (a full sha of it) to freeze it.
