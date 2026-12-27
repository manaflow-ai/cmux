# Android parity checks

The [matrix](../../docs/android-parity/ios-parity-matrix.md) tracks the iOS source, required behavior and Android status of each contract. Its FlowSuite table maps each iOS flow to a contract and related Android tests or `Missing`. A linked test can cover part of a flow. Check the full flow against the iOS behavior before marking the contract green.

## Check the inventory

Run the portable checks from the repository root. They use the Python standard library.

```sh
python3 -IB cmux-next-android/scripts/test_validate_parity_matrix.py
python3 -IB cmux-next-android/scripts/test_android_parity_report.py
python3 -IB cmux-next-android/scripts/validate-parity-matrix.py
```

Keep every literal demo screen opened by instrumentation tests in [scenes.json](scenes.json). The capture plan covers both appearances and all six standard display settings.

The validator checks Markdown tables, contract IDs and source paths, required dimensions, status values, the iOS FlowSuite manifest and Kotlin JUnit method references. The default check permits unfinished rows. Add `--json` to list flow IDs with missing tests and read the overall `green` result.

Use `--results` to summarize execution while contracts are still in progress. With `--json`, `junit.unconfirmedTestsByFlow` lists linked methods that lack a clean pass, including absent, failed and skipped tests. `missingTests` separately lists flows with no linked method. Use XML from the build under review. The validator cannot determine build identity from JUnit XML alone.

```sh
python3 -IB cmux-next-android/scripts/validate-parity-matrix.py \
    --results cmux-next-android/app/build/test-results \
    --results cmux-next-android/app/build/outputs/androidTest-results
```

## Verify a contract

1. Run the corresponding Android JVM and instrumented tests. Keep their Gradle JUnit XML under `cmux-next-android/app/build/test-results` and `cmux-next-android/app/build/outputs/androidTest-results`, or pass each directory with `--results`. A skipped or failed occurrence disqualifies that test across the submitted results.
2. Record both platforms with sanitized demo data using the [capture and review guide](../../docs/android-parity/README.md). The default roots are `artifacts/ios-parity/evidence` and `artifacts/android-parity`. In `review.json`, include explicit `contracts` such as `["FE-03"]`. Use space-separated Kotlin `Class#method` names for `test`, for example `FeedTimelineUiTest#newPillKeepsReaderInPlaceAndJumpsToLatest`. Include review notes, matching hashes for the files under review and a passing assessment.
3. Pair screenshots of every state. Set `interaction` to `true` for comparisons of an action or transition and provide paired recordings. Gesture contracts and WS-09, WS-10, TE-06, FE-03, BR-02 and SH-02 always require recordings. Each green contract needs reviewed dark and light comparisons on both platforms and passing tests for every linked flow. Unexplained duplicate or flagged captures fail review. The validator checks evidence consistency. A reviewer still needs to check the actual behavior, timing, appearance and accessibility.
4. Use the strict check before claiming full parity. It also requires all [scenes](scenes.json) in both appearances at the default, compact, wide, landscape, large text and reduced motion settings. Add other required combinations to `expected` or `variants` in the review file so omitted captures fail the check.

```sh
python3 -IB cmux-next-android/scripts/validate-parity-matrix.py --require-green --json \
    --ios artifacts/ios-parity/evidence --android artifacts/android-parity \
    --review artifacts/android-parity/review.json \
    --results cmux-next-android/app/build/test-results \
    --results cmux-next-android/app/build/outputs/androidTest-results
```

A recording can cover several comparisons. Name both files with the same stem ending in the appearance and optional variant, such as `tour-dark-wide.mp4`. Reference the stem and the start and end times in seconds for each platform in each reviewed entry. Keep the matching full-file hashes under `ios.video` and `android.video` in its `hashes` object.

```json
{
  "interaction": true,
  "recording": {"key": "tour-dark-wide", "ios": [2.1, 3.5], "android": [2.4, 4.1]}
}
```

All path flags are optional. The report generator calls the review file `--input`. The validator calls it `--review`. Both use `review.json` in the Android capture root by default.

## Capture menus and gestures

The [interaction plan](../scripts/interaction-scenes.json) runs 78 additional actions on
the demo routes. It covers the workspace drawer and grid menus, a workspace swipe,
chat and Feed actions, search and a draft with the keyboard visible. Run this from the
repository root after installing the matching debug app and instrumentation APKs.

```sh
python3 -IB cmux-next-android/scripts/capture-scenes.py --serial emulator-5554 \
    --interactions cmux-next-android/scripts/interaction-scenes.json --themes dark light --record --keep-going
```

Use the dedicated emulator's serial. The capture test resets demo settings before
each scene and restores them after the run. Keep each build's output separate.
With `--record`, each action gets its own screen recording, endpoint image and
JSON file with timing and SHA-256 checksums. Pass the JSON files to the report
generator with `--timeline`. Only pair recordings after checking that the iOS
reference covers the same action. Omit `--record` for endpoint images alone.

Append `--variants default compact wide landscape large-text reduced-motion`
for all display settings. Use `--resume` only with the same installed APKs and
plan. A recording is retried if its timeline, checksums or media are missing
or invalid. Each batch restores the dedicated emulator's original settings.
