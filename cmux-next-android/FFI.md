# Shared Rust on Android

Android and iOS use one Rust implementation for terminal sizing, screen-stream
rules, install authentication, feed actions, and the `cmux.wire/1` ownership
mirror. The Android app must not copy those state machines into Kotlin.

The source of truth is `cmux-tui/crates/cmux-mobile-ffi`. It is the same crate
that exports the Swift library used by `cmux-next-ios`. UniFFI generates the
Kotlin surface and cargo-ndk produces `libcmux_mobile_ffi.so` for `arm64-v8a`
and `x86_64`.

## Build the shared artifact

On a Linux Android build host with the pinned Rust Android targets, NDK and
`cargo-ndk` installed:

```sh
./scripts/build-shared-ffi.sh
```

The script writes generated files under `.generated/ffi` and prints the exact
Gradle command. The app consumes them through `-PcmuxFfiKotlinDir` and
`-PcmuxFfiJniLibsDir`. `:app:verifySharedRustFfi` checks both ABIs and prevents
an emulator or release build from silently using a forked Kotlin protocol.

The checked-in UI-only debug build has no native library. `RustMobileApi` keeps
that mode useful for Compose previews while exposing one seam for all Rust JSON
operations. A production/emulator build runs the verification task and calls
the generated UniFFI binding.

CI uses the authoritative workflow at
`.github/workflows/cmux-mobile-ffi.yml`. Its Android job builds the host
library, generates Kotlin, builds both Android ABIs with cargo-ndk, runs the
Kotlin fixture tests, and assembles the AAR.
