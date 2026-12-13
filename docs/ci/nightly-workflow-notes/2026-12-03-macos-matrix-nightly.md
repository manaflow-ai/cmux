# macos-matrix-nightly: the macOS VM matrix is its own job, and publication waits for its pass (2026-12-03)

Where: nightly.yml job `macos-matrix-nightly`; nightly-next-one's steps "Hand the final DMG to the macOS matrix job"
and "Wait for the macOS matrix job's verdict"; the same hand-over in verify-final-dmg-nightly and
verify-recovered-nightly-next; publish-nightly's `needs`, `if` and its step "Refuse a build the macOS matrix did not
check"; runner-preflight's `vm_host` output.

NIGHTLY 4690968277401 stopped in dyld before main on every macOS 15 Mac, and a 14.0 launch crash followed; the
fresh-home launch smoke runs on the signing Mac's own macOS 27 and saw neither. The matrix
(`scripts/ci/nightly-steps/macos-matrix-gate.sh`, `scripts/fuzz/macos-matrix/vm.sh --suite basics`) launches the
DMG in a Tart VM of each supported macOS (14.0, 14, 15, 26, 27). Until now it ran inside the signing jobs, and no
signing Mac holds the VM images, so it only warned.

Lawrence, 2026-12-03: "the gate runs on cmux-lawrence-2 as its own fleet job, and nightly publish waits on that
job's verdict ... Run one version at a time. Fetch one image, run it, delete it, then the next."

How it runs:

- `macos-matrix-nightly` starts with the run when it may publish (`should_publish`), on the VM host's runner, and
  fetches the largest image while the build is compiled and signed. Its concurrency group `macos-matrix-vm-host`
  keeps one matrix job on the VM host at a time (they share its image cache and its disk floor); GitHub keeps one
  more pending and cancels an older pending one for a newer run, so no backlog builds up: the cancelled run's build
  is not published, and the newer one is checked.
- runner-preflight reads the runner census (`vars.CI_RUNNER_STATE`) for the VM host's label. On proof that it is
  offline the matrix job is skipped, so it never sits queued for GitHub's 24 hours; the build is then not published
  (the waits below fail closed) and the run ends.
- The producer job uploads the exact DMG it publishes: `macos-matrix-dmg-<attempt>` (nightly-next-one,
  verify-final-dmg-nightly) or `macos-matrix-dmg-recovered-<attempt>` (verify-recovered-nightly-next), for one day.
  The matrix job reads the run's artifact list once a minute (the run's job list every third read), for at most 240
  minutes. It takes the run's own DMG as soon as it is there, and a recovered one only once every producer finished
  without the own one (publish-select-build.sh prefers the own build), and says which it checked (`checked`). It
  stops with no verdict when every producer finished without one: that build is not published either.
- One major at a time: fetch (refused when the free disk would go under 100 GB with the image on it), run, a second
  run of a FAIL on the same image, delete. 7200 s for the whole check from when the DMG arrived (4 fetches of 7 to 12
  minutes and 5 runs of about 10).
- The pass marker step "macOS matrix passed" runs only on a pass, and the job's `verdict` output is `pass` only then.
- Both waits read this run over REST on the job's token (the jobs list, the artifacts list), since each waits for a
  job that is still running, so no `needs` output or artifact download can carry it
  (tests/test_ci_no_github_token_own_run_reads.py lists `macos_matrix_gate.py` with that reason). One read a minute.
  A refusal is logged with GitHub's reason (`github_refusal.describe`); a spent rate-limit bucket is waited out to
  the wait's own deadline instead of counting toward the few failed reads that end it.
- The job names one machine in `runs-on` on purpose: a gate, not a build, so no other host may stand in
  (tests/test_ci_runs_on_fallback.py `ONE_MACHINE_BY_DESIGN`; `.github/single-host-fallbacks.json` declares the
  outcome when it is away: runner-preflight skips the job and the build is not published).
- The gate's GitHub token is kept out of the environment of everything it starts: the signing guard unsets GH_TOKEN,
  and only the gate's own reads get it back. The artifact download sends it to the API only, never to the storage
  host the API redirects to, and refuses a zip whose SHA-256 is not the artifact's digest.

Who waits:

- nightly-next-one: "Wait for the macOS matrix job's verdict" runs whenever the job may publish (`should_publish`;
  every publish step needs it too), before the Sparkle key and every publish step, and reads this run attempt's jobs
  once a minute for up to 180 minutes (`macos_matrix_gate.py await-job`). It fails closed: a failure, a cancelled,
  skipped or timed-out matrix job, a matrix job that is not in the run, a success without the pass marker, no verdict
  in time, or an unreadable API fails the step, and the publish steps after it do not run. The job's timeout went
  from 300 to 360 minutes for the longer wait.
- publish-nightly: needs `macos-matrix-nightly` and, when a nightly-next build may publish, runs only when its
  `verdict` output is `pass`; its step "Refuse a build the macOS matrix did not check" then refuses to publish the
  own build when the recovered one was checked, or the other way round. A republish (republish-nightly-next)
  publishes an earlier run's build, which was checked in its own run, so it does not wait.

Limits:

- "Re-run failed jobs" after a matrix failure in the multi-job path re-runs the matrix in a new attempt, but the
  verify job that handed over the DMG succeeded and does not run again, so there is no DMG of the new attempt and
  nothing is published; re-run the whole run instead. In the one-job path the signing job failed too (its wait), so
  a re-run of failed jobs rebuilds and hands over a new DMG.
- Cost: about 120 GB of image downloads and about 90 minutes of the VM host per checked nightly, so the published
  nightly-next cadence is bounded by the matrix: a run whose matrix job waits behind another run's past the
  180-minute hold, or whose pending matrix job a newer run replaced, is not published; the next push is.

Tests: tests/test_ci_macos_matrix_gate.py (the waits, the gate with a stand-in Tart and a stand-in GitHub API, the
wiring), tests/test_nightly_runner_preflight.py (`vm_host`).
