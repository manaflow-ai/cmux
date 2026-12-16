# Rust libraries for Android

Both debug and release builds require two native libraries. They come from existing Rust workspaces in this checkout. Generate the Kotlin interfaces with UniFFI from the same source revision as the corresponding binaries.

| Crate and source | Android outputs | Responsibility |
|---|---|---|
| [cmux-mobile-link-ffi](../cmux-next-ios/rust/crates/cmux-mobile-link-ffi) | `.generated/link-ffi/`, `libcmux_mobile_link_ffi.so` | The Mac link, channels, stream handles and mobile reducers. [CmuxMobileKit](../cmux-next-ios/CmuxMobileKit/Package.swift) links this crate through `CmuxMobileLinkFFI.xcframework`. |
| [cmux-mobile-ffi](../cmux-tui/crates/cmux-mobile-ffi) | `.generated/ffi/`, `libcmux_mobile_ffi.so` | Terminal sizing, ownership mirror, screen rules, feed push actions and install authentication. The [mobile FFI workflow](../.github/workflows/cmux-mobile-ffi.yml) builds Swift and Kotlin interfaces for this library. |

Each output directory contains `kotlin/` and `jni/{arm64-v8a,x86_64}/`. The link build also installs `rustls-platform-verifier.aar` alongside those directories for Android certificate verification. The build checks the verifier version against the Rust lockfile and validates its SHA-256. Android initializes it with the application context. The link library also exports the Rust deep-link catalog's existing C ABI, called via JNA.

## Build from source

Use an Android build host with Bash, Rustup, a native compiler toolchain, curl and shasum. Set `ANDROID_NDK_HOME` to the unpacked Android NDK. The mobile FFI workflow uses NDK r27c and cargo-ndk 3.5.4. From `cmux-next-android/`, install both Android targets for the toolchain pinned by each workspace.

```sh
(cd ../cmux-tui && rustup target add aarch64-linux-android x86_64-linux-android)
(cd ../cmux-next-ios/rust && rustup target add aarch64-linux-android x86_64-linux-android)
(cd ../cmux-tui && cargo install cargo-ndk --version 3.5.4 --locked)
./scripts/build-shared-ffi.sh
./scripts/build-link-ffi.sh
```

Keep the default output paths for Gradle. If the build host is separate, copy both generated directories including the verifier AAR into `cmux-next-android/.generated/` in the matching checkout. Rebuild after changes to the Rust source, dependencies or UniFFI interface. Generated files stay out of Git.

The Android builds request 16 KiB page alignment for both ABIs. The core build checks every ELF load segment using the NDK's `llvm-readelf`. Set `CARGO_TARGET_DIR` to an absolute path if the build host stores its Cargo outputs outside the workspace. The host library for Kotlin binding generation follows this setting.

## Older prebuilt core for 4 KiB emulators

The pinned artifact predates 16 KiB support. Its ELF segments have 4 KiB alignment. **Build from source for 16 KiB devices and distributable APKs.** Use `adb -s "$ANDROID_SERIAL" shell getconf PAGE_SIZE` to check the test emulator. A value of `4096` indicates 4 KiB pages.

For a 4 KiB test emulator with matching source inputs, `./scripts/fetch-shared-ffi.sh` can replace **only** `./scripts/build-shared-ffi.sh`. It uses Git, Python 3 and the authenticated GitHub CLI to fetch the pinned Android artifact from [the mobile FFI run](https://github.com/manaflow-ai/cmux/actions/runs/49747216956). It compares the Rust input paths, toolchain, workspace manifest and lockfile to the source commit and verifies the archive digest before extraction. The artifact has a seven-day retention period. Use the source build if the archive expires, the checkout lacks the source commit or the inputs differ.

## Check the packaged boundary

```sh
./gradlew :app:verifySharedRustFfi :app:assembleDebug
unzip -l app/build/outputs/apk/debug/app-debug.apk | grep -E 'lib/[^/]+/libcmux_mobile(_link)?_ffi\.so$'
```

Expect four entries, one per library and ABI. For 16 KiB compatibility, check APK packaging too with `zipalign -c -P 16 -v 4 app/build/outputs/apk/debug/app-debug.apk` from Android build tools 35 or newer. This checks the ZIP offsets separately from the ELF segment alignment.

Gradle checks for Kotlin sources and validates the native ELF headers before the app build. These checks cannot establish API compatibility or successful execution. Run the [device tests](README.md#verification) to exercise the Rust calls. In particular, `RustMobileApiTest` checks feed, screen and install-auth operations and `DeepLinksDeviceTest` checks the link library's catalog. A live paired session is still needed to verify transport, auth and reconnection end to end.
