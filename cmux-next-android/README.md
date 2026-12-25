# cmux for Android

This Jetpack Compose client targets the same mobile experience as [cmux-next-ios](../cmux-next-ios). Start with Chief, Workspaces or Settings. Search opens from Workspaces. Feed is available behind a debug setting.

**Parity is in progress.** The [matrix](../docs/android-parity/ios-parity-matrix.md) tracks behavior and evidence for each flow. A demo can show a workspace and transcript without a paired Mac. Live sign-in, pairing, streaming, reconnects, background delivery and gesture equivalence require separate checks.

## Android workflow for iOS developers

The repository's `android-live` wrapper is the Android equivalent of the iOS
development and review helpers. Run it from this directory. It selects the
checked-in SDK and local ADB server, clears inherited remote ADB selectors, and
prints masked USB IDs. Use the exact commands below instead of a personal shell
shim.

### Check the host and discover targets

```sh
cd cmux-next-android
./scripts/android-live doctor
./scripts/android-live devices
```

`doctor` checks the Android SDK, JDK, native libraries and ABI inputs. `devices`
returns emulator serials and masked USB IDs such as `usb-0123456789`. Keep the
masked ID in a shell variable and use it for later commands. The tool never
prints or accepts a raw USB identifier in a review receipt.

### Use a dedicated Android emulator

Start an existing dedicated AVD in one terminal. `--create` may create a
missing `cmux-*` AVD from an image already installed in the SDK. It never
downloads an image or replaces an existing AVD.

```sh
./scripts/android-live emulator --name cmux-postios --port 5562
```

In another terminal, build the tagged app, include the instrumentation APK, and
run it on that emulator.

```sh
./scripts/android-live build --tag ios-parity --emulator \
  --serial emulator-5562 --with-tests --run
```

Demo scenes are emulator-only and do not sign in or pair with a Mac.

```sh
./scripts/android-live run --tag ios-parity --emulator \
  --serial emulator-5562 --scene workspaces --appearance dark \
  --shot artifacts/workspaces-dark.png
```

`--run`, scenes, screenshots and test APKs are rejected for USB phones. A
normal build or review does not launch the app unless `--run`, `--launch`, a
scene, or a screenshot is explicitly requested.

### Install on a USB phone

Use a masked ID copied from `android-live devices`. A review installs one tagged
debug APK and does not launch or change login state by default.

```sh
ANDROID_USB_ID=usb-0123456789
./scripts/android-live review --tag ios-parity --device \
  --serial "$ANDROID_USB_ID"
```

To launch the already-installed app once, opt in explicitly.

```sh
./scripts/android-live review --tag ios-parity --device \
  --serial "$ANDROID_USB_ID" --launch
```

For an install-only rollout to every currently connected USB phone, use
`--all-usb`.

```sh
./scripts/android-live review --tag ios-parity --all-usb
```

`--all-usb` cannot launch, sign in, pair, select a serial, capture a screenshot,
or install the test APK. For an exact set of phones in one build, pass their
masked IDs to `--phones`.

```sh
./scripts/android-live review --tag ios-parity \
  --phones usb-0123456789 usb-abcdef0123
```

`--phones` accepts distinct masked USB IDs from the same device snapshot. It
rejects emulator IDs, raw serials, duplicates and secondary Android users.

### Sign in, pair, reconnect, and clear auth

Live review commands require an isolated lowercase `--tag`. A fresh staging
sign-in on selected phones is explicit.

```sh
./scripts/android-live review --tag ios-parity \
  --phones "$ANDROID_USB_ID" --sign-in --backend dev
```

The emulator sign-in uses the agent profile. A USB phone uses the personal
profile. Pairing additionally requires the matching tagged Mac development app
and the normal approval flow.

```sh
./scripts/android-live review --tag ios-parity \
  --phones "$ANDROID_USB_ID" --sign-in --pair \
  --mac-app /path/to/cmux-ios-parity.app
```

Use `--manual-pairing` when the person will approve pairing in the app. Use
`--approve-first` with `--mac-app` when an approval-first Mac is running. To
verify a background restart of that paired tagged Mac app and the
phone's automatic reconnection, add `--restart-mac`.

```sh
./scripts/android-live review --tag ios-parity \
  --phones "$ANDROID_USB_ID" --sign-in --pair \
  --mac-app /path/to/cmux-ios-parity.app --restart-mac
```

To remove auth from one explicit installed target, use `session` without
rebuilding. `review` can do the same after installing the current tagged build.

```sh
./scripts/android-live session --tag ios-parity --device \
  --serial "$ANDROID_USB_ID" --clear-auth
./scripts/android-live review --tag ios-parity --device \
  --serial "$ANDROID_USB_ID" --clear-auth
```

`--clear-auth` is isolated and cannot be combined with sign-in, pairing or
`--no-auth`. `--restart-mac` is valid only with `--pair` and its matching
`--mac-app`. These flows contact the selected backend and need the normal
development network. Do not place credentials in commands, receipts or the
repository.

For an already-installed tagged app, inspect a switch without starting or
restarting the app.

```sh
./scripts/android-live switch --tag ios-parity \
  --serial emulator-5562 list
```

### Reuse or build the shared Rust FFI

Android and iOS use the same Rust crates. The Android FFI helper verifies the
generated Kotlin bindings, both ABI libraries and the pinned verifier AAR. It
does not download code or trust an arbitrary generated directory.

```sh
./scripts/android-live ffi key
./scripts/android-live ffi inspect
./scripts/android-live ffi restore
```

`ffi restore` only restores a matching private local cache. When no cache entry
exists, build both interfaces from source using [FFI.md](FFI.md), then run
`ffi inspect` before the Gradle build. The generated files stay out of Git.

### Run instrumentation tests

The app and matching test APK must already be installed on the dedicated
emulator, for example by the `build --with-tests --run` command above. Run a
selected ordinary set with a new JUnit path.

```sh
./scripts/android-live test --tag ios-parity --serial emulator-5562 \
  --junit reports/android-tests.xml \
  --class BuildIdentityDeviceTest RustMobileApiTest DeepLinksDeviceTest
```

To exercise the full phone and tablet layout partition, provide a new results
directory and omit both `--class` and `--junit`.

```sh
./scripts/android-live test --tag ios-parity --serial emulator-5562 \
  --layouts --results-dir reports/android-layouts
```

Layout mode runs every ordinary method in batches, applies the phone and tablet
overrides, restores the emulator settings, and writes one `TEST-*.xml` report
per batch. It rejects an existing results directory, skips, and ad-hoc class or
JUnit selectors. The test command always targets an emulator, never a USB
phone.

### Refresh the Android screenshots

The tour, sample attachments and notification preview use Android captures in
`app/src/main/res/drawable-nodpi/onboarding_*.jpg`. Capture both appearances
on a dedicated emulator with a matching debug and instrumentation APK.

```sh
python3 -IB scripts/capture-scenes.py --serial emulator-5562 --tag ios-parity \
  --scenes terminal agent chief browser-find --themes dark light --output evidence/tour/shots
```

Check that each page has loaded. Use the full display including Android system
bars and the keyboard for Find on Page. Save the browser-find capture as
`onboarding_browser_<theme>.jpg`. For `onboarding_pushes_<theme>.jpg`, use
only the cmux cards from the Android notification shade with synthetic approval,
completion and Chief messages. Exclude other notifications and personal data.
Keep the terminal in JPEG format because the attachment demos also share its bytes.
The APK check compares each packaged image to the Android sources.

## Build a debug APK

Use a complete checkout. The build reads the shared launch mark, fonts, icons, agent symbols, localized strings, Temml math renderer, shared public client configuration and terminal assets from outside this directory. Set `JAVA_HOME` to a JDK 17 installation and `ANDROID_HOME` to an Android SDK with platform 35, build tools and platform tools. Prepare **both** native libraries using [the Rust build instructions](FFI.md).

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

## Optional Android push notifications

The default debug build has no Firebase project. It supports connected alerts and leaves closed-app alerts disabled. The API 35 demo and loopback tests work without Firebase.

For an authorized Firebase Android client, supply its public configuration through the Gradle properties `fcmProjectId`, `fcmApplicationId`, `fcmApiKey` and `fcmSenderId`. The package name must match the installed app. Keep server credentials out of Gradle, the repository and the APK. The mobile backend needs the separate FCM token table, provider configuration and a package allowlist before registration can succeed. APNs registrations stay separate.

After signing in, grant Android notification permission and turn on **Receive alerts when cmux is closed**. On launch the app asks Firebase for the current token, with a five-second timeout and the last encrypted token as a fallback. A token rotation also triggers registration. Incoming data must pass the active account, trust, decryption and replay checks before the app can post an alert. Force-stopping the app in Android settings suspends delivery until the next launch.

## Verification

Run `./gradlew :app:connectedDebugAndroidTest` with only the intended test emulator connected. Device tests exercise packaged bindings that the JVM tests cannot load. Repeat on both supported ABIs.

- [Android platform and test dimensions](../docs/android-parity/android-platform.md)
- [iOS comparison plan](docs/ios-verification-plan.md)
- [Matrix checks](parity/README.md) and [offline comparison report](../docs/android-parity/README.md)

### Exercise the packaged Rust link

The optional [host check](scripts/verify-local-link.py) creates a temporary Rust signaling server, host and stub terminal daemon. It checks an encrypted WireGuard relay, a 100,000-byte round trip and an Android daemon request. Its synthetic account is isolated from the installed user's session. The relay runs on loopback. Production TLS, account authorization, direct routes and video still need separate checks.

Build the three command-line binaries on a compatible build host using the same revision. Run the following from `cmux-next-ios/rust`.

```sh
cargo build --locked -p cmux-mobile-host --features fake-backend \
  --bin cmux-mobile-host --bin cmux-mobile-fake-backend --bin cmux-mobile-stub-tui
```

Install both debug APKs on a dedicated emulator. From `cmux-next-android`, supply the directory holding the three binaries and the emulator's exact serial and AVD name.

```sh
python3 -IB scripts/verify-local-link.py --bin-dir /path/to/host-binaries \
  --serial emulator-5554 --avd YOUR_TEST_AVD
```

Run the command again with `--pair` to exercise phone pairing. This requires OpenSSL. The supervised Rust host holds the request until the emulator observes it, presents an approval prompt through the control protocol and accepts only the matching disposable phone and proof keys. The Android client verifies the Mac proof and sends an echo over the authenticated link. The check uses ephemeral software keys. It does not establish key persistence or verify the Mac approval UI.

The script checks the device identity before starting the fixture. It allocates a temporary port with `adb reverse` and removes that mapping on exit. The test skips ordinary instrumentation runs without fixture arguments.

For a trusted reconnect test, run the same supervised local command with
`--reconnect` in place of `--pair`. The fixture reloads temporary P-256 keys
from Android Keystore, reconnects without another approval, rejects a changed
Mac key, and removes the test aliases. Only use a dedicated emulator.
