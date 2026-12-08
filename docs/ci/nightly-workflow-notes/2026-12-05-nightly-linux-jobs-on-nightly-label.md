# The nightly's Linux jobs ask for the owned pool, not a cloud's name

Leo, 2026-12-05, on #74950: "why are you still labelling them as gcp. why are you even bothering with these labels. we have servers"

Every Linux job in `nightly.yml` asks for an owned-pool label (`cmux-need-xl`, `cmux-need-secret-nightly`, or
`cmux-linux`), served only by the owned Linux servers. No `cmux-gcp-nightly-*` name remains. #76467 landed the
provider-agnostic `cmux-need-*` labels on the base; this note records that #74950 resolved its conflict by taking
those labels, since they already meet the ask.

The nightly's priority comes from the scheduler (workflow path), not a label: teamleaderleo/leo-workspace#19270.
