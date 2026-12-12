# nightly.yml: take-made-app

Moved from .github/workflows/nightly.yml to keep it under GitHub's workflow file size limit.
Where: job `nightly-next-one`, before `NIGHTLY_NEXT_PREBUILD: ${{ vars.NIGHTLY_NEXT_BUILD_OFF_SIGNER != 'off' && 'on' || vars.NIG`.

nightly-next-build (on unless vars.NIGHTLY_NEXT_BUILD_OFF_SIGNER is off) or the compile guest made the app: take it.
