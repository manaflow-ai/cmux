# shadow-release-publisher (2026-12-05)

RFD 0217 (the simplest CI and release pipeline that could work), part 6: the release publisher as a
merge-event consumer, run first as a shadow.

Per run on nightly-next (one per landing), after nightly-next-one ends or is skipped, the job walks the
newest 40 first-parent commits, computes each one's app-input digest (`scripts/ci/app_input_digest.py`)
and picks the newest commit whose digest has a build manifest
(`nightly-next/builds/app/<digest>/manifest.json`, written by `app_build_manifest.py` after a notarized
publish, cmux#56726 and #64429). It writes:

- `nightly-next/shadow/appcast.xml`: the pick's item. No app reads this prefix.
- `nightly-next/shadow/compare/<run_id>.json` and `nightly-next/shadow/latest.json`: the pick
  (commit, digest, bundle SHA-256) beside the real feed's newest item (build, source commit, digest,
  bundle SHA-256 from that digest's manifest) and `match` (true, false, or null when a side has no
  manifest).

It reads only git and the R2 store (no GitHub API), runs on the Linux pool, has a 5 min bound, is
`continue-on-error`, and its script exits 0 on every error, so it cannot hold or change a publish.
The switch (the real feed written by this consumer) waits until the comparison rows match.
