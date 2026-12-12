# UI performance checks

`disclosure_revisit.py` is the repeatable gate for agent chat split and
disclosure recordings. Give it a JSON array (or an object with a `samples`
array) containing `surface`, `first_content_ms`, `settle_ms`, `blank_frames`,
`frame_count`, and optionally `dropped_frames`:

```sh
python3 scripts/perf/disclosure_revisit.py disclosure.json
python3 scripts/perf/disclosure_revisit.py disclosure-duress.json --duress
```

The command prints a `disclosure-revisit/v1` report and exits non-zero when
content takes over 50 ms to appear, motion takes over 120 ms to settle, any
blank frames occur, or dropped frames exceed 10%.
