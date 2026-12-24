# daemon-test: the base tier asks for a machine by size

Where: `.github/workflows/cmux-next.yml`, job `daemon-test`, `runs-on`.

The first attempt of a base tier run (`inputs.base_tier`) asks for a one-job runner that carries the run's own label
plus `cmux-size-6c` and `cmux-mem-20g`. Before, it named only the shared `mac-std` label, which says nothing about size,
so the job was placed as if it were small. It peaks at 19.2 GiB and needs about six cores to compile in time.

Over 26 hours to 2026-12-24 11:26Z, about 28 attempts of this job started and about 18 never reached a test: 8 were
refused for memory after waiting 30-41 minutes, and 10 hit the 60-minute limit while still compiling. The attempts that
got a runner of the right size compiled in 8.5-17 minutes.

- Only attempt 1 asks by size. A re-run takes `mac-std`, so a run that finds no machine of this size still has a route.
- `CMUX_NEXT_RUNNER` stays `mac-std` on purpose: the GUI session check and the reuse fingerprint read it.
- The time limit, the memory floors and the tests are unchanged.

Test: `tests/test_ci_owned_job_wait_rescue.py`.
