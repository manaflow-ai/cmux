# Release Publish & Feed Safety Preflight

`scripts/release_publish_preflight.py` is a fast (`<5 s`), strictly read-only pre-flight verifier designed to run **before** any `stable-next.yml`, `publish-prepared-release.yml`, or `release.yml` publish step touches a signing runner, R2 bucket, or public Sparkle feed.

## Checks

1. **`version_monotonicity`**
   - Parses the live Sparkle appcast XML and verifies the candidate `CFBundleShortVersionString` and integer `CFBundleVersion` strictly advance past the highest published item.
   - Verifies the intended release tag does not collide with an existing Git tag or non-draft GitHub release.
   - Refuses prerelease version strings (e.g. `-rc.1`) on `stable` / `stable-next`.

2. **`asset_completeness_and_channel_safety`**
   - Verifies every expected variant for `--variants` (`arm64`, `x86_64`, `universal`, `split`, `all`).
   - Checks SHA-256 digest match (plus local file hash/size when a local path is supplied), size bounds, exact Mach-O architecture slices (`arm64`, `x86_64`, or both for `universal`), notarization acceptance + stapled ticket + `syspolicy_check` receipt presence, and non-empty release notes.
   - Enforces strict channel/bundle-ID isolation so Nightly-signed or RC-branch-stamped DMGs cannot cross-contaminate a Stable publish.

3. **`signing_notarization_readiness`**
   - Checks trusted signer pool online/idle headroom before queuing a Mac.
   - Verifies signing certificate, App Store Connect notarization API key, Sparkle EdDSA key, and R2 credential contracts are present and non-expired (warning when expiring within the headroom window).

## Usage

```bash
python3 -IB scripts/release_publish_preflight.py \
  --channel stable \
  --variants all \
  --tag v1.4.1 \
  --version 1.4.1 \
  --build 1401 \
  --appcast-file live-appcast.xml \
  --manifest candidate-manifest.json \
  --readiness-file signer-readiness.json \
  --json
```

Exit codes: `0` = PASS (or WARN without `--strict-warnings`), `2` = FAIL or budget exceeded, `3` = WARN with `--strict-warnings`.
