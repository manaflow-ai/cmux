# Retain the encrypted Nightly checkpoint: a 3 minute bound

The step uploads the sealed, notarized checkpoint so that a later attempt of the same run can skip notarization
(about 8 min). It runs on the feed's path, before syspolicy_check, the verify steps and publication, and it is
continue-on-error, so its bound is exactly what a stalled upload costs every run.

Measured 2026-12-16: ten published nightly-next runs (49717922809 through 49754458709, 04:24-08:33Z) uploaded it
in 63-116 s. Run 49774983403's upload stalled at about 210 MB and ran out the old 8 min bound
(10:58:55-11:06:55Z): the checkpoint was lost anyway and the feed waited the full 8 min of a 24 min signer.

3 min keeps every measured upload with room and caps a stall at 3 min. A lost checkpoint costs only a re-notarize on
a retry attempt, which is rare.

## The cause: five upload streams

The checkpoint is about 368 MB (368,522,380 bytes in run 49754458709). In run 49774983403 it reached 352 MB by 11:03:19Z, then its last two 8 MB blocks stalled until the 8 min bound. The step sent blocks five at a time, the upload-artifact default. The app and dSYM uploads already send 32 at a time (`&artifact-upload-concurrency`). The checkpoint now does the same, and the 3 min bound stays as the backstop.
