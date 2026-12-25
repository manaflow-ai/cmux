# Restore a notarized Nightly package after runner loss

The protected arm64 Nightly push can retain an encrypted checkpoint for three days. This requires a dedicated random 256-bit key encoded as 64 hex digits in the protected environment secret `NIGHTLY_DMG_CHECKPOINT_KEY`. Keep it separate from Apple, Sparkle and storage credentials. The job never uploads a plaintext checkpoint. Without a key, the normal signing path runs.

The first attempt seals the final DMG after notarization, successful app checks and keychain deletion. It also seals the daemon assets and any runtime packs that accompany that particular signed app. Look for the build, Apple submission ID and SHA-256 in the seal step and a successful upload of `nightly-sealed-arm64-<run>-1`. A failed optional upload leaves the ordinary verification path intact.

For an authorized recovery use **Re-run failed jobs** on the original push. This can publish a Nightly. The successful resolver must retain its original build number and the original verified prebuild must still be available. A new push or a full rerun with a new build number signs afresh. An earlier workflow revision cannot gain this feature through a rerun.

The retry keeps normal source admission, preparation and signer placement. A missing download falls back to fresh signing. A downloaded checkpoint that fails authentication or native verification stops the retry. The retry verifies both signatures and stapled tickets on the approved Mac, then repeats the signed-app checks, distribution, bundle and launch checks and the usual publication gates. The checkpoint conveys no test verdict, signing credential or permission to publish. A newer published build can still supersede it.
