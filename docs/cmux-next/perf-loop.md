# The perf loop: doctor, patch, compare, under load

`cmux app perf doctor` measures the running app over a window and says what is slow, against a
120 Hz frame (8.33 ms). Around it, `cmux app perf` adds the loop: `compare` two doctor reports,
`ab` a patch (doctor, hot-apply, doctor, compare) and `sim` a heavy session to measure without
anyone using the machine. All of it is Rust in `cmux-tui/crates/cmux-tui/src/cli/app/`
(`perf_doctor.rs`, `perf.rs` and `perf/`).

```sh
cmux --app-socket "$SOCK" app perf sim --profile cosmic-gray --seconds 600 &    # load, in its own workspaces
cmux --app-socket "$SOCK" app perf doctor --seconds 20 --probe --gpu --json > before.json
cmux --app-socket "$SOCK" app perf ab --patch SHA --probe --rollback          # doctor, hot-apply, doctor, compare
cmux app perf compare before.json after.json
```

## `cmux app perf doctor [--seconds N] [--top N] [--log | --log-file F] [--record Ns] [--probe [--probe-samples N]] [--gpu]`

The doctor's frames, input, stalls, layout and per-process sections are described in its own
help (`cmux app perf doctor --help`); its report is `cmux.perf-doctor.v1`. Without `--probe` or
`--gpu` it behaves exactly as before; each adds one section.

`--probe` (section `interactions`) drives the interactive elements there and back on a second
connection, through the same window: next/previous tab, workspace, sidebar toggle, palette open
and close, and one space typed into at most two terminals that a running `cmux app perf sim` on
the same socket made. It never types into anyone's own terminal; with no sim it says so and skips
typing. The doctor's own frames, stalls and layout counters cover the same window, so they show
what the driving cost.

It takes `--probe-samples N` timed samples per action (default 30, at most 500; the flag alone
implies `--probe`), in rounds spread over the window: each round gives two per action (there and
back; two terminals). A first warmup round is timed and left out of the numbers. 30 samples take
16 rounds of about 1.2 s each; when they need longer than `--seconds`, the window runs on until
they are done and the report says so (`extended`, `elapsed_s`).

Each element reports `count`, `failed`, p50, p95 and max against 16.67 ms (input to the next frame
at 60 Hz). A p95 from fewer than 20 samples is the top sample or next to it, so one outlier decides
it: the row says `low_n`. (A live run took 6 samples per action; one sidebar toggle of 31.71 ms
among 2.35 to 2.84 ms made a false `BROKE`.)

`--gpu` (section `host`) samples the host's GPU busy percent once a second through the window
(macOS `ioreg`, IOAccelerator "Device Utilization %", the busiest device) and reports its
average, peak and sample count. GPU busy is host-wide: there's no per-process number without a
tracer. Off macOS the section says unavailable.

## `cmux app perf compare BEFORE.json AFTER.json`

Reads two doctor reports: `cmux app perf doctor --json` output (the bare report or the CLI's
envelope around it) or a `--log` file (its last report line). Each side is labelled with its file
name. A section either side marked unavailable gives no numbers, and the other side's show as
unmeasured.

The rows are the doctor's numbers, keyed by their JSON path: frame interval p50/p95/p99/max and
missed frames, main-thread work p95; key to frame p50/p99/max (only when keys were typed); stalls,
long frames, frames over 8.3 ms and main-thread wakes; each layout counter and pane-count flips;
each probed element's p50, p95 and failures; CPU and memory over all process rows, then per role
(summed, since pids change between runs and roles don't) CPU, memory, wakeups and disk writes; and
the host GPU.

Budgets: frame p95 and main-thread p95 8.33 ms; key to frame p99 and each element's p95 16.67 ms;
stalls, pane-count flips and probe failures 0. With a budget a row's verdict is `FIXED` (over
before, within after), `BROKE`, `within` or `over`. Without one: `better`, `worse` or `same`; a
change under 5% or under 0.01 counts as `same`. A row whose percentile came from fewer than 20
samples on either side gets `low-n (n BEFORE -> AFTER), no verdict` with its trend, never `FIXED` or
`BROKE`, and isn't counted as over budget. `--json` gives `cmux.perf.compare/1`, with `low_n` and
`samples` on each row.

## `cmux app perf ab --patch SHA [--rollback] [--seconds N] [--probe] [--probe-samples N] [--out-dir DIR] [--repo DIR] [--parts P] [--unsigned-daemon] [--allow-partial]`

1. Runs `scripts/cmux-next/hot-apply.py plan SHA`. When the plan puts part of SHA in live and
   leaves the rest out (Swift signatures, resources, a web ABI change), it refuses before
   measuring (`perf.ab_partial`, exit 2) and lists each file or reason it leaves out: the after
   report would credit the whole patch with part of it. `--allow-partial` goes on and A/Bs the
   live part, listing the rest in the notes.
2. Runs the doctor (`--seconds`, default 10, at most 120; `--probe` as above; `--gpu` on macOS)
   and writes `before.json`. If nothing of SHA can go in live, it stops there: it won't compare an
   unchanged app with itself.
3. Runs `hot-apply.py apply SHA --socket SOCK` (with `--parts` when given), then the doctor again
   as `after.json`, and compares.
4. With `--rollback`, runs `hot-apply.py rollback`.

`--unsigned-daemon` is passed to both `plan` and `apply`. A Team-signed NIGHTLY refuses the
ad-hoc-signed published daemon without it. With it the app verifies no connection to the daemon,
so Cloud machines, Cloud starts and every user-origin call fail until rollback; `ab` warns when it
starts and, without `--rollback`, says to pass it.

Everything lands in `--out-dir` (default a new `cmux-perf-ab-<time>` in the temp dir) with `ab.json`
listing each step and whether it worked. `before.json` and `after.json` are doctor reports, so
`cmux app perf compare` reads them again later. Over ssh on macOS, hot-apply can't restart sessions
(`--restart-sessions`); the daemon swap and web bundle still go in, and the summary says so.

## `cmux app perf sim [--profile cosmic-gray|unreasonable] [--scale N] [--seconds N] [--build-seconds N] [--events N] [--shape FILE]`

It needs `--app-socket` or `--socket` and refuses without one: it never picks an app for you.

It builds first, then runs. `--seconds` (default 60) counts from the end of the build, so a slow
build never shortens or stretches the run. The build has its own hard deadline, `--build-seconds`
(default 180, at most 3600): what isn't made by then isn't made, and the run starts with what
is. Its summary gives `build_ms`, `build_cut_short` and `run_ms` apart.

Before it builds it caps its terminals so the host keeps PTYs for everyone else. On macOS it reads
`sysctl kern.tty.ptmx_max` (511 by default, shared by every terminal on the Mac) and counts the
`/dev/ttysNNN` nodes in use; on Linux it reads `/proc/sys/kernel/pty/max` and `nr`. The cap is
that pool less what is in use (when it can't be read, nothing) less 64 of headroom. Workspaces keep
their panes in order until the cap; the rest aren't made, and churn splits stop at it too. It logs
the pool, the cap and how many terminals the shape asked for; the summary has `terminal_cap` and
`terminals_wanted`. Anywhere else there is no cap.

It drives this load:

- New workspaces of split terminals, with extra tabs.
- Busy output loops.
- Fake agent sessions printing scripted agent-like output. No model runs.
- Browser tabs on an animated page it serves from a loopback port.
- A burst of `--events` lines (default: the shape's, 10,000) spread over all its terminals, again
  every `burst_every_s`.
- Layout churn every `churn_interval_ms`: tab and workspace switches, sidebar toggles, splits up to
  `max_panes_per_workspace`, equalize and pane resizes.

Window resizing isn't driven.

On exit or Ctrl-C it closes the workspaces it made, and only those. It restores the sidebar and
the workspace that was shown, and removes its state file (`cmux-perf-sim-<hash>.json` in the temp
dir), which `cmux app perf doctor --probe` reads to find its terminals.

The shape is data. The first of these that exists is used:

1. `--shape FILE`
2. `$CMUX_PERF_SIM_DIR/<profile>.json` (default `~/.local/share/cmux-perf-sim/`), which a mirror
   tool may overwrite from a real session
3. the built-in `perf/profiles.json`

A file is one bare shape, `{"profiles": {name: shape}}`, or a capture of a real session (schema
`cmux-perf-sim-profile/1`, what the mirror exports). Missing fields take defaults.

A capture gives the counts: `workspaces`, `panes_per_workspace` (one entry per workspace),
`busy_terminals`, `streaming_chats` and `browser_pages`. Streaming chats run as fake agent
terminals (no model runs), so the capture's agent chat tabs and `agent_sessions` aren't driven as
chats. The timings, commands, burst and churn come from the built-in profile. A count the profile
sets higher stays.

The built-in `cosmic-gray` is the capture in `perf/captures/cosmic-gray-2026-11-21.json`: 213
workspaces, 217 panes, 40 streaming chats, 16 pages and no busy terminals. `unreasonable` is
that capture times 4 (852 workspaces, 160 fake agents, 64 pages, 32 busy loops), with a
10,000-event burst every 5 s and churn every 120 ms. `--scale N` (1 to 100) multiplies every
count again: workspaces, busy terminals, agents and pages. The burst stays `--events` lines at once.

| Field | Meaning |
| --- | --- |
| `capture`, `scale` | a built-in capture's counts, times `scale` |
| `workspaces`, `panes_per_workspace`, `splits_per_workspace`, `max_panes_per_workspace`, `extra_tabs_per_pane` | layout |
| `busy_terminals`, `busy_sleep_s`, `busy_command` (`{sleep}`) | output loops |
| `agents`, `agent_sleep_s`, `agent_command` (`{name}`, `{sleep}`) | fake agent sessions |
| `browsers` | local page tabs |
| `burst_lines`, `burst_every_s` (0: once), `burst_command` (`{lines}`) | bursts |
| `churn_interval_ms`, `churn` (`tab`, `workspace`, `sidebar`, `split`, `equalize`, `resize`) | churn |

## Tests

`cargo test -p cmux-tui -- cli::app::perf` runs the unit tests in `perf/tests.rs` and
`perf_doctor_tests.rs` (through `cmux-ci test`). They cover percentiles, p50 beside p95, warmup and
low-n, the probe's rounds and summary, `--probe`, `--probe-samples` and `--gpu` parsing and their
report sections and lines, the `ioreg` parser and GPU section, the doctor report read as numbers
(raw, envelope and log line), verdicts (no `FIXED` or `BROKE` at low n), argument parsing, the
built-in shapes, the captured session read as captured, scaling, burst splitting, the sim's build
and run timers, the PTY cap and the `ab` refusal of a partial plan.
