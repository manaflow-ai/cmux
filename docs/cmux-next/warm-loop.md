# Warm slots: a lane's change running in under a minute

Leo (2026-12-07): "how are your iteration loops with the debug build? theoretically that can be
incrementally built on that single mac right? then you just get like <1min feedback loops?"

Then: "can we have that set up even more potentially on more macs/have that capability fast and
accessible and obvious and dev build requests can often just be like that?" and "how much buld reuse
could we have like / what if you could have an in-progress build feed another? what if you could just
keep a partial-build as a thing to buld on?"

A fleet dev build (`cmux-ci build`, artifact, side instance) takes about 30 minutes per change. A warm
slot keeps one checkout, its DerivedData, its cargo target and a running side instance of its build on
a fleet Mac, so a change is a patch, a daemon swap or an incremental build of what changed.

```sh
scripts/cmux-next/loop setup HOST [--branch B] [--slot a] [--cores 6]   # once per slot; idempotent
scripts/cmux-next/loop push                    # HEAD + uncommitted and untracked files
scripts/cmux-next/loop push lane/foo           # that branch's tip (local ref, else origin's)
scripts/cmux-next/loop status --json           # every slot: branch, sha, busy, last timing
scripts/cmux-next/loop pick --branch B --json  # the slot push would take
scripts/cmux-next/loop health [--slot HOST/a]
```

## What a push does

`push` sends the commit with `git push` over ssh into the slot's checkout (only the new objects), checks
it out at the slot's fixed seat, and takes the cheapest rung that covers the difference from the
running build:

| Rung | When | What runs |
|---|---|---|
| `swift-live` | only edits to existing Swift files of `CmuxNext*` modules | `scripts/live-code/patch.py` against the slot's live code build; the app repoints the functions ([live-code.md](live-code.md)) |
| `rust-swap` | only `cmux-tui/` Rust | incremental cargo build, then `rust-live.py`'s `Swapper` hands the side instance's daemon to it, terminals kept |
| `rebuild` | anything else, or a patch the app refuses | incremental live code build (`scripts/live-code/build.sh`), side instance remade from it and relaunched (same name and bundle id: its data is kept) |
| `none` | docs, tests, CI | nothing |

It prints seconds per phase and the side instance's health (`side-instance.sh cli NAME -- ping`).
`--json` prints one object:

```json
{"slot": "a", "host": "cmux35", "sha": "...", "rung": "swift-live", "ok": true,
 "phases": {"pick": 0.0, "send": 1.2, "checkout": 0.4, "patch": 6.1, "health": 0.3},
 "total_s": 9.4, "cas": null, "health": {"ok": true, "detail": "PONG", "seconds": 0.3}}
```

Exit 0 when the app answers after the change, 1 otherwise (`error` says why; `fallback` says why a
cheaper rung was not taken).

## Slots

A slot is `~/Projects/cmux-warm/slot-NAME` (the checkout) and `~/Library/Caches/cmux-warm/slot-NAME/`
(`state.json`, `history.jsonl`, `dd-live/` DerivedData, `cargo-target/`, `live-build/` with the
`xcodebuild.log` patches compile from, `bin/xcodebuild`, `snapshots/`) on the slot's Mac, owned by the
ssh user, whose GUI login session runs the side instance `warm-NAME`. `state.json` is what `status`
returns: `branch`, `sha` (checked out), `built_sha` (what the app was built from), `patched`, `busy`,
`owner`, `last` (`rung`, `phases`, `total_s`, `ok`), `health`, `cores`, `daemons` (`artifact` or
`local`), `cas`.

Which hosts: `--host`, else `LOOP_HOSTS` (comma separated), else `~/.config/cmux-loop/hosts`, else
cmux35. `pick` prefers a free slot, then one already on the branch, then the least loaded Mac.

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
- **Floor**: under `LOOP_DISK_FLOOR_GB` free (default 60) after trimming, keep-warm builds nothing, appends a
  row to `~/Library/Caches/cmux-warm/disk-alarm.jsonl` and logs `DISK ALARM`; `loop status --json` carries
  `disk: {free_gb, floor_gb, low}`.

## Never a whole Mac (RFD 0106)

Builds run under `nice -n 10` (`LOOP_BACKGROUND=1` adds `taskpolicy -b`), xcodebuild with `-jobs` and
cargo with `-j` set to the slot's `--cores` (default 6). The side instance opens `--parked` on the
slot user's own GUI session, never the person's screens.

## Measured

Pending: filled in by the PR that ships this, from cmux35 (15 cores, 24 GB).
