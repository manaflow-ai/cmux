# Android platform baseline

The Android twin lives in `cmux-next-android` and uses a single application ID for development and release unless a future distribution lane declares an explicit suffix.

| Setting | Value | Rationale |
|---|---|---|
| Namespace | `dev.cmux.android` | Development namespace matching the cmux mobile family without colliding with the iOS bundle. |
| Application ID | `dev.cmux.android` | Stable identity for emulator installs, deep links and local proof artifacts. A signed store build may add a flavor suffix later. |
| Compile SDK | 35 | Current Android API level supported by the checked-in Android Gradle Plugin. |
| Target SDK | 35 | Enables current edge-to-edge and notification behavior while preserving the documented minimum. |
| Minimum SDK | 28 (Android 9) | Covers the Android devices supported by the Compose app and keeps the emulator matrix practical. |
| Android Gradle Plugin | 8.7.3 | Matches the checked-in Gradle wrapper and Kotlin Compose plugin. |
| Kotlin | 2.0.21 | Matches the Compose compiler plugin in the root build script. |
| Java bytecode | 17 | Required by AGP 8.7 and configured in `app/build.gradle.kts`. |
| UI | Jetpack Compose Material 3 | Parity implementation is declarative and keeps state transitions testable. |

## Manifest capabilities

The app declares internet and network-state access for the shared mobile transport and pairing flow, and notification permission for agent asks. Cleartext traffic is denied through `network_security_config.xml`. The launcher activity handles rotation and keyboard resize without recreating the process, and the app theme keeps the true-black cmux surface while Compose supplies the detailed color scheme.

## Emulator matrix

The baseline proof should cover one API 35 emulator at phone size and one API 35 emulator at a large/foldable width. Repeat the parity matrix in light and dark system appearance, portrait and landscape, signed-out and signed-in states, with an empty/error/loading fixture. API 28 remains the minimum smoke target. The project currently has no Java runtime on this workstation, so Gradle verification is recorded as pending until a JDK 17 environment is available.
