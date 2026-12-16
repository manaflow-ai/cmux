# cmux for Android

This Jetpack Compose client targets the same mobile experience as [cmux-next-ios](../cmux-next-ios). Start with Chief, Workspaces or Settings. Search opens from Workspaces. Feed is available behind a debug setting.

**Parity is in progress.** The [matrix](../docs/android-parity/ios-parity-matrix.md) tracks behavior and evidence for each flow. A demo can show a workspace and transcript without a paired Mac. Live sign-in, pairing, streaming, reconnects, background delivery and gesture equivalence require separate checks.

## Build a debug APK

Use a complete checkout. The build reads the iOS onboarding assets, shared public client configuration and terminal assets from outside this directory. Set `JAVA_HOME` to a JDK 17 installation and `ANDROID_HOME` to an Android SDK with platform 35, build tools and platform tools. Prepare **both** native libraries using [the Rust build instructions](FFI.md).

From `cmux-next-android/`, run

```sh
./gradlew :app:verifySharedRustFfi :app:testDebugUnitTest :app:assembleDebug
```

The APK is `app/build/outputs/apk/debug/app-debug.apk`. Use a dedicated Android emulator and substitute its serial from `adb devices` below.

```sh
export ANDROID_SERIAL=emulator-5554
adb -s "$ANDROID_SERIAL" install -r app/build/outputs/apk/debug/app-debug.apk
adb -s "$ANDROID_SERIAL" shell am start -W -n dev.cmux.android/.MainActivity
```

On a fresh install, a normal launch opens onboarding. On subsequent launches, the app checks the saved account and setup state. Use a debug scene to inspect a populated list without signing in.

```sh
adb -s "$ANDROID_SERIAL" shell am start -W -n dev.cmux.android/.MainActivity \
  --es screen workspaces --es appearance dark
```

Try `welcome`, `chief`, `sidebar`, `feed` or `settings` in place of `workspaces`, or change `dark` to `light`. These launch extras select demo data only in debug builds. To test normal launch again, disable mock data in developer settings if enabled, force-stop the app in the test emulator and launch without extras.

## Verification

Run `./gradlew :app:connectedDebugAndroidTest` with only the intended test emulator connected. Device tests exercise packaged bindings that the JVM tests cannot load. Repeat on both supported ABIs.

- [Android platform and test dimensions](../docs/android-parity/android-platform.md)
- [iOS comparison plan](docs/ios-verification-plan.md)
- [Matrix checks](parity/README.md) and [offline comparison report](../docs/android-parity/README.md)
