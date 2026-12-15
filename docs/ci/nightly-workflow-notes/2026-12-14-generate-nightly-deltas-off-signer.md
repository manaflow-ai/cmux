# generate-nightly-deltas: no Xcode and no REST download on the signer

RFD 0217 (Leo, 2026-12-11: "signer only signs, compile anywhere").

`generate-nightly-deltas` signs the Sparkle deltas and the revised appcast. It used to select an Xcode and its SDK and run `download-run-artifact.py` (a ranged REST download with pool tokens) before falling back to `actions/download-artifact`, all on the signer. None of that is signing:

- The published variant now comes only through `actions/download-artifact` with `run-id` set to the published build's run. That is the hand-off every other signer job uses, and the action checks the archive digest on download.
- The job compiles nothing. The Sparkle tools are the prebuilt 2.8.1 binaries, and the deltas come prebuilt from the pool job `build-nightly-deltas`. `derive_sparkle_public_key.swift` runs under the signer's default developer directory, as `notarytool` and `stapler` do in `nightly-next-pkg`, so the job selects no Xcode and no SDK.
- The job is `continue-on-error`, so a failure here never fails the nightly. The published DMG and its appcast are already live before this job runs.

Still on the signer: forgetting the kept clone's sparse mode, giving git the job's token, and the release App with its gh and rate-limit wrappers. `fetch-previous-nightly-dmgs.py` still reads the earlier releases through `gh`. Moving that read to `build-nightly-deltas`, which already fetches the same bases, is the next cut.
