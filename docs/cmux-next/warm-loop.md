# Warm slots: a lane's change running in under a minute

Leo (2026-12-07): "how are your iteration loops with the debug build? theoretically that can be
incrementally built on that single mac right? then you just get like <1min feedback loops?"

Then: "can we have that set up even more potentially on more macs/have that capability fast and
accessible and obvious and dev build requests can often just be like that?" and "how much buld reuse
could we have like / what if you could have an in-progress build feed another? what if you could just
keep a partial-build as a thing to buld on?"

Then (2026-12-08): "theoretically we should be able to just supply existing dev builds and have those dev
builds every now and then keep up to date and/or be manually refreshable to latest-ish and just hand those out
and be iterated on across the fleet", and "we'll want to use that dev build to keep trying out changes".

A fleet dev build (`cmux-ci build`, artifact, side instance) takes about 30 minutes per change. A warm
slot keeps one checkout, its DerivedData, its cargo target and a running side instance of its build on
a fleet Mac, so a change is a patch, a daemon swap or an incremental build of what changed.

```sh
scripts/cmux-next/loop setup HOST [--branch B] [--slot a] [--cores 6]   # once per slot; idempotent
scripts/cmux-next/loop push                    # HEAD + uncommitted and untracked files
scripts/cmux-next/loop push lane/foo           # that branch's tip (local ref, else origin's)
scripts/cmux-next/loop status --json           # every slot plus host CPU/load ratio, RAM and disk capacity
scripts/cmux-next/loop pick --branch B --json  # the slot push would take
scripts/cmux-next/loop health [--slot HOST/a]
scripts/cmux-next/loop lease --branch B --holder LANE --ttl 3600 --json   # a dev build of B, yours until released
scripts/cmux-next/loop push --host H --slot a --lease ID                  # iterate on it (uncommitted included)
scripts/cmux-next/loop renew --lease ID [--ttl S] / release --lease ID
scripts/cmux-next/loop refresh [--host H] [--slot a] [--exact-tip]        # an unleased slot to latest-ish now
scripts/cmux-next/loop shot --host H --slot a --out shot.png              # its window, here
```

## What a push does

`push` sends the commit with `git push` over ssh into the slot's checkout (only the new objects), checks
it out at the slot's fixed seat, and takes the cheapest rung that covers the difference from the
running build:

| Rung | When | What runs |
|---|---|---|
| `swift-live` | only edits to existing Swift files of `CmuxNext*` modules | `scripts/live-code/patch.py` against the slot's live code build; the app repoints the functions ([live-code.md](live-code.md)) |
| `rust-swap` | only `cmux-tui/` Rust | incremental cargo build, then `rust-live.py`'s `Swapper` hands the side instance's daemon to it, terminals kept |
| `web-live` | only `webviews/src/` edits (added or modified) | the slot's webviews dev server (`web-overlay.sh server --local --worktree SLOT --port 43xx`, pointed at the side instance through its own `web-dev.json`) serves the new tree; React Fast Refresh shows it in every open page, no build, no relaunch |
| `rebuild` | anything else, or a patch the app refuses | incremental live code build (`scripts/live-code/build.sh`), side instance remade from it and relaunched (same name and bundle id: its data is kept) |
| `none` | docs, tests, CI | nothing |

It prints seconds per phase and the side instance's health (`side-instance.sh cli NAME -- ping`).
`--json` prints one object:

```json
{"slot": "a", "host": "cmux35", "sha": "...", "rung": "swift-live", "ok": true,
 "phases": {"pick": 0.0, "send": 1.2, "checkout": 0.4, "patch": 6.1, "health": 0.3},
 "total_s": 9.4, "cas": null, "health": {"ok": true, "detail": "PONG", "seconds": 0.3},
 "capacity": {"cpu": {"load": [2.0, 1.8, 1.6], "cores": 8, "load_ratio": 0.25,
   "start_below_ratio": 0.5, "startable": true},
   "ram": {"total_gb": 32.0, "available_gb": 18.4}},
 "disk": {"free_gb": 91.2, "floor_gb": 60, "low": false},
 "edit_to_running_s": 9.4, "edit_to_running_target_s": 300.0,
 "edit_to_running_target_met": true, "receipt_schema": "cmux-next.dev-build/v1",
 "harness": "cmux-next-loop", "owner": "Prism"}
```

The receipt's `edit_to_running_s` is the same completed loop timing already reported as `total_s`. The
`edit_to_running_target_met` flag requires a healthy side instance and a result at or below 300 seconds. A
before/after pair must come from the same `cmux-next-loop` harness and receipt schema. Validate a pair with:

```sh
scripts/cmux-next/loop push --json > before.json
# edit and save the same checkout, then push it through the same loop harness
scripts/cmux-next/loop push --json > after.json
python3 scripts/measure/dev-build-receipt.py --before before.json --after after.json
```

The validator emits the before and after seconds, improvement, target, and `owner: "Prism"`. Its exit status is
nonzero when either receipt is malformed, uses a different harness, is unhealthy, or the after result exceeds the
300-second target.

`capacity.cpu.load_ratio` is the one-minute load divided by the host's logical core count. `startable` uses the
same 0.5 ratio threshold as build admission, so `pick` and a remote build make the same decision. `capacity.ram`
comes from the host's page counters and is `null` when the platform does not expose them. The top-level `load` and
`cores` fields remain for older callers; each flattened slot also carries its host's `capacity` and `disk` values.

Exit 0 when the app answers after the change, 1 otherwise (`error` says why; `fallback` says why a
cheaper rung was not taken).

## Leases: hand out a dev build, iterate on it, give it back

A slot at rest is a running DEV build of latest-ish `feat-cmux-next`. `lease` hands one to a lane:

```sh
scripts/cmux-next/loop lease [--host H] [--slot S] (--branch B | --pr N | --sha X) --holder NAME --ttl SECONDS [--release] --json
```

It takes a free slot (no live lease, set up; exit 4 when none is), records the lease, stops a keep-warm build that
holds the slot (a lease outranks it; incremental state survives), moves the slot to the commit by the cheapest
rung, makes sure the side instance answers, and proves it with a window shot of it. It prints:

```json
{"ok": true, "host": "HOST", "slot": "a", "side": "warm-a", "window": "cmux warm a",
 "lease": {"id": "HOST:a:1f2e3d4c", "holder": "lane-x", "branch": "lane/x", "pr": null, "sha": "...",
           "release": false, "ttl": 3600, "taken_at": 1796780000.0, "expires_at": 1796783600.0},
 "rung": "rebuild", "total_s": 0.0, "first_pixel_s": 0.0, "app_commit": "...", "shows_sha": true,
 "apply": {"...": "push's JSON"}, "health": {"ok": true}, "shot": {"ok": true, "path": "..."},
 "edit": "scripts/cmux-next/loop push --host HOST --slot a --lease HOST:a:1f2e3d4c",
 "view": {"shot": "scripts/cmux-next/loop shot --host HOST --slot a --out /tmp/warm-a.png",
          "screenshot_on_host": "ssh HOST '... side-instance.sh cli warm-a -- computer-use screenshot --out F --window \"cmux warm a\"'",
          "record_on_host": "ssh HOST '... side-instance.sh cli warm-a -- computer-use record --out F.mp4 --seconds 10'",
          "drive": "ssh HOST '... side-instance.sh cli warm-a -- <cmux command>'"},
 "renew": "scripts/cmux-next/loop renew --lease ID", "release": "scripts/cmux-next/loop release --lease ID"}
```

- `first_pixel_s`: from the lease call to the window shot of the side instance at that commit. `app_commit` is the
  running app's `CMUXCommit`; it differs from the lease's sha only when a live rung (`swift-live`, `web-live`,
  `rust-swap`) put the change on top of an older build (`shows_note` says so).
- `edit` is the one command a lane runs after each edit: `push` sends HEAD plus uncommitted and untracked files.
  A push to a leased slot needs its `--lease ID` (or `--holder NAME`); anything else gets exit 5.
- `renew --lease ID [--ttl S]` pushes the expiry out; `release --lease ID` frees the slot, stops its dev server
  and moves it back to latest-ish `feat-cmux-next` in the background (a new lease preempts that build).
- A holder that dies never releases: its TTL lapses and the existing 10-minute keep-warm frees the slot and
  resets it at once. There is no timer per lease, so cost stays flat however many leases there are.
- `status --json` carries `lease` per slot (with `lapsed`), and `state: leased`.
- The lease lives in `lease.json` beside `state.json` under its own lock, so an hour-long build holding the state
  in memory never writes an old lease back.

### RFD 0152: every surface on a leased slot

| Surface | On the slot |
|---|---|
| Swift, Debug | `swift-live` on a `--build live` slot (patch.py into the running app); a Debug slot rebuilds incrementally |
| Rust daemon | `rust-swap`: incremental cargo, `rust-live.py`'s Swapper hands the side instance's daemon over |
| Web | `web-live`: the slot's webviews dev server, React Fast Refresh; started in the background right after a lease's first pixel, so the first web edit does not wait for it |
| Release | `lease --release`: the commit's published Release app beside it, `cmux app try REF --beside` with the slot's CLI (it never builds here; an open PR's head goes into a NIGHTLY copy, as `cmux app try` does) |

## Latest-ish: where a slot at rest sits

`keep-warm` (idle slots, every 10 minutes) and `refresh` move a slot to the newest `feat-cmux-next` commit whose
cmux-tui tree the artifacts workflow published (`pin-cmux-tui.sh resolve-newest-published`, the nightly's rule;
resolved in a no-checkout worktree at the tip so the running app is untouched), with that tree's published daemons:
no cargo. `refresh --exact-tip` takes the tip itself (its daemons built in the slot when unpublished). `refresh`
refuses a leased slot (exit 5). Both build at the slot's normal priority: niced and capped at its cores while the
Mac is busy, never `taskpolicy -b`.

Why: on 2026-12-08 the first slot had not reached the tip all day. A lane's Rust push had left it on
`daemons=local`, which stuck, so every keep-warm built cmux-tui and acpmux from source under `taskpolicy -b` on a
Mac at load 14 to 28: the daemons phase alone took 307 to 2900 s per run, 5 of the last 12 runs failed, the last
by `cargo build ... timed out after 3600 seconds`. Now `local` holds only while the slot's Rust is the lane's
own, and at rest the daemons come from the artifact.

## Slots

A slot is `~/Projects/cmux-warm/slot-NAME` (the checkout) and `~/Library/Caches/cmux-warm/slot-NAME/`
(`state.json`, `history.jsonl`, `dd-live/` DerivedData, `cargo-target/`, `live-build/` with the
`xcodebuild.log` patches compile from, `bin/xcodebuild`, `snapshots/`) on the slot's Mac, owned by the
ssh user, whose GUI login session runs the side instance `warm-NAME`. `state.json` is what `status`
returns: `branch`, `sha` (checked out), `built_sha` (what the app was built from), `patched`, `busy`,
`owner`, `last` (`rung`, `phases`, `total_s`, `ok`), `health`, `cores`, `capacity`, `disk`, `daemons`
(`artifact` or `local`), `cas`.

Which hosts: `--host`, else `LOOP_HOSTS` (comma separated), else `~/.config/cmux-loop/hosts`, else
cmux35. `pick` prefers a free slot, then one already on the branch, then the lowest CPU load ratio.

## Sharing work between slots and builds

- **A fixed seat per slot.** Xcode's build state is keyed by absolute path: a DerivedData clone at another
  path rebuilds everything (cmuxterm-hq `docs/findings/2026-12-05-xcode-path-keyed-state.md`). A slot
  switches branches in place, so its DerivedData stays warm across lanes.
- **One compilation cache per Mac.** Each slot's `bin/xcodebuild` turns the compilation cache on with
  `scripts/ci/fleet-compilation-cache.sh`'s prefix maps (the checkout root and the slot's DerivedData
  root), into `/Users/Shared/cmux-warm/cas` (`LOOP_CAS_ROOT`). A compile job one slot finished replays in
  every other slot's build at once, whatever its seat path: an in-progress build feeds the next.
  `LOOP_CAS=0` turns it off for a slot's builds.
- **A base snapshot.** After a build at a `feat-cmux-next` tip, the seat's DerivedData is cloned (APFS,
  near free) to `snapshots/base-SHA`; a seat whose DerivedData is gone starts from it.
- **No acpmux or cmux-tui from source when an artifact exists.** The daemons come from the cmux-tui
  artifacts workflow's build of the tree (`resolve-acpmux.sh`); only a tree no one published (a lane's own
  Rust) builds them with cargo, incrementally, in the slot.

## Disk bounds

`keep-warm` (every 10 minutes) trims before it builds:

- **Cargo target** over `LOOP_CARGO_CAP_GB` (default 40): incremental sessions go first, then profiles the
  loop does not build (a hand build's `debug` beside the loop's `try`), oldest first; never while a build
  holds the target.
- **CAS** over `LOOP_CAS_CAP_GB` (default 20): dropped whole while no build runs (an llvmcas store is one
  database; removing single files corrupts it) and refilled by the next build.
- **Try-out copies** (`cmux-side/builds/*`, `cmux-side/pr-*`, and `*.app` bundles built by hand into a slot's
  cache) idle over `LOOP_TRY_KEEP_H` hours (default 24) and not running.
- **Base snapshots**: the newest per seat stays.
- **A failed tip** is not retried until the tip moves.
- **Floor**: under `LOOP_DISK_FLOOR_GB` free (default 60) after trimming, keep-warm warns and still builds (it holds a start back only under `LOOP_DISK_STOP_GB`), appends a
  row to `~/Library/Caches/cmux-warm/disk-alarm.jsonl` and logs `DISK ALARM`; `loop status --json` carries
  `disk: {free_gb, floor_gb, low}`.

## Never a whole Mac (RFD 0106)

Builds run under `nice -n 10` (`LOOP_BACKGROUND=1` adds `taskpolicy -b`), xcodebuild with `-jobs` and
cargo with `-j` set to the slot's `--cores` (default 6). The side instance opens `--parked` on the
slot user's own GUI session, never the person's screens.

A Mac under glaeda's host reservation marker (`/Users/Shared/cmux-build-fleet/reservation.json`,
`glaeda-reservation/v1`, written by `glaeda-mini-fleet reserve` or a fleet lease) starts no build no one waits on:
keep-warm and the after-release move to the base skip it, and `prebuild` (or `push --owner prebuild`) exits 7. A
lease and a person's push still build. A marker that cannot be read counts as held, as in the build fleet's reader.
Keep-warm still frees idle or lapsed leases and quits unused apps there.

## Measured

On the first slot's Mac, a 15-core fleet Mac (24 GB) that also runs CI, on 2026-12-08. Its 1-minute load ran
from 13 to 148 during these runs.

**Before: keep-warm on the old rules** (`history.jsonl` and `keep-warm.log`, 12 runs). It built the exact tip,
with daemons from source because `local` stuck, under `taskpolicy -b`:

| | runs | total | daemons phase (cargo) |
|---|---|---|---|
| ok | 7 | 1795 to 3831 s (median 2688 s) | 307 to 1746 s |
| failed | 5 | 296 to 3604 s | 218 to 2900 s; 3 Xcode build-service crashes, 1 acpmux compile error, 1 `cargo build` 3600 s timeout |

A fleet DEV build per change is about 30 minutes (`cmux-ci build`, artifact, side instance). PR push to CI
verdict ran p50 26.2 min and p95 29.5 min that day.

**After: latest-ish** (`refresh`, newest published tree):

| step | seconds |
|---|---|
| resolve the target (`resolve-newest-published` in the no-file worktree) | 15 to 57 |
| daemons (the published artifact, no cargo) | 1.7 |
| first build after the seat sat 22 h behind (load about 100) | 2500 (BUILD SUCCEEDED, then hung in reload.sh's live code relink waiting on its own tag lock; fixed in the reload PR) |
| next incremental build + relaunch, health ok | 291 (build 244, relaunch 45) |

**Cadence.** `feat-cmux-next` took 450 commits in 24 h (about 19 an hour; 117 touched cmux-tui). The newest
published tree trailed the tip by 7 to 27 commits (0 to 1 h). Following the exact tip would mean a cargo build on
most moves and a rebuild every few minutes, so the slot follows the newest published tree instead. keep-warm checks
every 10 minutes while the slot is idle. An incremental rebuild at rest is about 5 minutes, so an idle slot trails
latest-ish by at most about 15 minutes and costs no cargo.

**Lease and edit, the second slot** (2026-12-09 04:05-04:27Z; a 30-core fleet Mac shared with CI runners, 1-minute load
18 to 40; the slot capped at 8 jobs). One harness for every row: a lane checkout on the slot's Mac pushes a lane
commit, then `loop lease --sha`, `loop push --lease` and `loop release` from that checkout; the seconds are the
JSON's own `total_s` and phases.

| step | rung | seconds | what ran |
|---|---|---|---|
| rebuild to the tip plus #77939 (702 files changed since the slot's build) | rebuild | 286 | build 257, relaunch 26, health ok |
| `lease` at a lane commit with one Swift edit, Debug slot | rebuild | 550 | build 500, relaunch 48; the app's `CMUXCommit` is the leased sha (`shows_sha`) |
| one more Swift edit, `push --lease` | rebuild | 111 | build 82, relaunch 23 (a Debug slot has no live code build to patch) |
| one web edit (`webviews/src`), `push --lease` | web-live | 2.8 | the slot's webviews dev server, no build |
| `release` | | 0.2 | the slot then moves back to latest-ish in the background |

Before, an agent's DEV build of a change was a fleet build: #56112's `dev-build-try` run (its `live.jsonl` row,
2026-11-25, outcome `built`, source `fleet-build`) took 39 min from job creation to the bundle
(13:26:28Z to 14:05:40Z), then the fetch and the in-place install. So a lane's first look at its change drops from about 40 min to about 9 min on a cold-ish Debug slot under load, and each further
web edit from a new fleet build to 3 s and each Swift edit to under 2 min.

Not measured yet: Swift edit-to-pixel on the `swift-live` rung (it needs the slot built with `--build live`; the
slot was leased to another lane before that build ran), and the first pixel as a picture: the slot's app (bundle
`com.cmuxterm.app.debug.warm.a.side-warm-a-*`) has no Screen Recording grant on that Mac, and the fleet grant script
refuses an ad hoc signed bundle (no Developer ID requirement to key the grant on). Proof of the pixel is the app's
own health answer and its `CMUXCommit`.

**Two slot-side causes fixed live and here.** keep-warm, `remote` and the web server ran with a PATH that had no
node, so every rebuild on the second slot failed "the webviews app build needs node 22.18 or newer on PATH (found: none)";
the fleet toolchain store's bin now comes first. And one slot Mac that ssh could not reach made `status` and
`lease` raise for the whole pool, so `warm-slot status` read every slot "unreachable" from an agent Mac; that host is now
reported and skipped.
