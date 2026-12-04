# fleet/test-compile: the no-record bound is 120 s

`fleet-test-compile.yml`'s compile job reads the build fleet's test-target compile with
`fleet_compile_result.py --phase test-compile`. That read submits the compile: the controller records
it (queued, then running) when the read names the head. A 404 means the controller holds no record of
the head. If a record never appears, the read ends in `none`: a warning and a green check, with no
verdict.

Until 2026-11-29 the job waited 300 s for a record (`--no-record 300`). Between 05:20 and 05:40Z on
2026-11-29, 37 fleet/test-compile jobs that were not skipped broke down like this:

- 19 ended at 310 to 349 s: `the tip check has no record of this head after 300 s`, with no verdict.
  Example: run 46229560818.
- 15 had a record. They took from 7 s (the verdict was already there) to 2,012 s (waiting on the
  pool's compile).
- 3 were cancelled.

No job finished between 160 s and 300 s. That gap means either a record was there within the first
read cycles, or it never came.

So the bound is now 120 s, two of the reader's 60 s holds. A head with no record still ends in `none`
as before, only about 200 s sooner. A head whose record exists is read until its verdict, as before,
up to `--wait 3600`.

Speed: 19 of 37 jobs × ~200 s saved. At the meter's 167 runs per 3 h (about 1,336 a day), that is
about 2.3k runner-min/day.

This shortens the wait; it does not fix the cause. The controller should record or refuse a
submitting read at once, and post the verdict itself as a check, so no runner waits on the pool.
That work lives in the controller, not in this repository.
