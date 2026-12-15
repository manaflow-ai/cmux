# build-sign-notarize-nightly takes create-dmg from the pool (2026-12-14, RFD 0217)

Standing order: "signer only signs, compile anywhere". docs/design/signer-service.md (Option S) has the pool build what the signer needs and hand it over; the signing Mac only signs.

- New job `pack-nightly-dmg-kit` runs on the nightly control Mac (the same label as `find-nightly-next-recovery`, which packs the same kit since #83206). It sets up Node, installs the pinned create-dmg (`CREATE_DMG_VERSION`) and runs `scripts/create-dmg-kit.sh pack`, then uploads `nightly-node-kit`. It checks out only the three kit scripts, from the host's git mirror when the host has one.
- `build-sign-notarize-nightly` no longer restores Node, sets up Node or npm-installs create-dmg. It downloads the kit and runs the DMG step through `scripts/create-dmg-kit.sh run`, which sets `CMUX_CREATE_DMG_TOOL`. The `PATH` prefix also covers build trees whose notarize script predates that variable.
- The read-only probe of the cmux NEXT App ID and profile is dropped from this job. It was `continue-on-error` and never gated the release. Moving it to the pool would spread the App Store Connect key to another host, which docs/design/owned-ci-secrets.md rules out. `nightly-next-one` still runs it.
- `nightly-next-one` keeps its Node, create-dmg and probe steps unchanged; their YAML anchors moved into that job.
- Kit retention is 3 days (report class), the same as the recovery kit.
