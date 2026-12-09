# nightly.yml: the signer split, the signer Macs only sign (signer-service.md option S)

Leo, 2026-12-09: "but we have multiple signers. so why should it wait so long? what the heck are the trusted things doing
if not just... signing most of the time? like they should be abel to just fit it. we should be able to just have a super
locked down thing that just signs if we need to, and go simple toehrwise".
Leo, 2026-12-09: "but it should be able to compile anywhere. it's just a build. like a dev build."

Before: run 48254467498 compiled twice. `nightly-next-prebuild` (vars.NIGHTLY_NEXT_PREBUILD=on) compiled on the nightly
pool for 2180 s, past the take step's 25 min bound, so `nightly-next-one` compiled again on the signer (Release build
2769 s, cmux-tui bundle 986 s) while holding it; another run waited 10 min for a signer a trusted-main job held.

Now:

- `nightly-next-build` is the build half whatever `vars.NIGHTLY_NEXT_PREBUILD` says. Its pack step writes the
  hand-off manifest (cmux-infra `nightly_prebuild.py`, schema `cmux-signer-handoff`) and the job outputs the archive's
  sha256 (`app_sha256`). The pack step names where the build ran (`CMUX_BUILD_CLEAN_ENV`: `trusted-only-runner` on
  the nightly-only pool, `ephemeral-vm` on a hosted runner, or what `vars.NIGHTLY_NEXT_BUILD_CLEAN_ENV` says once the
  warm-slot machinery builds on a fresh clone). `runs-on` stays the nightly-only pool for now; the build can move to
  any builder that meets the build-anywhere rule, because the signer checks provenance, not the host.
- `nightly-next-one` already `needs` it, so it reaches a signer only once the app exists. Its take step gets
  `PREBUILT_APP_SHA256` from that job output and admits the archive only when (signer-service.md, the build-anywhere
  rule) its sha256 equals that output and the manifest's, it was built from this job's commit, for this run and ref,
  in a clean environment, reading only caches that trusted refs write. A refusal fails the job.
- The signer never compiles while `nightly-next-build` is in the run (cmux-infra#2642): with no admitted archive the
  job fails at once and the retry machinery reruns it.
- `nightly-next-prebuild` (the compile guest) runs only with the rollback.

Rollback: `vars.NIGHTLY_NEXT_BUILD_OFF_SIGNER=off` (the signer compiles, as before).

Not here yet: `nightly-next-hedge` still compiles on another signer when placed (its steps claim the whole Mac for
signing); option R (ephemeral Linux signer) is the next step.
