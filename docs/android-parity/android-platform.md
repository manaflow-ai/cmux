# Android platform and verification targets

The [Android app](../../cmux-next-android/README.md) runs in a single activity with Jetpack Compose Material 3. Its [Gradle configuration](../../cmux-next-android/app/build.gradle.kts) and [manifest](../../cmux-next-android/app/src/main/AndroidManifest.xml) define the supported platform.

| Setting | Value |
|---|---|
| Namespace and application ID | `dev.cmux.android` |
| Android version | Android 9 (API 28) minimum, API 35 compile and target |
| Packaged ABIs | `arm64-v8a` and `x86_64` |
| Toolchain | JDK 17, Gradle 8.10.2, Android Gradle Plugin 8.7.3 and Kotlin 2.0.21 |
| Native libraries | [Mobile core and Mac link](../../cmux-next-android/FFI.md), both required |
| Shared assets | iOS launch mark, onboarding images and font, Ghostty VT WebAssembly and license notices |

## Platform behavior

- **Navigation** uses the launcher activity for both new and resumed intents. The manifest registers cmux schemes, selected HTTPS paths and OAuth return URLs. Test incoming links on cold launch and while the target screen is open. HTTPS handling also depends on Android App Links verification for the installed signing identity.
- **Privacy** uses Android Keystore for the key that encrypts account records. The manifest disables app backup and cleartext traffic through the Android network security configuration. When app lock is enabled, the activity sets `FLAG_SECURE` and requests device authentication after leaving the app. Check this flow separately from screenshot collection.
- **Hardware and permissions** include network state, internet access, notifications, biometrics, camera and microphone. Camera and microphone hardware are optional. Exercise both denial and retry. The non-exported file provider grants access to selected camera and preview cache files.
- **Layout** handles screen size, orientation, keyboard and system appearance changes in the activity. Check restoration after process recreation separately from rotation.

## Coverage to establish

Use an API 35 phone for the regular comparison, a wide or foldable device for split layouts, and an API 28 emulator for minimum-version smoke tests. Run the native tests on both packaged ABIs. For each relevant flow, record the device, OS, orientation, appearance, font scale, motion setting, keyboard state and data source. Include signed-out, empty, loading, error, offline, reconnecting and populated states.

A successful debug launch covers only that configuration. Demo scenes cannot establish live authentication, notification delivery, transport fallback or input round trips. Keep unverified cases visible in the [parity matrix](ios-parity-matrix.md) and the [side-by-side report](README.md).
