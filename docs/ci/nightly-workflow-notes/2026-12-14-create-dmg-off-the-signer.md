# create-dmg is installed on the pool, run on the signer (2026-12-14)

RFD 0217 asks that the signing Mac run only steps that need a signing identity or notary credentials
(`nightly_signer.nonsign_steps`). sign-live-code-variant selected an Xcode and its SDK, set up Node and npm-installed
create-dmg (its native deps compiled by node-gyp) before it signed: four steps that compile or install, none of them
signing.

- **prepare-live-code-variant** (pool Mac) now sets up the same Node (`decide`'s `node_version_22`), installs the same
  create-dmg (`CREATE_DMG_VERSION`, `scripts/ci/nightly-steps/install-create-dmg.sh`) and packs both with
  `scripts/create-dmg-kit.sh pack` into `create-dmg-kit.tar.gz` beside the grafted app. Its upload is the whole
  `live-code-variant` directory, so the one artifact carries both.
- **sign-live-code-variant** (signer) runs the notarize step as `scripts/create-dmg-kit.sh run
  ./scripts/ci/notarize-nightly-dmg.sh ...`: the kit is extracted and `CMUX_CREATE_DMG_TOOL` names its create-dmg.
  No Xcode or SDK selection: nothing on the signer compiles any more (codesign, notarytool and stapler need no SDK),
  so the job also leaves tests/test_nightly_job_sdkroot.py's compiling jobs.

The DMG is made by the same create-dmg on the same Node as before; only where it was installed moved.
