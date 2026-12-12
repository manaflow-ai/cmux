# nightly-next watchdog and the gate record

`.github/workflows/nightly-next-watchdog.yml` runs every hour (and on dispatch).

## Why

- From 2026-11-27 to 2026-12-04 the cmux NEXT nightly was blocked for 102 of 168 hours. A failed run reports its own
  cause on the nightly-next-failure incident (report-nightly-failure.cjs), but nothing spoke when the nightly was stale
  with no failed run: the tick found no buildable commit, or nothing asked for a build.
- The staleness watchdog (`scripts/ci/nightly_status.py notify`) ran only when an agent ran it.
- A new publish gate must land advisory and block only after 10 green real nightly-next runs
  (`.github/nightly-publish-gates.json`, `tests/test_nightly_publish_gates.py`). Nobody counted those runs, and a
  repository variable (a gate's `switch`) could turn a gate blocking with no record and no pull request. On
  2026-12-03 the macOS matrix gate blocked every nightly for 7 h a day after it was added.

## What it does

1. `nightly_status.py notify --send github --stale-hours 3`: when the published build is more than 3 h older than the
   feat-cmux-next tip, it names the cause (the first failed job and step and its class, or `stalled` when no run failed
   and none runs) once on the open nightly-next-failure incident, or opens it. The marker is the one
   report-nightly-failure.cjs writes (`<!-- nightly-cause: KEY -->`), so a cause is said once. The next publication
   closes the incident.
2. `nightly_gate_record.py report --notify`: for each advisory gate, its unbroken streak of green real runs, newest
   first (a gate's `record.job` is its verdict job; else its own step), in the job summary. When a gate's switch
   variable is on before its record holds, it says so once on the incident.

`nightly_gate_record.py write` puts the streaks into `green_runs` for the pull request that turns a gate blocking.

A schedule runs main's copy of the workflow (prepush-gate "Scheduled workflows match main's"); the scripts come from
feat-cmux-next's tip.
