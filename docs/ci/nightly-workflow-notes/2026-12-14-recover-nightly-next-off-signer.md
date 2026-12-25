# recover-nightly-next-notarization: create-dmg packed on the pool, no Xcode on the signer

RFD 0217 (Leo, 2026-12-11: "signer only signs, compile anywhere").

`recover-nightly-next-notarization` continues a pending notarization. It signs the DMG around the stapled app, so it needs `create-dmg`. It used to select an Xcode and its SDK, set up Node and `npm install` create-dmg (with node-gyp compiling its native deps), all on the signer. None of that is signing:

- `find-nightly-next-recovery` runs on a pool Mac. When it finds something to continue (`steps.find.outputs.found`), it installs create-dmg and packs it with `scripts/create-dmg-kit.sh pack`. That is the same Node and the same `CREATE_DMG_VERSION` the signer used to install, and the same kit `sign-live-code-variant` takes (2026-12-14-create-dmg-off-the-signer.md). It uploads the kit as `recovery-node-kit`, which is kept for 1 day.
- The signer downloads the kit with `actions/download-artifact` and runs the continue step under `bash scripts/create-dmg-kit.sh run`. That sets `CMUX_CREATE_DMG_TOOL` for `notarize-nightly-dmg.sh`.
- Nothing on the signer compiles. `codesign`, `hdiutil`, `notarytool`, `stapler` and the Sparkle key's `swift` run under the signer's default developer directory, as they do in `nightly-next-pkg`. So the job selects no Xcode and no SDK, and no longer sets `CMUX_CI_XCODE_APP` or `CMUX_CI_REQUIRED_MACOS_SDK_MAJOR`.
- `prepare-live-code-variant` folds its install and pack into one step, so nightly.yml stays under its size budget.

Still on the signer then: git's token, the release App with its gh and rate-limit wrappers (the continue step read the candidate runs' artifacts with `gh run download`), and the notices submodule. The gh calls and the release App moved to `find-nightly-next-recovery` on 2026-12-15 (2026-12-15-recover-gh-calls-off-signer.md).
