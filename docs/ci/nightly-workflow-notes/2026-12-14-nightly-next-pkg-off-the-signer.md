# nightly-next-pkg: only the hand-off and the signing on the signer

RFD 0217 (Leo, 2026-12-11: "signer only signs, compile anywhere").

`nightly-next-pkg` used to mint the release App, put the gh App and rate-limit wrappers on PATH, select an Xcode and its SDK, and run `download-run-artifact.py` against the REST API, all on the signer. None of that is signing:

- The published variant now comes through `actions/download-artifact` with `run-id` set to the published build's run (`source_run`, else this run). That is the same hand-off every other signer job uses. It makes a few REST calls with the job's own token, so the job needs no App token and no rate-limit wrapper. The artifact action checks the archive digest on download.
- The job compiles nothing: `pkgbuild`, `productbuild`, `notarytool` and `stapler` run under the signer's default developer directory, so it selects no Xcode or SDK.
- The job is `continue-on-error` and every `next-pkg.sh` outcome exits 0, so a failure here never fails the nightly. Before any upload, the .pkg is still checked by the same guard, written to the same R2 keys, and signed by the same Installer identity.

Still on the signer: forgetting the kept clone's sparse mode and giving git the job's token, both of which the build-ref checkout needs.
