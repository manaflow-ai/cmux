# Packaging-only RC reuse (arm64 product reuse + packaging-time icon swap)

`nightly-next` and `rc/*` compile identical `arm64` `cmux.app` Mach-O binaries:
- Both compile with `-DCMUX_BLOCKING_CHECKS`; `BlockingViolationTable` runtime-gates activation on bundle identity (`CFBundleIdentifier`) so RC (`com.cmuxterm.app.rc`) stays quiet while sharing the compiled binary.
- Packaging-time identity (`inject-nightly-identities.sh`) stamps bundle ID, display name, URL scheme, feed URL, entitlements/profile, and runs `actool --app-icon "$CHANNEL_ICON_NAME"` (~1-2s) whenever the channel icon differs from the compiled app's `CFBundleIconName`.

To avoid compiling the `arm64` slice twice on RC cuts:
1. `nightly-next-build` / `nightly-next-prebuild` (`&prebuild-steps`) record a ~600-byte manifest (`cmux-nightly-arm64-product-<key>`) keyed by `job_input_fingerprint.py nightly-arm64-product` pointing to the already-uploaded `cmux-nightly-prebuilt-app-<run_id>` archive (zero duplicate ~700 MB upload).
2. `build-nightly-app` on `track == 'rc'` looks up that verified `arm64` product before compiling. On a hit, `app-build-release.sh` compiles only `ARCHS=x86_64` and `lipo_merge_app_bundles.py` merges the `arm64` and `x86_64` slices into a universal `cmux.app` (falling back cleanly to a full universal build on any miss or merge mismatch).
3. `vars.CI_NIGHTLY_NEXT_PRODUCT_REUSE=0` disables both recording and lookup.
