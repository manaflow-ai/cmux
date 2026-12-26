# ios-live: the always-on iOS simulator

iPhone simulators run cmux NEXT's iOS app (`cmux-next-ios/`) at all times: several slots on each
reserved ios pool Mac, plus the one person-mirroring iPhone on air-blue. Any agent takes a free slot,
drives it, and puts its own change into it in seconds, without a fleet step, a fresh simulator or a
new sign-in.

```bash
scripts/ios-live/ios-live lease take          # any free slot; prints HOST/SLOT (20 min; `lease beat` extends)
scripts/ios-live/ios-live shot                # screenshot of your slot -> ./ios-live.png
scripts/ios-live/ios-live swift               # your Swift edits, live, no rebuild or relaunch (~2 s)
scripts/ios-live/ios-live swap                # anything else: warm rebuild + reinstall + relaunch
scripts/ios-live/ios-live test test only=SUITE ui=UISUITE video   # a proof run on your slot's Mac, no fleet queue
scripts/ios-live/ios-live test --runtime 23F77 test ...   # the same on iOS 26.5 (a runtime build the host has)
scripts/ios-live/ios-live lease release
```

## Pairs: a Mac and an iPhone, already paired and signed in

Leo, 2026-12-01: "why dont we just have and expect an always on simulator to code up against?"; "this shouldnt be
so cumberome". A pair is a cmux NEXT Mac app and an iPhone simulator on one fleet Mac, in one GUI user, paired to
each other and signed in to the staging agent account. It is up before you ask. One command, no setup:

```bash
scripts/ios-live/ios-live pair                 # take a pair (yours again, else a free one) -> ios-live-pair/phone.png, mac.png
scripts/ios-live/ios-live pair swap            # your change into the phone app, warm, still paired
scripts/ios-live/ios-live pair up              # your change into both apps (incremental), then they pair again
scripts/ios-live/ios-live pair tap X Y | tap --label TEXT | tap --id ID   # HID to the phone: no window, no focus
scripts/ios-live/ios-live pair swipe X1 Y1 X2 Y2 [SECONDS [COUNT [PAUSE]]]   # a drag in points, COUNT times PAUSE s apart
scripts/ios-live/ios-live pair type TEXT | tree | video [SECONDS]
scripts/ios-live/ios-live pair termlog [SECONDS]   # the phone app's terminal log lines (attach, replay, resize, older rows)
scripts/ios-live/ios-live pair relaunch            # the phone app launched again (every terminal's first open, with no new build)
scripts/ios-live/ios-live pair list            # every pair: up, base, holder, reservation
scripts/ios-live/ios-live pair release         # free it; it goes back to the tip on its own
```

- Leases are 15 min (`pair beat` extends). With every pair held, `pair` waits its turn (10 s retries, up to
  `IOS_LIVE_PAIR_WAIT`, 900 s), so no agent overtakes another for long.
- `IOS_LIVE_PAIRS` (`HOST/N,...`) lists the pairs in the order a take tries them.
- A reserved pair (`pair reserve HOST/N NAME [IDLE_H]`) is taken only by NAME and NAME's agents (`NAME/...` owners)
  until NAME has left it idle `IDLE_H` hours (default 4). After that it is shared, and NAME's next take wins once the
  lease that is on it ends.
- On the host, pair N is `~/ios-live/pairs/N`: a slot's layout plus the tagged DEBUG Mac app (`mac-dd/`, tag
  `livepair-HOST-N`) and the same tag's phone app, so the Mac's dev auto-approve pairs the phone with no person. A
  launchd agent (`com.cmux.ios-live.pair-N`, KeepAlive) runs `scripts/ci/cmux_next_pair_e2e.py --hold`. That
  launches the Mac app signed in and pairs the phone. Then it writes `pair.json` and holds. When the Mac app exits,
  the hold ends, launchd starts a new one, and the apps pair again. A crash or a reboot heals itself, and the
  supervisor keeps the phone's app running in between. NOW pages when a pair is down for more than 5 min
  (leo-workspace `tools/now_ios_pairs_source.py`, `machines/ios-live-pairs.json`).
- Every slot's and pair's phone is an iPhone 17 Pro on the newest iOS runtime that has one (host.sh `device_pick`;
  with none, the newest runtime's last one-screen iPhone, said in the log). An agent slot's build (`up`, `swap`) and
  `pair up` (also the keeper's rebuild at the tip) make a phone of another model or runtime again, and delete the set's
  devices whose runtime is gone. `pair up` does it after the Mac build, as the hold restarts and pairs the new phone,
  so the running pair keeps its phone through the build. `pair swap`, `shot`, `tap` and
  `tree` take the phone as it is. A person's phone and the host's default device are never made again.
- `tap`, `type` and `tree` drive the phone in its own device set through AXe with `devset.dylib` inserted (host.sh
  `axe_set`; plain AXe reads only the default set and found no slot's or pair's phone). The host builds it at the first
  use, or at `pair setup` and every `pair up`, under `~/ios-live/tools/axe-devset-VERSION-KEY/`. Taps are HID events
  to the simulator: no Simulator window, no focus taken on the host.
- `pair setup` and every `pair up` set `"pressure_sim_runtimes": false` in the host's `~/.config/glaeda/disk-policy.json`
  (host.sh `keep_pair_runtimes`). glaeda-disk's pressure pass deletes the runtimes no booted simulator uses on a host
  no CI simulator job reaches, and it reads only the default device set, so it deleted the runtime under running pairs.
- Setting up a pair is one command from a Mac with `gh`: `ios-live pair setup HOST/N`. It signs the host in (below)
  if it isn't yet, builds both apps at the tip and starts the agent. The first Mac build is cold, about 20 to 40 min
  on a fleet M4 Pro.

## Sign-in with no password on the host

`ios-live signin HOST` gives HOST the staging agent account's session. The host makes an RSA key. Then
`cloud-chat-proof.yml`'s `signin` job, the only place the account's password lives, signs in, makes a new session
and seals it to that key. Only the host can open it (`~/ios-live/signin/agent.json`, 0600). From then on:

- every slot's phone launches signed in, unless its `launch.env` names another stack;
- `ios-live test pair-e2e` runs the real-link pair-e2e on your slot, signed in, with no fleet queue and no
  `cmux-ci run --sign-in agent`.

## test: proof runs with no fleet queue

`ios-live test [--ref SHA] MODE ARG...` runs `scripts/ci/cmux-next-ios-sim.sh MODE ARG...` (MODE `test`, `shots` or
`build`, with the step's own arguments) on the Mac of the slot you hold, in the slot's own test tree
(`test-src/`, never the running app's checkout) with a DerivedData that stays warm between runs (`test-dd/`). The
ref is `--ref`, else HEAD when it is pushed and clean, else the merge base plus your change as a patch. The run is
detached on the host (one at a time per slot) and the client polls it, extends your lease while it runs, prints its
SUMMARY.md and copies `evidence.zip` to `./artifacts/ios-live-test/ID/`. `cmux ios verify` runs its `test` shards
this way by default (`--via auto`) and uses the fleet queue only when no slot is free. `lease drop` frees a slot
whose app you never touched, without the rebuild at the base that `lease release` does.

The run is on an iPhone 17 Pro, on the newest runtime that has one (iOS 27.2), unless you pass `device=NAME`
(`device=iPhone,16e`) or a scene that picks its own (`appstore=iphone-6.9`). `ios-live test` prints the device
first (`ios-live: device iPhone 17 Pro, iOS 27.2 (24B8117) (the default; device=NAME for another)`).

`--runtime BUILD` runs it on that iOS runtime build instead (`xcrun simctl list runtimes`; 23F77 is iOS 26.5):

```bash
scripts/ios-live/ios-live test --runtime 23F77 test only=SUITE ui=UISUITE video
# ios-live: device iPhone 17 Pro, iOS 26.5 (23F77) (the default; device=NAME for another) (runtime 23F77, as asked)
```

The client sends it as `CMUX_CI_IOS_SIM_RUNTIME`, which `cmux-next-ios-sim.sh` (`scripts/ci/ios_sim_runtime.py`)
takes as the only runtime the step may boot; the step's SUMMARY.md says it (`- simulator: iPhone-17-Pro on
iOS-26-5`). A host that lacks the build starts no run and says which runtimes it has (`ios-live: no test run here:
iOS runtime 23F77 is not on this host; it has iOS 27.2 (24B8117)`): take a slot on a host that has it. Before, the
client sent no runtime, and host.sh called with `CMUX_CI_IOS_SIM_RUNTIME=23F77` booted iOS 26.5 while its device
line said iOS 27.2 (2026-12-06). With no device
named, cmux-next-ios-sim.sh took the newest runtime's first iPhone, which on cmux10s-mac-mini was the two-display
iPhone Duo (its iOS 27.2 iPhone19,4 runtime lists only that, 2026-12-04).

A run that exits 0 passes only with its proof in SUMMARY.md: the step's header and its build line, test results from an
xcresult with at least one test run (`test`), and the screens line (`shots`). Without it the run exits 1 and its
SUMMARY.md says why (`- ios-live: exit 1, no proof of a run: 0 tests executed`). On cmux10s-mac-mini, 2026-12-04, a
ref whose sim script sourced a file the commit lacked exited 0 in 1-3 s (bash 3.2 exits 0 on a failed `source` under
an EXIT trap), and `ios-live test` reported a pass with no build and no test.

## Warm slots

The supervisor (below) runs on every slot host from the first `lease take` there, and keeps the first
`IOS_LIVE_WARM_SLOTS` (default 1; 2 on a preview host; never more than 2) slots built at the tip of `feat-cmux-next`: a free slot that is not up, or whose
base is behind the tip, is leased to `ios-live-warm`, rebuilt with `up` at nice 10, and its test tree is built once;
one warm build per host, at most one start per `IOS_LIVE_WARM_EVERY` seconds (1800, and never less: see "Disk cap"). `lease take` hands out a free
built slot on any host before a cold one (a cold slot is an FFI and app build: over 15 min on a loaded host,
2026-11-29). `IOS_LIVE_SUPERVISE=0` keeps both off. The keeper starts no build on a host under its Data floor (below),
and its builds take build slots like any other (below).

When nothing the build reads changed between the slot's last warm build and the new tip (the app, its local packages, the
FFI's recorded input paths, the scripts that build them), the keeper builds nothing: the last app is stored and installed
as the tip's, and the slot is at the tip in seconds. A slot whose last test build failed is always built.

## App cache: one build per commit per host

A plain `up` at a commit (no patch, not a pair) installs the app from `~/ios-live/app-cache/SHA.XCODEBUILD` when an
earlier `up` on the host built that commit with the same Xcode: the `.app` is cloned (`cp -c`) into the slot and
installed, with no FFI or Xcode build (`state.json` `app_cache` "hit", `build_ms` 0). On a miss the first `up` takes
the commit's lock, builds, and stores the app; an `up` of the same commit that waits on the lock then installs from
it. `IOS_LIVE_APP_CACHE`: `1` (default) read and store, `publish` always build and store (the warm keeper), `only`
install from the cache or fail, `0` off. The newest `IOS_LIVE_APP_CACHE_KEEP` (6) commits are kept.

The supervisor's fill (supervisor_version 8) then brings every free slot whose base is not the tip up from the
cache, one slot at a time, while the Data volume has `IOS_LIVE_FILL_GIB` (3) free above its floor; a slot whose fill
failed is skipped for 10 minutes. `lease take` hands out a slot already at the tip (`dd_base` = base) first. `fill=0`
in `host.own.conf` turns it off.

`~/ios-live/host.own.conf` holds what the host itself sets: `build_slots=N`, `cold_slot_gib=N` (the measured size of
a slot; the disk cap's room is `(free - floor) / cold_slot_gib`) and `fill=0`. No slot take rewrites it (`host.conf`
is the client's, rewritten by every take). The environment still wins over both.

## Build slots and the FFI cache

A host runs at most `IOS_LIVE_BUILD_SLOTS` builds at once (default a quarter of its cores, at least 1: 3 on a 14-core
M4 Pro), across all its slots, person slots and pairs. A build is the FFI build, the app build of `up`, `swap`,
`pair up` and `phone build`, a pair's Mac app, and a test run's compiles: `xcodebuild build`, `build-for-testing` and
`test`, and `cargo build`, `run` and `test`, through shims first on the run's PATH. Each holds one flock of
`~/ios-live/logs/build.N.lock` while it runs; `test-without-building` and the simulator runs take none. A build that
finds every slot held prints one line (`ios-live: waiting for a build slot: HOST runs at most 3 builds at once
(IOS_LIVE_BUILD_SLOTS); ...`) and waits; `ios-live test` says it once, and the wait counts in the run's "waited" time
(`timing.json` `wait_s`, with `build_wait_s` beside it). `up` and `swap` record theirs in `state.json` `build_wait_ms`.
aws-m4pro-1 (14 cores, 6 slots), 2026-12-04: six cold builds at once held its load average at 600-1000. Set
`IOS_LIVE_BUILD_SLOTS` in your environment to send another count with your commands.

A build under a slot is supervised: one whose logs are all quiet for 20 minutes is stopped with a named line
(`ios-live: STOPPED the Mac app build: LOG quiet for 1201 s (silence watchdog, IOS_LIVE_SILENCE_S=1200)`, exit 124),
after an xcodebuild sat 18.7 h (2026-12-12). A build is alive while any of its logs grows: the leg's own log, and
every log that one names (`reload.sh` sends its xcodebuild to its own log and tells its caller `log: PATH`). Watching
the caller's log alone stopped a pair's Mac app build 2 s before it ended, and the retry cleared `mac-dd` and built
from nothing (aws-m4pro-8 pair 1, 2026-12-13: three pair builds lost). A Mac app build stopped after its
`Build complete` line, with its app on disk, is kept. `IOS_LIVE_SILENCE_S` is read on the host only: `ios-live` does
not send it, since a longer limit is not the answer to a stop; read which log went quiet instead.

Every FFI restore and build (`up`, `swap`, `pair up`, a test run) uses a `CMUX_CI_CACHE_DIR` (scripts/ci/ios_ffi_cache.py)
when the caller names none: the host's fleet worker's cmux-ci cache when it exists and the slot's user may write it
(`IOS_LIVE_FLEET_CACHE_DIRS`, default `/Volumes/ephemeral0/cmux-ci/fleet-worker/cache/cmux-ci` on an AWS host and
`/Users/Shared/cmux-build-fleet/cache/cmux-ci` on a mini), else `~/ios-live/cache`, shared by the host's slots. A local
miss reads the fleet's component store and the R2 seed, and waits for a fleet step that is building that key; a slot
never uploads or claims a key (that needs a step's `CI_JOB_DIR` and job id). A build that still misses runs in the
cache's warm cargo targets, so a checkout's own `cmux-next-ios/rust/target` (about 9 GiB in each of `src` and
`test-src`) is removed. Before this, every slot build said `ios-ffi cache: off (no CMUX_CI_CACHE_DIR)` and built the
FFI cold: 1982-4259 s on aws-m4pro-1 (2026-12-04).

A slot keeps its DerivedData (`live/dd`, `dd`, `phone/dd`) across bases, and Xcode reuses a precompiled module (.pcm)
after a binary target's header changed under it (a GhosttyNextKit or FFI pin change). An app build of `up`, `swap` or
`phone build` that fails on such a module (`has been modified since the module file`, `is not a valid module file`,
`Failed to query serialized dependencies`) sets aside that DerivedData's `ModuleCache.noindex`,
`ExplicitPrecompiledModules`, `SwiftExplicitPrecompiledModules` and `XCBuildData`, says so in one line
(`ios-live: stale precompiled modules (...): set aside ... building once more`) and builds once more; the first
try's log is kept beside the second's as `*.first.log`. cmux11s-mac-mini slot 2, 2026-12-04: every `ios-live up` failed for
12 h on `ghostty.h has been modified since the module file ... GhosttyNextKit-*.pcm was built` after the
GhosttyNextKit pin moved.

## Data floor

A slot holds a checkout, a test checkout and a test DerivedData of 10-35 GiB each, on the Data volume the host's
fleet worker also uses (aws-m4pro-7, 2026-12-04: its 500 GiB volume reached 100%, and its fleet worker refused steps
for an hour). With less than `IOS_LIVE_MIN_FREE_GIB` (default 40; 0 turns it off) free on the volume that holds
`~/ios-live` (`df -g`), a host:

- takes no new slot: `slot-take` exits 3, as when every slot is held, so `lease take` goes on to the next host and
  says why (`ios-live: HOST: Data N GiB free, under the 40 GiB floor; no new slot here`). The slot you hold still
  renews;
- starts no test run: `test-start` exits 3 and `ios-live test` exits 3 with the same line (`cmux ios verify` then
  sends the shard to the fleet);
- starts no warm build (the line goes to `~/ios-live/logs/supervise.log`, at most once per `IOS_LIVE_WARM_EVERY`).

`video` starts no recording with less than 2 GiB free there, and an empty recording says when the disk is full (a full
volume left a silent 0 B video on cmux12s-mac-mini, 2026-12-04). A test run whose step log has `No space left on
device` adds `- ios-live: disk full (No space left on device) ...` to its SUMMARY.md, which said only `exit status: 1`.

The client sends its floor (40 when unset) with every host command, so one caller's floor never decides another's;
host.sh keeps the last `lease take`'s in `host.conf` for the supervisor, which keeps 40 at least whatever `host.conf`
says. A client older than this floor sends none, and its host commands still take slots and start runs on a full host
until its checkout is past this change; the disk cap (below) holds its slots for it.

## Disk cap

The floor stops new work only once a host is under it. A cold slot build that starts over it takes 25-50 GiB more (src,
test-src, test-dd), and a client older than #74522 also wrote `warm_slots=6` / `warm_every=600` into `host.conf` with
every take, so the warm keeper rebuilt up to six slots per tip move. On 2026-12-04 the slot hosts fell back under the
floor within about 30 min of each cleanup (cmux10s-mac-mini refilled 25 GiB in 30 min), and aws-m4pro-1 reached 0 bytes
free and its test runs died on ENOSPC. An old client runs its own host.sh for `slot-take` and `test-start`, so the cap
lives in the launchd supervisor (`supervisor_version` 6: only a copy with a higher version replaces it, and
`supervise-install` from an older host.sh keeps it), and acts through the slot leases every host.sh honours:

- Warm clamp: the keeper keeps at most 2 slots warm, at most one start per 1800 s, whatever `host.conf` or the
  env says (`supervise.log`: `warm: host.conf asks warm_slots=6 warm_every=600; the supervisor keeps 2 slots warm, one
  start per 1800 s at most`, once per change). The client sends no more than that either.
- Room: how many cold slot builds the volume takes now, `(free - floor) / IOS_LIVE_COLD_SLOT_GIB` (default 35: a
  full slot on cmux11s-mac-mini, 2026-12-04, less the FFI target the FFI cache removes), less one for each slot taken
  cold in the last 90 min that is not up and has finished no test run since (`ios-live-warm` counts too). A warm build
  starts only with room for one (`warm: Data 60 GiB free, under the 75 GiB a cold slot needs ...; no warm build`).
- Holds: with no room, the supervisor holds every free slot that is cold (no app build and no built test tree) beyond
  the room, the lowest left open, under the lease owner `ios-live-disk-cap`; under the floor it holds every free slot.
  Every host.sh's take skips a held slot, so an old client gets a warm slot or goes on to the next host. A hold is a
  2 h lease the supervisor renews (before each slot it supervises, so a long relaunch never lets it lapse), and goes as
  soon as there is room (`supervise.log`: `disk: Data N GiB free, ...;
  holding free slots 3,4 (took 3,4, released none)`). The supervisor never touches a slot it does not hold.
- This host.sh's `slot-take` hands out a built slot, or one whose test tree is built, but no cold one without room:
  `ios-live: HOST: Data 60 GiB free, under the 75 GiB a cold slot needs (the 40 GiB floor, 35 GiB to build it); no new
  cold slot here` (exit 3, so `lease take` goes on to the next host).
- Trim: under the floor plus one cold slot, at most once per 10 min, the supervisor starts `_disk-trim` (nice 10,
  `~/ios-live/logs/disk.log`), which stops as soon as the volume is back over that mark. It removes, the highest slot
  first: test runs that ended over 2 h ago with nothing open in them (`lsof +D`; a run it keeps is logged with the
  reason, `open in pid N` or `lsof gave no answer in 120 s`); then in free slots the FFI cargo
  targets older builds left (`cmux-next-ios/rust/target`), the test tree's host-side cargo target
  (`test-src/cmux-tui/target`), and `test-dd`. Only in a slot that is free (or the cap's own hold) whose drive and test
  locks it takes, so nothing builds or runs there meanwhile. Never a held slot, a pair, a person slot, a checkout, or a
  running app's build (`live/`, `dd/`).

`IOS_LIVE_MIN_FREE_GIB=0` turns the cap off with the floor; `IOS_LIVE_SUPERVISE=0` keeps the holds and trims off.

Run it from your cmux checkout. "Your change" is that checkout against its merge base with
`origin/feat-cmux-next`: commits, staged, unstaged and untracked files under `cmux-next-ios/` and
`scripts/`. Nothing is pushed. Hosts are reached with `reach` (from a lane VM through the lane-gh broker, which relays the slot commands on an `ios` pool host with no whole-host fleet lease: the slot lease is the admission, so a CI step or another lane on the host does not block you; `ios-live` sets `REACH_AUTO_LEASE=0` so reach never takes the host). ios-live runs the first reach of: PATH, `~/.local/share/ws-sync/deploy/tools/reach`, `~/Projects/leo-workspace/tools/reach`; with none, a host command stops at once and says so (before, `pair list` showed every pair as `no answer`). `ios-live help` lists every command.

The broker relay takes a command of at most 16384 bytes and carries no stdin, so no command carries
host.sh. The client names a commit on origin that has its host.sh (HEAD when it is pushed, else the
merge base with `origin/feat-cmux-next`), and the host reads host.sh at that commit from the fleet's
git mirror (else fetches that one commit) and caches it as `~/ios-live/bin/SHA/host.sh`. No probe
for a commit on a host (that read, a checkout's `--ref`, `pair up SHA`) lets git fetch on its own:
in a blobless checkout git fetches a commit it lacks with no haves, potentially transferring
its entire history. They run with
`GIT_NO_LAZY_FETCH=1` (host.sh's `commit_here`), and a miss is fetched by name. An
unpushed host.sh edit is not used, and stderr says so: push it to try it. A `swift` or `swap` patch
rides in the command, so it must fit there (a diff of about 11 KB); a bigger one is refused with
its size: commit and push it, then `ios-live up SHA`.

## Slots

Leo, 2026-11-25: "he needs to be able to test on his phone, as well as have his agents do the
simulator... always-on simulators are capable of having code changes reflect fast if they stay on".
One device with one driver made agents queue, so the default is slots:

- `IOS_LIVE_HOSTS` (default: the preview hosts `aws-m4pro-1,cmux10s-mac-mini,cmux11s-mac-mini` first,
  then the reserved ios pool `aws-m4pro-7,cmux25,cmux26,cmux27,cmux28,cmux29,cmux30,cmux31,cmux32,cmux33`)
  each carry `IOS_LIVE_SLOTS_PER_HOST` iPhones, `cmux-ios-live-1..N`. The count is `N` for every
  host or `HOST=N,...[,*=N]` per host; unnamed, a preview host has 6 and any other host 3. host.sh
  keeps the count in `~/ios-live/host.conf`, so the launchd supervisor uses it too.
- Preview hosts run nothing else (no CI steps, no runner lending; pool `tip-preview` in the build
  fleet), so a `lease take`, and with it every proof run, lands on one of their warm phones; the
  pool is the fallback when every preview slot is held. Their warm keeper keeps two slots at the
  tip (`IOS_LIVE_WARM_SLOTS` 2, `IOS_LIVE_WARM_EVERY` 1800 s, which the env may lower and lengthen but not raise or
  shorten; a held slot is never touched): every slot every 600 s was six cold builds at once on aws-m4pro-1 (2026-12-04).
  `IOS_LIVE_PREVIEW_HOSTS=0` gives the old default: the ios pool alone.
- A build controller member's Mac (its member directory exists; such a Mac runs only trusted signing work, nothing
  untrusted beside the member's secrets) takes no slot, starts no test run and
  warms nothing, whatever list names it: `ios-live: HOST: signing_only: ...; no slot here` (exit 3), and a take goes on
  to the next host.
- `ios-live lease take` holds the first free slot on any host (your own first, so a second take
  renews it) and prints `HOST/SLOT`. Every other command then drives that slot. The client
  remembers it in `~/.cache/ios-live/held-OWNER`.
- `ios-live slots` lists every slot, its base and its holder, and how many are free.
  When a host cannot report, it lists the responding hosts' slots, marks fleet availability
  unknown, and exits with status 1.
- `ios-live lease release` puts the slot back at `origin/feat-cmux-next` with no patch (`ios-live up`)
  and frees it. `lease release --erase` erases the device first: use it only if you changed its
  state (sign-in, settings, data).
- `IOS_LIVE_AT=HOST/SLOT` looks at a slot you do not hold (`status`, `shot`, `tree`, `log`).
- `IOS_LIVE_MIN_FREE_GIB` (default 40): a host with less free on its Data volume takes no new slot and starts no
  test run or warm build ([Data floor](#data-floor)).

Each slot is `~/ios-live/slots/N` on its host, with the layout below: its own checkout,
DerivedData, `simctl` device set, lease and state, so two agents' builds never share a tree. The
pinned xcodegen and the synced FFI are shared. A slot's device boots headless, is slimmed once
before its first boot with the fleet's pinned `simslim` when the host has it (keeping push and
universal links), and runs with Reduce Motion on and UIKit animations sped up. Slot apps run the
DEBUG default, the development project: sign in with the `agent` profile
(`cmux_dev_secrets_load --profile agent`), never a person's account. No slot has a `launch.env`
unless an agent writes one for its own test.

The person-mirroring iPhone stays as it was: set `IOS_LIVE_HOST=air-blue` and leave
`IOS_LIVE_HOSTS` unset, and every command behaves exactly as before slots (one device,
`cmux-ios-live`, one lease).

## Person slots

Leo, 2026-11-25: "the bigger win possible for aziz is a persistent one that him and his agents can
work against". A person slot is one simulator for one person and their agents. It never lapses, is
never reset on release and is never handed to anyone else:

```bash
scripts/ios-live/ios-live person create aziz          # on the least-loaded of IOS_LIVE_HOSTS (or name a HOST)
IOS_LIVE_PERSON=aziz scripts/ios-live/ios-live swift  # or: ios-live --person aziz swift
scripts/ios-live/ios-live people                      # every person slot: host, base, state, RSS, restarts
```

- It lives at `~/ios-live/people/NAME` on its host, with the same layout as a slot, and its device
  is `cmux-ios-live-NAME`. The client remembers the host in `~/.cache/ios-live/person-NAME`.
- Owners `NAME` and `NAME/*` drive it (the client makes the owner `NAME/HOST/session` for you);
  any other owner is refused. There is no lease: commands that change it (`swift`, `swap`, `up`,
  `erase`, `relaunch`, `undo`, `tap`, `type`) wait in turn on a per-slot lock
  (`lease/drive.lock`), so two agents' swaps run one after the other, never into each other.
- `lease release` does nothing to it. `erase` is the only thing that wipes its device state.

## Supervision

`host.sh supervise` runs every 15 s from a per-user launchd agent
(`~/Library/LaunchAgents/com.cmux.ios-live.supervise.plist`, installed by `person create` or
`host.sh supervise-install`; the agent runs its own copy, `~/ios-live/bin/supervise-host.sh`). It
looks after every person slot and every held shared slot, skipping any slot whose drive lock is
held (a swap in progress):

- **Device not Booted**: boot it; if CoreSimulator wedges, shut it down and boot it; as a last
  resort, kill that device's own `launchd_sim` process tree and boot. It never touches another
  device and never quits Simulator.
- **App not running**: relaunch it with the slot's launch environment, then re-apply the newest
  live code patch (`swift` patches are cumulative, kept in `live-patches/`), so a crash does not
  lose your edits. `swap`, `up` and `undo --all` clear that stack. "Running" is read from the host's
  process list (the app's executable under this device's UDID folder, in about 0.1 s); the device's
  `launchctl list` (over 20 s on some hosts) is asked only when that shows no app, and a listing
  that times out or fails skips the relaunch for that pass (`supervise.log`: `cannot tell whether the
  app runs (...); no relaunch this pass`).
- It never erases a device.
- Each restart is recorded in `state.json` `restarts` (time, cause, what it did, ms to back);
  `ios-live status` shows the last few and the device's RSS (its `launchd_sim` tree). Memory per
  device is bounded by the slimmed device.

## Which command

| Change | Command | Edit to visible |
|---|---|---|
| Inside existing functions, computed properties, SwiftUI `body`s | `ios-live swift` | ~5 s from your checkout (on the host: ~2 s) |
| Anything else: stored properties, new files, `project.yml`, resources | `ios-live swap` | warm rebuild (p50 15.9 s on a fleet M4 Pro) |
| The Rust FFI (`cmux-next-ios/rust`) | `ios-live swap` | FFI rebuild first (minutes); a laptop host takes it from `ios-live ffi-sync FLEET_HOST` |

Before this, a change reached a simulator only through a fleet step
(`cmux-ci run --class simulator --script scripts/ci/cmux-next-ios-sim.sh`). That step waited 7.9 min
in the queue at the median (26 min at p90), built for 287 s, and sent back one screenshot from a
simulator it then deleted (the controller's last 88 iOS simulator steps, 2026-11-16/17).

Measured 2026-11-17, a SwiftUI text edit run from a cosmic-gray checkout, timed to the app's redraw and
checked in a screenshot:
- `ios-live swift` to air-blue (iOS 27.2, Xcode 27.2): p50 4.9 s (4.0 to 5.5 s, 6 edits). The patch
  compiles and links on the host in 1.7 to 2.7 s; the rest is the diff and one `reach` round trip.
- The same edits to aws-m4pro-8: p50 4.1 s (3.9 to 9.9 s).
- The first live code build of a new host: 262 s on air-blue, 198 s on aws-m4pro-8.

`swift` is the live code of `docs/cmux-next/live-code.md` (`scripts/live-code/ios-sim.sh`). It
refuses a change it can't apply, names the functions involved, and leaves the app running; use
`swap` for that change. `ios-live undo [--all]` takes back live patches.

## Rules

- **One driver per device** (a slot, or air-blue's iPhone). Anything that changes or touches the app (`swift`, `swap`, `up`, `relaunch`,
  `tap`, `type`, `undo`) needs the lease. Looking at it (`status`, `shot`, `tree`, `log`) does not.
  The lease names you and lapses on its own. The name is `IOS_LIVE_OWNER` when set, else
  `HOST/SESSION/CHECKOUT` (the Claude Code or Codex session id), else `HOST/CHECKOUT-TOKEN` with the
  token kept in the checkout's git dir (`ios-live-owner`): the same on every call, so a lease taken in
  one shell holds in the next. `ios-live whoami` prints it.
- **Read-mostly.** The live app is signed in to the person's own account and paired with their Macs:
  it is their sessions you see. Never send a message, answer a prompt or approve anything in a
  session it shows. A test that needs to send makes its own scratch session and sends only there.
- **Leave it running.** End on a state someone else can use: `ios-live up` puts it back at
  `origin/feat-cmux-next` with no patch. Never shut down or delete the `cmux-ios-live` device.

## On the host

`~/ios-live` holds everything (`scripts/ios-live/host.sh` explains the layout):
- one checkout;
- the live code build with its warm DerivedData;
- a `simctl` device set with one iPhone named `cmux-ios-live`;
- `launch.env`, the app's launch environment;
- the lease;
- `state.json`, with the base, the patch and the last timings.

Every build is incremental and runs `-jobs 4`. On a laptop host, the machine's guard allows only
these builds (cmuxterm-hq `tools/local-build-guards`, `install.py --ios-live`).

### Mirroring a person's Macs

The phone admits only a Mac signed in to its own account (`cmux-next-ios/PROTOCOL.md`, Admission).
The live app runs in DEBUG, which signs in to the development project by default. For a person's
production Macs, `launch.env` holds:

```
CMUX_MOBILE_STACK_ENVIRONMENT=production
CMUX_MOBILE_API_BASE=https://mobile-api.cmux.dev
CMUX_MOBILE_CLOUD_API_BASE=https://cloud-api.cmux.dev
```

That person signs in once, in the simulator window. The session stays in the simulator's
keychain through every `swap` and relaunch. Each of their Macs then asks once whether to allow
the new phone. Agents never type anyone's credentials.

### Setting up a host

1. Install one iOS simulator runtime: `xcodebuild -downloadPlatform iOS`.
2. Copy the FFI, unless the host has Rust iOS targets: `ios-live ffi-sync FLEET_HOST`.
3. `ios-live lease take && ios-live up`. The first build is cold, about 4 min of app build plus the FFI.

## Your phone, with no build on your Mac

`ios-live phone build` makes the slot's base a live code build for a real iPhone on the slot's Mac
and pulls the app here. `ios-live phone run UDID` signs it with this Mac's Apple Development identity,
installs it on the attached phone and launches it linked. From then on `ios-live phone patch` sends your
Swift edits to the slot's Mac, which compiles them unsigned (`patch.py --unsigned`); this Mac signs the
patch with the identity that signed the app and puts it in the live folder its cmux NEXT host serves on
the link's `live-code` service (`scripts/live-code/ios-device.sh place`). The phone loads it with no
rebuild, reinstall or relaunch. Same limits as `ios-live swift`: a new or deleted file, or a stored
property added, needs `ios-live phone build` again.
