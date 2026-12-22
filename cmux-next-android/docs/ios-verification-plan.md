# Verify iOS alongside Android

Run commands from the repository root. Use the same source revision for both platforms, including the shared Rust crates and their lockfiles. If a previous iOS capture is reused, record its actual revision and verify that every relevant build input still matches. Rebuild after any change to those inputs.

## Inventory and test selection

```sh
bash cmux-next-android/scripts/verify-ios-static.sh
python3 -I cmux-next-ios/FlowSuite/select_flows.py --check
python3 -I cmux-next-ios/FlowSuite/select_flows.py --base origin/feat-cmux-next --head HEAD
```

The static script checks flow identifiers and file names, scans the Swift package manifest for targets and products, and counts source files. To include the flow selector's unit tests, run

```sh
VERIFY_IOS_FLOWSUITE=1 VERIFY_IOS_FLOWSUITE_TIMEOUT=120 \
  bash cmux-next-android/scripts/verify-ios-static.sh
```

A timeout leaves the selector tests unverified. These checks do not compile the iOS app or exercise the Android bindings. The selector uses committed changes for the specified revisions, so review uncommitted changes separately.

## Build and run the iOS reference

1. Build the `cmux-next-ios` simulator app with its matching `CmuxMobileLinkFFI.xcframework`. Use the Demo configuration for fixtures. For changes to shared logic, run the affected Rust and Swift tests and the iOS UI tests selected above.
2. Install the resulting simulator app on a dedicated test simulator. Check a normal cold launch and a relaunch after backgrounding. Confirm the expected screen is visible before capturing. An OS splash screen, permission prompt or stale frame can obscure the app.
3. Capture the same data and appearance on [Android](../README.md). Use fixtures for repeatable visual comparisons and a separate test account with an approved Mac for live session checks. Label each capture with its data source.

For example, set `IOS_SIM` to the test simulator's identifier and `ANDROID_SERIAL` to the test emulator's serial. Once both Workspaces screens have settled in dark appearance, capture the pair.

```sh
mkdir -p artifacts/ios-parity/evidence/screens artifacts/android-parity/screens
xcrun simctl io "$IOS_SIM" screenshot artifacts/ios-parity/evidence/screens/workspaces-dark.png
adb -s "$ANDROID_SERIAL" exec-out screencap -p > artifacts/android-parity/screens/workspaces-dark.png
```

Use `xcrun simctl io "$IOS_SIM" recordVideo` and `adb -s "$ANDROID_SERIAL" shell screenrecord` with output filenames for gestures and transitions. Review the resulting frames before adding them to the report. Exclude credentials, account details, pairing codes and private workspace content.

## Assess the evidence

Follow the [report format](../../docs/android-parity/README.md) for filenames, variants and review hashes. Record the revision, build configuration, model, OS, test command, expected result and observed result for each comparison. Match appearance, viewport, keyboard, text scale, motion and connectivity wherever applicable. Leave any missing or failed case visible with its reason.

```sh
python3 scripts/android-parity-report.py --output artifacts/android-parity/report.html
python3 cmux-next-android/scripts/validate-parity-matrix.py --require-green
```

A paired screenshot establishes that both captures exist. Mark the [matrix](../../docs/android-parity/ios-parity-matrix.md) green only after reviewing the visual comparison and testing the corresponding behavior.
