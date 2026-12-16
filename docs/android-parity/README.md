# Android parity proof

`report.html` is a single-file review report for the cmux-next iOS and Android apps. It tracks each screen, state, mode, size and edge-case permutation side by side. With no evidence attached it still renders explicit pending slots, which keeps missing proof visible.

To materialize a captured report, create an evidence JSON and run

```sh
python3 scripts/android-parity-report.py \
  --input /path/to/evidence.json \
  --output /path/to/android-parity-proof.html
```

The input accepts `meta` (`branch`, `build`, `captured`) and an `evidence` map keyed by the permutation ids in the report. Each entry can set `status` to `pass`, `partial`, `pending`, or `fail`, add `notes`, and provide `ios.image`, `ios.video`, `android.image`, and `android.video`. Local files are embedded as data URLs, so the output remains self-contained and works offline.
