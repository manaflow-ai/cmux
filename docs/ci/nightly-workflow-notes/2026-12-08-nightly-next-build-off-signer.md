# nightly.yml nightly-next-build: compile the NEXT nightly off the signer

Leo, 2026-12-08: "the signing how mcuh does it even take / cant we just move the step onto a base m4", then "aka, literally
the 80 seconds we need the trust for, we go there. the build the compile whatever we can just build on anything and
everything and just keep building shit".

Measured on a signing Mac (2026-12-08): nightly-next-one held the signing Mac 38 min. Release build 893 s, codesign 80 s (the only
step that needs the Developer ID key), notarize through final DMG 493 s, smoke, verify, appcasts and uploads about 6 min.

`nightly-next-build` runs nightly-next-prebuild's own steps (`*prebuild-steps`: the compile, the cmux-tui bundle, pack,
upload `cmux-nightly-prebuilt-app-<run_id>`) on the nightly pool (`vars.CI_NIGHTLY_ONLY_RUNNER`, else
`glaeda-nightly-only-m4pro`), a trusted-only owned pool that never takes PR jobs and holds no signing key, as
docs/design/signer-service.md (cmuxterm-hq) step 4 "Build anywhere trusted" asks. It reads no signing secret.

nightly-next-one now `needs` it, so the signer starts only once the app exists; its "Take the prebuilt app" step finds the
artifact at once (`hit=true`) and skips every compile step through the existing product-reuse seam. A failed, skipped or
artifact-less build changes nothing for correctness: nightly-next-one's `if` does not read the build's result, and the take
falls back to compiling on the signer as before. The take step gets `NIGHTLY_NEXT_PREBUILD=on` while this route is on;
`nightly_prebuild.py take` then finds the artifact at once, or, with none and no guest job, compiles here.

- On by default. `vars.NIGHTLY_NEXT_BUILD_OFF_SIGNER=off` is the rollback (no build job; the signer compiles).
- `vars.NIGHTLY_NEXT_PREBUILD=on` keeps the older compile-guest path instead; the two never both upload.
- Not here yet: notarize, package and publish off the signer (the DMG around the stapled app is signed again, so
  notarize-nightly-dmg.sh still needs the identity; signer-service.md design R moves that to the signer service).
