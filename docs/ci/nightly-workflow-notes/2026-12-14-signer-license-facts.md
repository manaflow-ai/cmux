# nightly.yml: the live-code and recovery signers get their scripts and license facts from a pool job

RFD 0217, "signer only signs, compile anywhere". `sign-live-code-variant` and `recover-nightly-next-notarization`
still checked out the repo on the signing Mac, minted a git token for it, and fetched the `ghostty-next` submodule.
They needed the checkout only for the app license check (`scripts/verify-app-bundle-licenses.sh`). Its source
half reads the toolchain pins, `ghostty-next/build.zig.zon` and the Ghostty gitlinks (`git rev-parse HEAD:ghostty`,
`check_ghostty_vt_notices.py --print-source`).

Now that source half runs in the pool job before the signer:

- `prepare-live-code-variant` and `find-nightly-next-recovery` (step `scripts-pack`, anchor `&signer-scripts-pack`)
  fetch `ghostty-next`, run `verify-app-bundle-licenses.sh --source-facts`, and write
  `.signer/license-source-facts.env` (toolchain pins checked, Ghostty revision, libghostty-vt tree). They pack it
  with `LICENSE`, `cmux-tui/build-support/notices` and `scripts/` (minus benches, fuzz, tests) from `$GITHUB_SHA`.
  They upload the tar as `nightly-signer-scripts-<sha>-<job>` and publish its sha256 as the job output `scripts_sha256`.
- The signer downloads that tar and `*admit-signer-scripts` checks its sha256 against
  `join(needs.*.outputs.scripts_sha256, '')`: each signer job has exactly one producer among its needs, so a
  second producer would join two digests and fail closed. After the check, the step unpacks the tar into the workspace.
- In app mode, `verify-app-bundle-licenses.sh` reads `.signer/license-source-facts.env` beside `scripts/` when it is
  there, and otherwise computes the facts from the checkout as before. It still checks the bundle itself
  (`check_bundle_notices.py`, the GPL copy) on the signer.
- The bash 3.2 parse of the signing scripts (`check-bash32-parse.sh`) moved to `find-nightly-next-recovery`, which
  runs on a Mac with the checkout. Its `/bin/bash` is the same 3.2.

The signer now runs no checkout, holds no git token and makes no submodule fetch.
