# nightly.yml: the signer split, the signer Macs only sign (signer-service.md option S)

Leo, 2026-12-09: "but we have multiple signers. so why should it wait so long? what the heck are the trusted things doing
if not just... signing most of the time? like they should be abel to just fit it. we should be able to just have a super
locked down thing that just signs if we need to, and go simple toehrwise".
Leo, 2026-12-09: "but it should be able to compile anywhere. it's just a build. like a dev build."

Before: with the compile guest on, the signer waited for the guest's app only up to its bound, then compiled again
while holding the signer.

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

Not here yet: option R (ephemeral Linux signer) is the next step.

The hedge: `nightly-next-hedge` compiles on the nightly build pool (`vars.CI_NIGHTLY_ONLY_RUNNER`), never on a signer.
It reads no signing secret, so it drops the whole-Mac signing claim steps. `place-nightly-next-hedge` still decides
whether a hedge runs.
