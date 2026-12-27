# Review Android against iOS

Run these commands at the repository root. The report runs offline with JavaScript enabled. Open the generated HTML directly, choose a scene, and use the left and right arrow keys to compare neighboring states. Select a screenshot to enlarge it and select it again to inspect individual pixels.

```sh
python3 -IB cmux-next-android/scripts/test_android_parity_report.py
python3 scripts/android-parity-report.py --output artifacts/android-parity/report.html
```

## Capture layout

| Platform | Capture root | Override |
| --- | --- | --- |
| iOS | `artifacts/ios-parity/evidence` | `--ios PATH` |
| Android | `artifacts/android-parity` | `--android PATH` |

Under **each** root, use the same basename for matching shots in `screens/` and recordings in `videos/`. One comparison could include these files.

```text
screens/workspaces-dark.png
screens/workspaces-light.png
screens/workspaces-light-wide.png
videos/workspaces-light-wide.mp4
```

Use PNG screenshots and MP4 recordings with H.264 for broad browser support. The generator also accepts MOV and M4V files. It checks image chunks and recording containers, but a reviewer must check that each clip plays and each capture shows the named view. Remove unusable media from the capture folders. Use sanitized demo accounts. By default the HTML includes the original bytes of every recognized capture in both folders, plus the review notes. Do not include credentials, private conversations, or personal data.

The [scene list](../../cmux-next-android/parity/scenes.json) contains debug launch routes. The report expects both appearances per route, includes additional captures as found, and tracks the opposite appearance for every captured variant. Name a variant consistently on both platforms, for example `terminal-dark-compact-keyboard`. Exact stems pair files. A missing file stays missing. Reused bytes raise a warning and are embedded once.

## Large offline reports

For a full capture run, use the optional lossless encoder and include the tested APK digest.

```sh
python3 -IB scripts/android-parity-report.py --compact \
  --cache artifacts/android-parity/webp-cache \
  --apk cmux-next-android/app/build/outputs/apk/debug/app-debug.apk \
  --output artifacts/android-parity/report.html
```

`--compact` uses `cwebp` or ImageMagick to store a full-resolution lossless WebP copy if it saves space. Recordings stay in their original format. An optional private `--cache` reuses conversions for identical input bytes. Keep the original PNG files for review checks. Expand a filename in the report to see the original SHA-256 and, when applicable, the embedded copy’s SHA-256. The source panel lists digests for the requirements matrix, route list, optional review JSON, and tested APK.

The viewer groups scene names into pages of 48, decodes only the selected pair, and releases its media on navigation. All capture bytes stay embedded in the file in bounded chunks. A large file still requires disk space and memory for its encoded contents. The template and cache are unnecessary when viewing the finished file.

## Disclose build results and limitations

Use `--verification artifacts/android-parity/verification.json` to show an expandable summary above the gallery. Supply a local JSON array in the desired display order. Each entry requires a nonempty `title`, a nonempty `detail` and a `status` of `pass`, `fail` or `pending`.

```json
[
  {"title": "iOS fleet build", "detail": "Replace with the tested source revision and build result.", "status": "pending"},
  {"title": "Android emulator", "detail": "Replace with the APK revision, device and checks run.", "status": "pending"},
  {"title": "Coverage gaps", "detail": "List missing comparisons and any limits on the evidence.", "status": "pending"}
]
```

Replace the template entries with observed results before generating a report. Distinguish captures from earlier builds, demo data and live sessions. Record failed checks and untested states explicitly. All text stays offline and appears as plain text. The report includes the JSON file’s SHA-256. These entries leave scene verification and matrix status unchanged. Omit the flag or use an empty array to hide the summary.

## Record an assessment

The generator reads an optional `review.json` from the Android capture root, or the file given by `--input PATH`. Use `--branch NAME` and `--build LABEL` to override those metadata fields. Record additional expected variants in the JSON before capturing so omitted passes stay visible. The `*` value applies a variant to every scene. Use `expected` for individual filenames without extensions.

```json
{
  "meta": {"ios": "Simulator model and build", "android": "Emulator model and build"},
  "variants": {"large-text": ["settings", "workspaces"], "wide": "*"},
  "expected": ["chief-dark-keyboard"],
  "flagged": {"<sha256>": "The requested screen never opened."},
  "evidence": {
    "chief-dark": {
      "contracts": ["CH-02"],
      "notes": "Describe what appeared and how the interaction was checked."
    }
  }
}
```

- **Paired** means corresponding files exist. Page names and matching pixels cannot establish behavior.
- **Verified** requires `status` set to `pass`, `notes`, a `test` string describing the successful behavior test, and a `hashes` object matching all captures for that state. Use full SHA-256 digests under `ios.image`, `android.image`, `ios.video`, and `android.video` for the files present. Provide screenshots for both platforms. Include both recordings when checking interactions or gestures. Mark a known mismatch with `status` set to `fail`.
- **Review capture** flags repeated bytes or a digest listed under `flagged`. Replacing a file invalidates its old review. A capture path can also be assigned explicitly using `ios.image`, `ios.video`, `android.image`, or `android.video` nested beneath the scene as platform objects. Use relative paths within the directory containing the JSON. The report rejects remote URLs, parent paths and links outside the capture directory.
- **Parity matrix** displays the [source inventory](ios-parity-matrix.md) including gestures. Links group related scenes for inspection. They never promote the matrix status. Use `python3 cmux-next-android/scripts/validate-parity-matrix.py --require-green` to check completion.

### Review interactions in longer recordings

For a recording that covers several interactions, give each comparison its own start and end times in seconds. Use the same recording basename on both platforms, such as `videos/tour-dark-wide.mp4`. The theme and optional device variant must match the comparison. A recording with a different basename is referenced through its `recording.key`. Put the following entry under `evidence`.

```json
{
  "workspaces-dark-wide": {
    "interaction": true,
    "contracts": ["GE-08"],
    "recording": {"key": "tour-dark-wide", "ios": [1, 3.4], "android": [1.2, 4.1]}
  }
}
```

The generator uses `ffprobe` to check the intervals against each video track. It embeds each recording once. A single platform interval can appear while review is underway. A passing interaction requires both platforms, both screenshots and the SHA-256 digests of all four original files. Choose **View recording** to see each clip start at its assigned time. **Replay both intervals** starts the two players together. Native player controls remain available to inspect the full recording.

Batch captures produce a JSON file next to each MP4. Supply these timelines to show the individual scenes from each batch. For example, run the following after a recorded Android capture.

```sh
python3 -IB scripts/android-parity-report.py --compact \
  --cache artifacts/android-parity/webp-cache \
  --timeline artifacts/android-parity/videos/*.json \
  --output artifacts/android-parity/report.html
```

The report checks each timeline’s frame and video hashes. An uncut recording with the scene’s own filename on one platform can play beside a batch interval on the other. When both platforms use batches, name the batches identically. To verify an interaction, copy the reviewed intervals into the corresponding `review.json` entry before setting its status to `pass`. A timeline cannot grant a pass or change an approved range.

The template [report.html](report.html) contains only the viewer. Keep generated files under `artifacts/`.
