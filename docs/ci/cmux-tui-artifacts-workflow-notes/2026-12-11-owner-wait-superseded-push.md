A superseded push (tree-preflight's stale step: a moved lane branch, a
moved pin, or a non-trunk head no open pull request has) builds
nothing, so it has no publisher to wait for and spends no API calls here.
A run that already owns its key (tree-preflight owns_key) skips this
job; every consumer reads takeover as owner-wait's or owns_key.
!cancelled(): push-gate, two levels up, is skipped on every trunk push, and without a status
function GitHub's implicit success() skipped this job there too, so a non-owner left no deferred
marker and verify-cdn-publication went red (runs 44818589673, 44834489171).
