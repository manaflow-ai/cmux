# 2026-11-30-close-nightly-failure-issue-ratelimit

`close-nightly-failure-issue` runs after a nightly has published. Runs 46309573249, 46311544187 and 46344343347
shipped, then went red because the shared installation token was rate-limited past the job's end (the 03:29Z
reset was 27 min away, the job has 15). The job already reads open failure issues in one call and retries a
rate limit that resets in time.

Now a 403 or 429 that it can't wait out leaves the issue open with a warning and passes. The build is published, and
the next published run closes the issue. Other errors still fail the job.

Kept from the script's old comments: a rate-limited request waits for its reset and goes again, as
report-nightly-failure's do (run 45823496118 lost this close to one, 2026-11-26). Waits total at most 10 min,
since this job holds a nightly Mac, and JOB_END_EPOCH caps them. A reset past the job's end tags the error with
`rateLimitedUntil`. The close step catches only that tag and warns; any other error, including a permission 403,
still fails the job.
