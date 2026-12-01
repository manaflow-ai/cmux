# nightly.yml: job `shadow-publisher`

RFD 0217 part 6 (clean-sheet CI, hq#26225), shadow only. After `nightly-next-one` succeeds, this job does what a
release that is a pointer move would do, from git and the write-once `builds/app/<digest>/` manifest store only:
it takes the newest first-parent commit whose app-input digest has a manifest, writes that pointer to
`<prefix>shadow-publisher/latest.json`, and compares it with the live feed (`appcast-arm64.xml`) by bundle hash:
the SHA-256 of the DMG the feed serves must equal the one the feed build's manifest recorded. The result is the
step summary.

It publishes nothing people receive and cannot hold or fail the nightly: nothing `needs` it, the job and the step
are `continue-on-error`, the job has a 10 minute limit, and the repository variable `NIGHTLY_SHADOW_PUBLISHER=off`
turns it off. It reads no GitHub state. It runs on a Linux runner, never on the signing Mac and never Blacksmith.

Implementation and tests: `scripts/ci/shadow_publisher.py`, `tests/test_ci_shadow_publisher.py`.
