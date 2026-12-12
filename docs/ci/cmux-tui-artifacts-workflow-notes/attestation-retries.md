The attestation is the only GitHub API write on the publish path, and it
fails when GitHub refuses it for the rate limit ("API rate limit exceeded
for installation": runs 40376958903 and 40380418761 on 2026-10-26 left
their trees unpublished, and nightly-next promotion waited an hour). One
retry 4 s later was not enough: run 40422130372's core budget had calls
left, so the refusal was GitHub's secondary limit, and the retry hit it
again. So it is tried four times. Each failed try waits through
scripts/ci/gh_budget_wait.sh --backoff-probe, which reads the attestations
API (the refused write's own API, with the same token) and, while GitHub
refuses that read for the rate limit, waits for the reset the refusal
names and reads again; the next try runs once GitHub answers it. A fixed
60, 120 and 240 s, at most 15 minutes in all, was not enough: owner run
41017791425 (2026-10-30) was refused at 07:14, 07:15, 07:17 and 07:21,
the limit still holding at its last try, so tree 13939dda was never published
and the nightly fell behind. When the read is answered at once (a limit
it does not share), the try waits as --backoff does (until the reset when
/rate_limit reads a budget exhausted, else 60, 120, 240 s). At most 50
minutes in all, inside the job's 75 with its 15 minutes of work. The
last try is not continue-on-error, so no binary is published without
provenance.
Attest with the release App's own API budget: GITHUB_TOKEN's shared one held runs 48113865697 and
48118686758 12 min. feat-cmux-next only (its key stays off branch code); else, or a failed mint: GITHUB_TOKEN.
