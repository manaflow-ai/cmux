# The nightly's Linux jobs ask for the owned pool, not a cloud's name

Leo, 2026-12-05, on #74950: "why are you still labelling them as gcp. why are you even bothering with these labels. we have servers"

Every Linux job in `nightly.yml` now asks for `cmux-linux`: the owned Linux servers' pool label. Before, they named
`cmux-gcp-nightly-x64` or `cmux-gcp-nightly-jit-x64` (once GCP pools, now served only by the owned servers under those
names) or plain `cmux-linux`, with a first-attempt switch between the two.

The nightly's priority comes from the scheduler, not a label: the owned elastic runners start a `nightly.yml` job
ahead of other queued `cmux-linux` jobs by its workflow path (teamleaderleo/leo-workspace#19270). Before that rule,
the webview check and the hedge placement of a nightly run waited about 45 minutes behind pull-request jobs on
`cmux-linux`.

Memory: `check-nightly-app-store-shelf` (note-52) used the GCP name for its 32 GiB floor. The owned runners size each
job from its own measured runs across the fleet, so its earlier runs set its reserve.
