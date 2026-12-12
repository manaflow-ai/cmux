# nightly.yml: job `decide`, outputs `should_build` and `should_publish`

Clean-sheet CI RFD 0217, step 3: a landing that changes no app input builds nothing. When the step "Shadow the
app-input digest" reports `skip_unchanged=true`, the decide job reports `should_build=false` and
`should_publish=false`, so no build, sign or publish job starts; the shadow release publisher still runs.

`skip_unchanged` is true only when the repository variable `NIGHTLY_SKIP_UNCHANGED_APP` is `on`, `would_reuse` is
exactly `true` (the candidate's app-input digest equals the last published commit's), the run is not forced and
not a manual dispatch. Any error in the digest step leaves `would_reuse=unknown`, so the run builds as before.
Off by default.
