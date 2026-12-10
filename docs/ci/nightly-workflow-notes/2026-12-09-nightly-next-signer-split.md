# nightly.yml: the signer split, the signer Macs only sign

Leo, 2026-12-09: "but we have multiple signers. so why should it wait so long? what the heck are the trusted things doing
if not just... signing most of the time? like they should be abel to just fit it. we should be able to just have a super
locked down thing that just signs if we need to, and go simple toehrwise".
Leo, 2026-12-09: "but it should be able to compile anywhere. it's just a build. like a dev build."

The build half writes a signed hand-off manifest and exposes its archive SHA-256 as a job output. The signer takes the
archive only when its digest and provenance match that output and the current build. The signer never compiles while
the build job is active; a missing hand-off fails quickly and retry machinery reruns it.

The old prebuild guest remains available only with `NIGHTLY_NEXT_BUILD_OFF_SIGNER=off`. The hedge compiles on the
nightly build pool and does not take a whole-Mac signing claim because it reads no signing secret.
