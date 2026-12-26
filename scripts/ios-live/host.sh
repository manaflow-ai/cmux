#!/usr/bin/env bash
# ios-live host side: the always-on cmux NEXT iOS simulator (scripts/ios-live/README.md).
#
# Runs ON the live host. scripts/ios-live/ios-live copies it there as ~/ios-live/bin/host.sh and
# calls it over `reach`. The host keeps:
#   - one checkout,
#   - one warm build,
#   - one booted iPhone in its own simctl device set, with the app running.
# Agents change what runs in it in two ways:
#   swift  Edited Swift goes in live, in about 2 s, with no rebuild, reinstall or relaunch. This
#          needs scripts/live-code/ios-sim.sh in the checkout (cmux#45397).
#   swap   Anything else: warm incremental rebuild, reinstall, relaunch. The app's sign-in stays
#          in the simulator's keychain, which survives a reinstall.
#
# IOS_LIVE_ROOT (default ~/ios-live) holds:
#   src/          clone of manaflow-ai/cmux at the live base plus the current patch: on a fleet Mac it
#                 borrows the fleet's git mirror (no GitHub transfer), elsewhere a blobless GitHub clone
#   live/         the live code build (ios-sim.sh build OUT): dd/, xcodebuild.log, live/ (patch folder)
#   dd/           plain DerivedData, used when the checkout has no ios-sim.sh
#   sims/         simctl device set with one iPhone named cmux-ios-live
#   tools/        pinned xcodegen (IOS_LIVE_TOOLS moves it, so scratch roots share one download)
#   launch.env    KEY=VALUE lines passed to the app as its launch environment (its sign-in target)
#   lease/        the driver lease: one driver at a time
#   state.json    base, patch, app, timings of the last up/swap/swift
#   logs/
#
# Read-only commands (status, shot, tree, log) need no lease. Commands that change the app or
# touch it (up, swap, swift, relaunch, tap, type, swipe) need the caller to hold the lease.
set -euo pipefail

# Slots (IOS_LIVE_SLOT=N, set by the client in slot mode): many devices on one host, each its own
# driver. Slot N lives in IOS_LIVE_ROOT/slots/N with the same layout as above (its own checkout,
# DerivedData, device set, lease and state), and its iPhone is cmux-ios-live-N. The pinned tools
# are shared. With no IOS_LIVE_SLOT nothing changes: one device, cmux-ios-live, in IOS_LIVE_ROOT.
#
# Person slots (IOS_LIVE_PERSON=NAME): one person's own device, kept for them and their agents.
# IOS_LIVE_ROOT/people/NAME has the same layout, its iPhone is cmux-ios-live-NAME, and it never
# lapses, is never reset on release and is never handed to anyone else. Owners NAME and NAME/*
# (aziz, aziz/agent-3, aziz/mac) may drive it; there is no timed lease: commands that change it
# take the slot's lock (lease/drive.lock) for as long as they run, so they queue instead.
#
# Supervision (`supervise`, every ~15 s from the launchd agent `supervise-install` writes): every
# person slot and every held slot stays Booted with its app running. A dead app is relaunched with
# the slot's launch env and its live Swift patches applied again; a wedged device is shut down and
# booted (last resort: only that device's own launchd_sim tree is killed). Devices are never
# erased, so the keychain sign-in survives. Each restart is in state.json `restarts`.
#
# Sign-in (`signin-key`, `signin-put`, `signin-status`): the shared staging agent account's session, kept on the
# host in IOS_LIVE_ROOT/signin/agent.json (0600). The client mints it with no password anywhere near the host: the
# host makes an RSA key, cloud-chat-proof.yml's signin job signs the account in and seals a new session to that
# key, and only the host can open it. Every slot's phone then launches signed in (the DEBUG app adopts
# CMUX_MOBILE_STACK_REFRESH_TOKEN while it holds no session), unless its launch.env names another stack.
#
# Pairs (IOS_LIVE_PAIR=N): an always-on Mac and iPhone, paired and signed in. IOS_LIVE_ROOT/pairs/N has a slot's
# layout plus a tagged DEBUG cmux NEXT Mac app (mac-dd/, reload.sh --tag livepair-HOST-N) and an iPhone app of the
# same tag, so the Mac's dev auto-approve pairs it with no person. A launchd agent (com.cmux.ios-live.pair-N,
# KeepAlive) runs scripts/ci/cmux_next_pair_e2e.py --hold: it launches the Mac app signed in, pairs the phone,
# writes pair.json and holds; when the Mac app exits it ends and launchd starts it again, so a crash or a reboot
# heals with a fresh pairing. The supervisor keeps the phone's app running in between.
#
# Data floor (IOS_LIVE_MIN_FREE_GIB, default 40, 0 turns it and the disk cap off): a slot is 10-35 GiB each of src,
# test-src and test-dd, on the volume the host's fleet worker also uses. With less than the floor free there (`df -g` of
# IOS_LIVE_ROOT), `slot-take` takes no new slot (exit 3, as when every slot is held, so the client goes on to the next
# host; a holder still renews hers), `test-start` starts no run (exit 3) and the warm keeper starts no build.
# aws-m4pro-7, 2026-12-04: its 500 GiB Data volume reached 100% and its fleet worker refused steps for an hour. A host
# whose df says nothing readable (Linux df has no -g) keeps no floor. The disk cap (disk_py, by warm_tick) keeps a cold
# build from starting over the floor and ending under it.
#
# FFI cache (scripts/ci/ios_ffi_cache.py): every FFI restore and build here (up, swap, pair-up, and a test run's
# cmux-next-ios-sim.sh) gets a CMUX_CI_CACHE_DIR when the caller names none: the host's fleet worker's own cmux-ci cache
# (the first of IOS_LIVE_FLEET_CACHE_DIRS that exists and this user may write), else IOS_LIVE_ROOT/cache, one for every
# slot of the host. A local miss reads the fleet's component store and the R2 seed (no token: reads need none) and waits
# for a fleet step already building that key; a slot never uploads or claims a key (that takes a step's CI_JOB_DIR and
# job id, which a slot never has). A miss builds in the cache's warm cargo targets, not in each checkout's
# cmux-next-ios/rust/target (about 9 GiB a checkout, removed). aws-m4pro-1, 2026-12-04: every slot build said
# "ios-ffi cache: off" and built the FFI cold, 1982-4259 s each.
#
# Build slots (IOS_LIVE_BUILD_SLOTS, default a quarter of the host's cores, at least 1): at most that many builds at once
# on the host, across its slots, person slots and pairs. A build is the FFI build, the app build of up, swap, pair-up
# and phone-build, a pair's Mac app, and a test run's compiles (xcodebuild build, build-for-testing, test; cargo build,
# run, test; through shims on the run's PATH). Each holds one flock of IOS_LIVE_ROOT/logs/build.N.lock while it runs;
# test-without-building and the simulator runs take none. A build that finds every slot held says so in one line and
# waits; a test run counts that wait in its wait_s. aws-m4pro-1 (14 cores, 6 slots), 2026-12-04: six cold builds at once
# held its load average at 600-1000. A host's own count can live in host.own.conf (`build_slots=N`, written by whoever runs
# the host, never by a take): it decides when the caller sends none, the launchd supervisor's warm builds included.
#
# App cache (IOS_LIVE_ROOT/app-cache, supervisor_version 8): one app build per commit per host. An `up` with no patch
# (a take's first `up`, the `up` at the tip a release does, the warm keeper's) built the same app in every slot that ran
# it, each in its own DerivedData. Now the first one stores its app under the commit and the Xcode build that made it
# (a copy-on-write clone), and every other slot's `up` at that commit installs it from there: no checkout, no FFI, no
# xcodebuild. A second `up` of a commit another slot is building waits for that build (app-cache/SHA.lock) and installs
# its app. The supervisor brings every free slot of the host up at the tip from the cache (fill_tick), so each slot's
# iPhone runs the tip whether or not anyone took it. A swap still builds in the slot's own DerivedData; the warm keeper
# keeps the first slots' DerivedData at the tip (state.json dd_base), and a take prefers such a slot.
# On a Mac with a separate work volume (AWS Macs: /Volumes/ephemeral0, 1.7 TB, beside a 500 GB boot volume), a new
# host's root goes there and ~/ios-live becomes a link to it, so every path that names ~/ios-live (the client's
# ~/ios-live/bin/SHA/host.sh, the launchd plists' IOS_LIVE_ROOT) still works and df reads the work volume.
# 2026-12-10: aws-m4pro-7's ~/ios-live held 207 GB (pairs 65, slots 141) on its boot volume at 12 GiB free, while
# ephemeral0 had 345 GiB free; the disk cap held all three slots and the fleet worker declined every display step
# on boot-volume disk. An existing ~/ios-live (a directory or a link) is kept as it is.
# IOS_LIVE_WORK_VOLUME_DIRS: the candidates, the first writable one wins (empty: always ~/ios-live in place).
ios_live_home_root() {
  local d
  if [[ -e "$HOME/ios-live" || -L "$HOME/ios-live" ]]; then echo "$HOME/ios-live"; return; fi
  for d in ${IOS_LIVE_WORK_VOLUME_DIRS-/Volumes/ephemeral0/ios-live /Volumes/ephemeral0/cmux-ci/ios-live}; do
    if mkdir -p "$d" 2>/dev/null && [[ -w "$d" ]] && ln -s "$d" "$HOME/ios-live" 2>/dev/null; then break; fi
  done
  echo "$HOME/ios-live"
}
base_root="${IOS_LIVE_ROOT:-$(ios_live_home_root)}"
slot="${IOS_LIVE_SLOT:-}"
person="${IOS_LIVE_PERSON:-}"
pair="${IOS_LIVE_PAIR:-}"
# host.conf: what the last slot-take said about this host (its slot count, how many slots the warm keeper keeps
# at the tip and how often), so the launchd supervisor, which has no client env, keeps the same numbers.
host_conf() { sed -n "s/^$1=\([0-9]*\)\$/\1/p" "$base_root/host.conf" 2>/dev/null | tail -n 1 || true; }
# host.own.conf: what whoever runs the host sets for it (build_slots, cold_slot_gib, fill), never written by a take (a
# take rewrites host.conf with the client's counts, and an older client's take drops any line it does not know).
host_own() { sed -n "s/^$1=\([0-9]*\)\$/\1/p" "$base_root/host.own.conf" 2>/dev/null | tail -n 1 || true; }
slot_count="${IOS_LIVE_SLOTS_PER_HOST:-$(host_conf slots)}"; slot_count="${slot_count:-3}"
root="$base_root"
repo_url="https://github.com/manaflow-ai/cmux.git"
# A fleet Mac's full git mirror, which its build steps already borrow (scripts/ci/ios-sim-fetch-commit.sh).
mirror="${CMUX_CI_STEP_GLAEDA_MIRROR_DIR:-/Users/Shared/cmux-build-fleet/git}/cmux.git"
branch="feat-cmux-next"
device_name="cmux-ios-live"
pooled=""  # a slot or a person slot: slimmed device, animations off
if [[ -n "$person" ]]; then
  [[ "$person" =~ ^[a-z0-9][a-z0-9._-]{0,31}$ ]] || { echo "ios-live: bad person name $person (a-z 0-9 . _ -)" >&2; exit 1; }
  [[ -z "$slot" ]] || { echo "ios-live: IOS_LIVE_PERSON and IOS_LIVE_SLOT are exclusive" >&2; exit 1; }
  root="$base_root/people/$person"
  device_name="cmux-ios-live-$person"
  pooled=1
  if [[ ! -f "$root/person.json" && "${1:-}" != person-create ]]; then
    echo "ios-live: no person slot $person on $(hostname -s) (ios-live person create $person)" >&2; exit 4
  fi
elif [[ -n "$pair" ]]; then
  [[ "$pair" =~ ^[1-9]$ ]] || { echo "ios-live: bad pair $pair" >&2; exit 1; }
  [[ -z "$slot" ]] || { echo "ios-live: IOS_LIVE_PAIR and IOS_LIVE_SLOT are exclusive" >&2; exit 1; }
  root="$base_root/pairs/$pair"
  device_name="cmux-ios-live-pair-$pair"
  pooled=1
elif [[ -n "$slot" ]]; then
  [[ "$slot" =~ ^[1-9][0-9]?$ ]] || { echo "ios-live: bad slot $slot" >&2; exit 1; }
  root="$base_root/slots/$slot"
  device_name="cmux-ios-live-$slot"
  pooled=1
fi
[[ "$slot_count" =~ ^[1-9][0-9]?$ ]] || { echo "ios-live: bad IOS_LIVE_SLOTS_PER_HOST $slot_count" >&2; exit 1; }
# The most slots this host's cores and RAM hold (RFD 0106: capacity from measured hardware, never a fixed count): one
# slot per 4 cores and per 12 GiB, whichever is fewer, at least 1; host.own.conf's slots (whoever runs the host) wins.
# A client's or host.conf's count above it is clamped: cmux10s and cmux11s (14 cores, 48 GiB) ran slots=6 from a take's
# count, and six simulators with their test builds held their load average at 250-940 (2026-12-05).
slot_cap() {
  local own cores mem n
  own="$(host_own slots)"
  if [[ "$own" =~ ^[1-9][0-9]?$ ]]; then echo "$own"; return; fi
  cores="$(sysctl -n hw.ncpu 2>/dev/null || getconf _NPROCESSORS_ONLN 2>/dev/null || echo 4)"
  mem="$(sysctl -n hw.memsize 2>/dev/null || echo 0)"
  n=$(( cores / 4 ))
  if [[ "$mem" =~ ^[0-9]+$ ]] && (( mem > 0 )) && (( mem / 12884901888 < n )); then n=$(( mem / 12884901888 )); fi
  (( n >= 1 )) || n=1
  echo "$n"
}
slot_cap_n="$(slot_cap)"
(( 10#$slot_count <= slot_cap_n )) || slot_count="$slot_cap_n"
# The client always sends IOS_LIVE_MIN_FREE_GIB, so a caller's floor never carries over to the next caller; host.conf
# (the last take's) is for the launchd supervisor, which has no client env. Base 10: "040" is 40, not octal 32.
min_free="${IOS_LIVE_MIN_FREE_GIB:-$(host_conf min_free_gib)}"; min_free="${min_free:-40}"
[[ "$min_free" =~ ^[0-9]{1,6}$ ]] || { echo "ios-live: bad IOS_LIVE_MIN_FREE_GIB $min_free" >&2; exit 1; }
min_free=$((10#$min_free))
# The disk cap (above disk_py): what a cold slot takes on the Data volume, the most slots the warm keeper keeps at the
# tip, and its shortest interval. The two warm limits are fixed here, not read from the client or host.conf, so a client
# older than #74522 (which sends 6 and 600 with every take) cannot raise them.
# host.own.conf cold_slot_gib: the host's own measure of a slot, when the env names none.
cold_gib="${IOS_LIVE_COLD_SLOT_GIB:-$(host_own cold_slot_gib)}"; cold_gib="${cold_gib:-35}"
[[ "$cold_gib" =~ ^[0-9]{1,4}$ ]] || { echo "ios-live: bad IOS_LIVE_COLD_SLOT_GIB $cold_gib" >&2; exit 1; }
cold_gib=$((10#$cold_gib))
warm_cap_slots=2
warm_cap_every=1800
cap_owner=ios-live-disk-cap
xcodegen_version=2.46.0
xcodegen_sha256=4d9e34b62172d645eed6457cac13fc222569974098ef4ee9c3368bedf0196806
# AXe (tap, type, the accessibility tree): pinned like xcodegen, so a pair host never lacks it (cmux10s-mac-mini,
# 2026-12-01: `pair tap` was "axe: command not found", and brew there refused for an old Command Line Tools).
axe_version=2.2.0
axe_sha256=456772eeec29cc3a4bcdf7f8fa46dfea39aa5e21350feea027e7e7c2f1c76922
jobs="${IOS_LIVE_JOBS:-4}"
src="$root/src"
sims="$root/sims"
tools_root="${IOS_LIVE_TOOLS:-$base_root/tools}"
mkdir -p "$root/logs" "$tools_root" "$sims" "$root/lease"

die() { echo "ios-live: $*" >&2; exit 1; }
# A pair's tag: its Mac app's and its phone app's, and so their build space (dev:TAG). Unique per host and pair, so
# two pairs on the shared agent account never see each other's Mac.
pair_tag() { local h; h="$(hostname -s | tr 'A-Z' 'a-z' | tr -c 'a-z0-9\n' '-' | sed 's/--*/-/g; s/^-//; s/-$//')"; echo "livepair-$h-$1"; }
signin_file="$base_root/signin/agent.json"
# below_floor: the Data volume that holds base_root has less than min_free GiB free (the top of this file). Sets
# data_free (empty when df says nothing readable, which is never below the floor).
data_free=""
below_floor() {
  data_free="$(df -g "$base_root" 2>/dev/null | awk 'NR == 2 { print $4 }')" || data_free=""
  [[ "$data_free" =~ ^[0-9]+$ ]] && (( data_free < min_free ))
}
# floor_refuse WHAT: say so and exit 3. On stdout, the channel the client reads a result from (the lane-gh broker relay
# may drop stderr): the client prints the line on its stderr, once per host, in place of "every slot is held".
floor_refuse() { echo "ios-live: $(hostname -s): Data $data_free GiB free, under the $min_free GiB floor; $1"; exit 3; }
# member_host: this Mac holds a build controller member's secrets (its install directory below). Such a Mac runs only
# trusted signing work, and an ios-live slot builds and runs any agent's patch, so it takes no new slot, no test run and
# no warm build, whatever host list names it. IOS_LIVE_MEMBER_DIR names the directory (tests); only the directory's
# existence is checked, which a non-root user can see.
member_dir="${IOS_LIVE_MEMBER_DIR:-/Library/Application Support/cmux-controller-member}"
# IOS_LIVE_ROOT/no-slots: a host its operator took out of ios-live (it runs other work that needs its memory) is refused
# the same way, with no root access needed to mark it, whatever host list still names it; a pool take moves on.
no_slots_marker="$base_root/no-slots"
member_host() { [[ -n "$member_dir" && -d "$member_dir" ]] || [[ -e "$no_slots_marker" ]]; }
member_why() {
  if [[ -e "$no_slots_marker" ]]; then echo "this host takes no ios-live work ($no_slots_marker)"
  else echo "a build controller member holds its secrets here"; fi
}
member_refuse() { echo "ios-live: $(hostname -s): signing_only: $(member_why); $1"; exit 3; }

# A test run's end (test-start, _test-run, test-status). aws-m4pro-1, 2026-12-04: its Data volume reached 0 bytes free,
# the run's test-src fetch failed ("Unable to create temporary file .../tmp_pack_XXXXXX: No space left on device"), the
# run died, and its EXIT trap could not write tests/ID/rc either (".../rc: No space left on device"). With no rc,
# test-status said "running" for good and `ios-live test` polled for 30-60 min; three agents read it as a slot hung in
# git rev-parse. Now:
# - test-start records the run's pid in tests/ID/pid (before it answers) and fills tests/ID/rc.pending while it has room;
# - _test-run's EXIT trap (test_run_end) writes rc, the step's exit code, or "died" when the run ended before its step
#   gave one; when a new file cannot be written it rewrites rc.pending in place (its block is already there) and
#   renames it;
# - test-status answers "died LINE" (LINE: run.log's last line) when rc says died, or when there is no rc and the run's
#   process is gone, which it reads with ps and needs no disk for. `ios-live test` stops there, as a host fault.
# test_run_end: _test-run's EXIT trap ($tdir, $step_rc).
test_run_end() {
  local v="${step_rc:-died}"
  if { printf '%s\n' "$v" >"$tdir/rc.tmp" && mv -f "$tdir/rc.tmp" "$tdir/rc"; } 2>/dev/null; then
    rm -f "$tdir/rc.pending" 2>/dev/null || true
    return 0
  fi
  rm -f "$tdir/rc.tmp" 2>/dev/null || true
  # 1<>: opened for writing without truncating, so the bytes go into the block test-start's write allocated.
  if { printf '%-15s\n' "$v" 1<>"$tdir/rc.pending" && mv -f "$tdir/rc.pending" "$tdir/rc"; } 2>/dev/null; then return 0; fi
  echo "ios-live: could not write $tdir/rc (exit $v; is the disk full?); test-status reads the end from the run's pid" >&2 || true
}
# test_run_alive TDIR: the run's process (TDIR/pid) is still running that run. A run with no pid file (one an older
# host.sh started) counts as alive, as every run did before. It is gone only when three looks, IOS_LIVE_GONE_LOOK_S (2)
# apart, all find no process with its pid (kill -0, a builtin: no fork to fail) or one that is not the run (its command,
# from ps: the system gave the pid to another process since), and no rc meanwhile. A ps that fails (a fork refused on
# a host at load 400) or a single miss is never a dead run.
test_run_alive() {
  local pid cmd look
  pid="$(tr -d '[:space:]' <"$1/pid" 2>/dev/null)" || return 0
  [[ "$pid" =~ ^[0-9]+$ ]] || return 0
  for look in 1 2 3; do
    if kill -0 "$pid" 2>/dev/null; then
      cmd="$(ps -ww -o command= -p "$pid" 2>/dev/null)" || return 0
      [[ "$cmd" != *_test-run*"/tests/${1##*/}"* ]] || return 0
    fi
    [[ ! -f "$1/rc" ]] || return 0
    [[ "$look" == 3 ]] || sleep "${IOS_LIVE_GONE_LOOK_S:-2}"
  done
  return 1
}
# test_run_last_line TDIR: run.log's last line, for "died LINE".
test_run_last_line() {
  local line
  line="$(grep . "$1/run.log" 2>/dev/null | tail -n 1 | cut -c1-300)" || true
  echo "${line:-run.log is empty}"
}
# The Mac app's web bundles (pair-e2e, pair-up) need bun at webviews' pin, which a reach command's PATH lacks: the
# fleet's newest (/Users/Shared/cmux-build-fleet/tools/bun-X.Y.Z), else the account's ~/.bun/bin. 2026-12-01: the
# tagged Mac build stopped at "need bun 1.4.4 or newer" on aws-m4pro-7 (1.4.4 in ~/.bun, not on PATH) and on
# cmux10s-mac-mini (~/.bun had 1.3.6; the fleet tools had 1.4.4).
if [[ -x "$HOME/.bun/bin/bun" ]]; then export PATH="$HOME/.bun/bin:$PATH"; fi
# No fleet tools folder (a laptop, the tests) must not stop the script: ls fails there and pipefail would end it.
fleet_bun="$(ls -d /Users/Shared/cmux-build-fleet/tools/bun-[0-9]* 2>/dev/null | sort -t- -k2 -V | tail -n 1 || true)"
if [[ -n "$fleet_bun" && -x "$fleet_bun/bun" ]]; then export PATH="$fleet_bun:$PATH"; fi
# Node too, the fleet's newest (tools/node-X.Y.Z/bin): the webviews build needs 22.18 or newer, and an ios-pool mini's
# account may have none on PATH. 2026-12-05: cmux25 and cmux28 pair 1 Mac builds stopped after an hour at "the
# webviews app build needs node 22.18 or newer on PATH (found: none)" with node 24.22.1 in the fleet tools.
fleet_node="$(ls -d /Users/Shared/cmux-build-fleet/tools/node-[0-9]* 2>/dev/null | sort -t- -k2 -V | tail -n 1 || true)"
if [[ -n "$fleet_node" && -x "$fleet_node/bin/node" ]]; then export PATH="$fleet_node/bin:$PATH"; fi

# own_home DIR: a run's own HOME, as build-fleet gives each step one (HOME=<job>/home): pair-e2e's keychain refuses the
# account's ("the rig's keychain needs the step's own HOME"), so a held pair and an ios-live pair-e2e run use DIR. The
# toolchains stay the account's (CARGO_HOME, RUSTUP_HOME; bun is on PATH above).
own_home() {
  export CARGO_HOME="${CARGO_HOME:-$HOME/.cargo}" RUSTUP_HOME="${RUSTUP_HOME:-$HOME/.rustup}"
  mkdir -p "$1/Library/Preferences" && chmod 700 "$1" && export HOME="$1"
}

# tui_client_env: in a cmux checkout (cwd), CMUX_TUI_CLIENT_LOCAL for reload.sh when no cmux-tui is published for this
# tree, built here as cmux-next-pair-e2e-vm.yml does (a lane branch's tree never has a published client).
tui_client_env() {
  [[ -x scripts/cmux-next/pin-cmux-tui.sh && -x scripts/cmux-next/build-cmux-tui-client.sh ]] || return 0
  scripts/cmux-next/pin-cmux-tui.sh probe 2>/dev/null | grep -q ': ready (' && return 0
  submodule_at_gitlink ghostty-next >&2 || return 0  # at its gitlink, as _pair-mac-build
  local z=/Users/Shared/cmux-build-fleet/tools/bin/zig client
  # Cargo runs only on a build host: a fleet Mac (its build-fleet tools) says so with the fleet build tag.
  [[ -d /Users/Shared/cmux-build-fleet/tools ]] || return 0
  client="$( { [[ -x "$z" ]] && export ZIG="$z"; CMUX_FLEET_BUILD_TAG="${CMUX_FLEET_BUILD_TAG:-ios-live}" \
    nice -n 5 scripts/cmux-next/build-cmux-tui-client.sh --print-path; } | tail -n 1)" || return 0
  [[ -x "$client" ]] && export CMUX_TUI_CLIENT_LOCAL="$client"
}
# submodule_at_gitlink SUB: in a superproject (cwd), SUB checked out at the gitlink the index records, or a loud failure.
# `git submodule update` can exit 0 and leave a submodule where it was: a pair (2026-12-12) kept ghostty-next at
# eec9bac4 for three days while the tip's gitlink was 75b1fa09 (#78587); its FETCH_HEAD was from 12-04, the update
# printed nothing, cmux-tui failed on GHOSTTY_TERMINAL_OPT_RESIZE_ANCHORS_FRAME_BOTTOM and reload.sh refused the dirty
# "M ghostty-next" at every tip. So HEAD is compared with the gitlink, and a mismatch fetches the sha by name.
submodule_at_gitlink() {
  local sub="${1:?submodule_at_gitlink SUB}" want have
  want="$(git ls-files -s -- "$sub" | awk '$1 == "160000" { print $2; exit }')"
  [[ -n "$want" ]] || { echo "ios-live: $(pwd) records no gitlink for $sub" >&2; return 1; }
  git submodule update --init --depth 1 "$sub" || echo "ios-live: git submodule update $sub failed; fetching ${want:0:12} by name" >&2
  [[ -e "$sub/.git" ]] || { echo "ios-live: $sub is not checked out (no $sub/.git)" >&2; return 1; }
  have="$(git -C "$sub" rev-parse -q --verify HEAD 2>/dev/null)" || have=""
  [[ "$have" == "$want" ]] && return 0
  echo "ios-live: $sub is at ${have:0:12} after git submodule update, its gitlink is ${want:0:12}; fetching it by name" >&2
  commit_here "$sub" "$want" >/dev/null \
    || GIT_TERMINAL_PROMPT=0 git -C "$sub" fetch --no-recurse-submodules -q --depth 1 origin "$want" \
    || { echo "ios-live: could not fetch ${want:0:12} into $sub" >&2; return 1; }
  git -C "$sub" checkout -q --detach "$want" || { echo "ios-live: could not check out ${want:0:12} in $sub" >&2; return 1; }
  have="$(git -C "$sub" rev-parse -q --verify HEAD 2>/dev/null)" || have=""
  [[ "$have" == "$want" ]] || { echo "ios-live: $sub is at ${have:0:12}, not its gitlink ${want:0:12}" >&2; return 1; }
}
now_ms() { python3 -c 'import time; print(int(time.time()*1000))'; }
simctl() { pick_xcode; xcrun simctl --set "$sims" "$@"; }
state_get() { python3 -c 'import json,sys
try: print(json.load(open(sys.argv[1])).get(sys.argv[2], ""))
except Exception: print("")' "$root/state.json" "$1"; }
state_set() {
  python3 -c 'import json, sys, time
path = sys.argv[1]
try: s = json.load(open(path))
except Exception: s = {}
for kv in sys.argv[2:]:
    k, _, v = kv.partition("=")
    s[k] = int(v) if v.lstrip("-").isdigit() else v
s["updated"] = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())
json.dump(s, open(path + ".tmp", "w"), indent=1)
import os; os.replace(path + ".tmp", path)' "$root/state.json" "$@"
}

# lease_log_py: a Python prelude for the lease code. log(event, slot, owner, **more) appends one JSON line to
# ~/ios-live/leases.jsonl (append-only, one write per line under O_APPEND), so peak demand is measured from what
# happened: take (a new holder), renew (a holder's take again), beat, release, and expired (a lapsed lease a new
# take replaced, at its old until).
lease_log_py='
def log(event, slot, owner, ts=None, **more):
    try:
        rec = dict(ts=int(ts if ts is not None else time.time()), slot=slot, owner=owner, event=event, **more)
        fd = os.open(os.path.join(LOG_BASE, "leases.jsonl"), os.O_WRONLY | os.O_CREAT | os.O_APPEND, 0o644)
        try: os.write(fd, (json.dumps(rec, sort_keys=True) + "\n").encode())
        finally: os.close(fd)
    except Exception: pass
'

# --- lease: one driver at a time --------------------------------------------------------------
lease() {  # show | take OWNER [MIN] | beat OWNER [MIN] | release OWNER | holds OWNER
  python3 -I -c '
import fcntl, json, os, sys, time
d, sub, owner, minutes = sys.argv[1], sys.argv[2], sys.argv[3], min(int(sys.argv[4]), 120)
LOG_BASE, SLOT = sys.argv[5], sys.argv[6]
'"$lease_log_py"'
lock = open(os.path.join(d, "lock"), "w"); fcntl.flock(lock, fcntl.LOCK_EX)
path = os.path.join(d, "owner.json")
try: cur = json.load(open(path))
except Exception: cur = {}
holder = cur.get("owner") if cur.get("until", 0) > time.time() else None
until = lambda c: time.strftime("%H:%MZ", time.gmtime(c["until"]))
if sub == "show":
    print(json.dumps(cur if holder else {})); sys.exit(0)
if not owner: sys.exit("ios-live: lease %s needs an owner" % sub)
if sub == "holds":
    if holder == owner: sys.exit(0)
    sys.exit("ios-live: take the lease first: ios-live lease take" if not holder
             else "ios-live: the lease is held by %s until %s" % (holder, until(cur)))
if holder and holder != owner:
    sys.exit("ios-live: the lease is held by %s until %s" % (holder, until(cur)))
if sub in ("take", "beat"):
    now = int(time.time())
    if not holder and cur.get("owner") and cur.get("owner") != owner:
        log("expired", SLOT, cur["owner"], ts=cur.get("until"), since=cur.get("since"))
    new = {"owner": owner, "since": cur.get("since", now) if holder == owner else now, "until": now + 60 * minutes}
    json.dump(new, open(path + ".tmp", "w")); os.replace(path + ".tmp", path); print(json.dumps(new))
    log(sub if holder == owner else "take", SLOT, owner, until=new["until"], since=new["since"])
elif sub == "release":
    if os.path.exists(path): os.remove(path)
    if holder: log("release", SLOT, owner, since=cur.get("since"))
    print("{}")
else:
    sys.exit("ios-live: lease show|take|beat|release")
' "$root/lease" "$1" "${2:-}" "${3:-20}" "$base_root" "${slot:-${person:+person/$person}}${pair:+pair/$pair}"
}

# --- slots: take any free one, list them -----------------------------------------------------
slots_py() {  # take OWNER MIN | list: the per-slot leases, under each slot's own lock
  python3 -I -c '
import fcntl, json, os, sys, time
base, n, sub, owner, minutes = sys.argv[1], int(sys.argv[2]), sys.argv[3], sys.argv[4], min(int(sys.argv[5]), 120)
LOG_BASE = base
'"$lease_log_py"'
# "built": no cold slot; "own": a renewal only (the Data floor); "nocold": no room on the Data volume for a cold build
# (the disk cap): a built slot, else one whose test tree is built (test-dd), never a cold one; exit 4 when it passed over a
# free cold slot or one the disk cap holds, so slot-take can say why.
mode, CAP = sys.argv[6], sys.argv[7]
def read(i):
    d = os.path.join(base, "slots", str(i), "lease"); os.makedirs(d, exist_ok=True)
    lock = open(os.path.join(d, "lock"), "w"); fcntl.flock(lock, fcntl.LOCK_EX)
    path = os.path.join(d, "owner.json")
    try: cur = json.load(open(path))
    except Exception: cur = {}
    return lock, path, cur if cur.get("until", 0) > time.time() else {}
if sub == "list":
    for i in range(1, n + 1):
        lock, path, cur = read(i); lock.close()
        st = os.path.join(base, "slots", str(i), "state.json")
        try: base_sha = json.load(open(st)).get("base", "")[:12]
        except Exception: base_sha = "not up"
        held = "%s until %s" % (cur["owner"], time.strftime("%H:%MZ", time.gmtime(cur["until"]))) if cur else "free"
        print("%d\t%s\t%s" % (i, base_sha or "not up", held))
    sys.exit(0)
if not owner: sys.exit("ios-live: slot take needs an owner")
def built(i):
    try: return bool(json.load(open(os.path.join(base, "slots", str(i), "state.json"))).get("base"))
    except Exception: return False
# Your own slot first, so a second take renews it rather than holding two; then a free slot whose own DerivedData is
# built at its base (the warm keeper keeps one or two per host at the tip), so a swap is ~16 s; then a free slot that is
# up (the app cache brings every free slot up at the tip; its first swap builds its DerivedData); then any free slot.
tested = lambda i: os.path.isdir(os.path.join(base, "slots", str(i), "test-dd"))
def warm(i):  # built, and its own DerivedData was built at that base (dd_base) and is there: a swap there is incremental
    if not os.path.isdir(os.path.join(base, "slots", str(i), "dd")): return False  # a trim took it
    try: st = json.load(open(os.path.join(base, "slots", str(i), "state.json")))
    except Exception: return False
    return bool(st.get("base")) and st.get("dd_base") == st.get("base")
# An up or swap that outlives its lease still builds in the slot, under its drive lock: no one is given that slot until it
# ends (it would finish into the slot of the next owner, whose own up would replace it).
def driven(i):
    try: fd = os.open(os.path.join(base, "slots", str(i), "lease", "drive.lock"), os.O_RDWR)
    except OSError: return False
    try: fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB); return False
    except OSError: return True
    finally: os.close(fd)
passed = False
for pick in {"own": ("own",), "built": ("own", "warm", "built"), "nocold": ("own", "warm", "built", "tested")}.get(mode, ("own", "warm", "built", "free")):
    for i in range(1, n + 1):
        if pick == "warm" and not warm(i): continue
        if pick == "built" and not built(i): continue
        if pick == "tested" and (built(i) or not tested(i)):
            if not built(i) and not passed:
                l, _, c = read(i); l.close(); passed = not c or c.get("owner") == CAP
            continue
        lock, path, cur = read(i)
        if mode == "nocold" and pick != "own" and cur.get("owner") == CAP: passed = True
        if (cur.get("owner") == owner) if pick == "own" else not cur and not driven(i):
            now = int(time.time())
            try: old = json.load(open(path))
            except Exception: old = {}
            if not cur and old.get("owner"):
                log("expired", str(i), old["owner"], ts=old.get("until"), since=old.get("since"))
            new = {"owner": owner, "since": cur.get("since", now), "until": now + 60 * minutes}
            json.dump(new, open(path + ".tmp", "w")); os.replace(path + ".tmp", path)
            log("renew" if cur else "take", str(i), owner, until=new["until"], since=new["since"], pick=pick)
            print(i); sys.exit(0)
        lock.close()
sys.exit(4 if passed else 3)
' "$base_root" "$slot_count" "${1:-}" "${2:-}" "${3:-20}" "${4:-}" "$cap_owner"
}

# --- checkout, toolchain, device ---------------------------------------------------------------
# pick_xcode: match the installed CoreSimulator.framework version when xcode-select lags behind it.
# On macOS hosts where xcode-select lags behind CoreSimulator.framework (2026-12-05), bare
# EXPECTED_VERSION=1051.55) while CoreSimulator.framework was 1174.21 (Xcode_27.2), so every bare
# `xcrun simctl` triggered `xcodebuild -runFirstLaunch` and hung supervise-host.sh for 23-78 min.
pick_xcode() {
  [[ -n "${DEVELOPER_DIR:-}" ]] && return 0
  local d cur exp cand cexp
  d="$(xcode-select -p 2>/dev/null || true)"
  local cs_plist="${IOS_LIVE_CORESIM_PLIST:-/Library/Developer/PrivateFrameworks/CoreSimulator.framework/Versions/A/Resources/Info.plist}"
  if [[ -n "$d" && -f "$cs_plist" && -x /usr/libexec/PlistBuddy ]]; then
    cur="$(/usr/libexec/PlistBuddy -c "Print :CFBundleVersion" "$cs_plist" 2>/dev/null || true)"
    exp="$(sed -n 's/^EXPECTED_VERSION="\([^"]*\)".*/\1/p' "$d/usr/bin/simctl" 2>/dev/null | head -n 1 || true)"
    if [[ -n "$cur" && -n "$exp" && "$exp" != "$cur" ]]; then
      for cand in ${IOS_LIVE_XCODE_APPS:-/Applications/Xcode*.app}; do
        cand="$cand/Contents/Developer"
        [[ -f "$cand/usr/bin/simctl" ]] || continue
        cexp="$(sed -n 's/^EXPECTED_VERSION="\([^"]*\)".*/\1/p' "$cand/usr/bin/simctl" 2>/dev/null | head -n 1 || true)"
        if [[ "$cexp" == "$cur" ]]; then
          d="$cand"
          break
        fi
      done
    fi
  fi
  [[ -z "$d" ]] || { DEVELOPER_DIR="$d"; export DEVELOPER_DIR; }
}

# sim_boot_and_wait SET UDID [BOOT_TIMEOUT_S] [WAIT_TIMEOUT_S]: serialize iOS simulator boots across
# all callers on this host (ios-live and cmux-build-fleet CI steps share CMUX_IOS_SIM_BOOT_LOCK_DIR, default "/tmp/cmux-ios-sim-boot.d").
# A fresh iOS simulator boot spawns ~245 processes (~200 runnable simultaneously); 4-5 concurrent
# boots on a 14-core Mac Mini drove load past 900 and stretched 15 s boots past 12 min
# (14-core macOS simulator hosts, 2026-12-05). Releases once bootstatus -b returns.
sim_boot_and_wait() {
  pick_xcode
  local set_dir="${1:-}" udid="${2:?}" boot_to="${3:-0}" wait_to="${4:-0}"
  local slots="${CMUX_IOS_SIM_BOOT_SLOTS:-1}"
  [[ "$slots" =~ ^[1-9][0-9]?$ ]] || slots=1
  python3 -I - "${CMUX_IOS_SIM_BOOT_LOCK_DIR:-/tmp/cmux-ios-sim-boot.d}" "$slots" "${CMUX_IOS_SIM_BOOT_WAIT_S:-300}" "$set_dir" "$udid" "$boot_to" "$wait_to" <<'PYBOOT'
import fcntl, os, subprocess, sys, time
lock_dir, slots, lock_wait = sys.argv[1], int(sys.argv[2]), float(sys.argv[3])
set_dir, udid = sys.argv[4], sys.argv[5]
boot_to = float(sys.argv[6]) if float(sys.argv[6]) > 0 else None
wait_to = float(sys.argv[7]) if float(sys.argv[7]) > 0 else None
old_umask = os.umask(0)
try:
    os.makedirs(lock_dir, mode=0o1777, exist_ok=True)
    try: os.chmod(lock_dir, 0o1777)
    except OSError: pass
finally:
    os.umask(old_umask)
t0 = time.monotonic()
held = None
warned = False
while held is None:
    for i in range(1, slots + 1):
        path = os.path.join(lock_dir, f"boot.{i}.lock")
        old_u = os.umask(0)
        try:
            fd = os.open(path, os.O_RDWR | os.O_CREAT, 0o666)
        except OSError:
            continue
        finally:
            os.umask(old_u)
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            held = fd
            break
        except OSError:
            os.close(fd)
    if held is not None:
        break
    if time.monotonic() - t0 >= lock_wait:
        sys.stderr.write(f"ios-live: sim boot lock wait exceeded {int(lock_wait)}s; proceeding\n")
        sys.stderr.flush()
        break
    if not warned:
        sys.stderr.write(f"ios-live: waiting for host simulator boot slot (max {slots} concurrent)\n")
        sys.stderr.flush()
        warned = True
    time.sleep(1.0)
base = ["xcrun", "simctl"] + (["--set", set_dir] if set_dir else [])
rc = 0
try:
    try:
        subprocess.run(base + ["boot", udid], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=boot_to)
    except subprocess.TimeoutExpired:
        pass
    try:
        rc = subprocess.run(base + ["bootstatus", udid, "-b"], stdout=subprocess.DEVNULL, timeout=wait_to).returncode
    except subprocess.TimeoutExpired:
        rc = 124
finally:
    if held is not None:
        try: os.close(held)
        except OSError: pass
sys.exit(rc)
PYBOOT
}

# ensure_axe: `axe` on PATH, the host's own when it has one, else the pinned release under tools_root.
ensure_axe() {
  command -v axe >/dev/null 2>&1 && return 0
  local d="$tools_root/axe-$axe_version" tmp
  if [[ ! -x "$d/axe" ]]; then
    tmp="$(mktemp -d "$tools_root/.axe.XXXXXX")"
    curl -fsSL --retry 3 -o "$tmp/axe.tgz" \
      "https://github.com/cameroncooke/AXe/releases/download/v$axe_version/AXe-macOS-v$axe_version-universal.tar.gz" \
      && [[ "$(shasum -a 256 "$tmp/axe.tgz" | cut -d' ' -f1)" == "$axe_sha256" ]] \
      && mkdir "$tmp/x" && tar -xzf "$tmp/axe.tgz" -C "$tmp/x" && [[ -x "$tmp/x/axe" ]] \
      || { rm -rf "$tmp"; die "AXe $axe_version fetch failed (or its checksum differs)"; }
    mv "$tmp/x" "$d" 2>/dev/null; rm -rf "$tmp"
    [[ -x "$d/axe" ]] || die "no axe binary at $d/axe"
  fi
  export PATH="$d:$PATH"
}
# AXe reads only CoreSimulator's default device set, and every slot's and pair's phone lives in its own set (sims):
# `axe tap --udid` answered "No simulator with UDID" for every one of them, so `ios-live pair tap|tree|type` reached no
# pair (2026-12-06, ovn-75989). devset.dylib, inserted into an ad-hoc signed copy of the pinned axe (no hardened
# runtime, so dyld honours the insert), answers CoreSimulator's -[SimServiceContext defaultDeviceSetWithError:] with the
# set AXE_DEVICE_SET names. Taps, typing and the accessibility tree are AXe's own: HID events to the simulator, no
# window, no focus. Built on the host at first use (clang, a few seconds), kept per source and AXe version.
axe_devset_m() {
  cat <<'DEVSET_M'
// axe-devset (scripts/ios-live/host.sh): AXe against a simulator in a custom device set (AXE_DEVICE_SET=DIR).
#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#include <dlfcn.h>
#include <stdio.h>

static IMP origDefault, origWithPath;

static NSString *wanted(void) {
  NSString *p = NSProcessInfo.processInfo.environment[@"AXE_DEVICE_SET"];
  return p.length ? p : nil;
}

static id devsetDefault(id self, SEL _cmd, NSError **err) {
  NSString *p = wanted();
  if (p) return ((id (*)(id, SEL, NSString *, NSError **))origWithPath)(self, @selector(deviceSetWithPath:error:), p, err);
  return ((id (*)(id, SEL, NSError **))origDefault)(self, _cmd, err);
}

static id devsetWithPath(id self, SEL _cmd, NSString *path, NSError **err) {
  NSString *p = wanted();
  if (p && [path.stringByStandardizingPath hasSuffix:@"Library/Developer/CoreSimulator/Devices"]) path = p;
  return ((id (*)(id, SEL, NSString *, NSError **))origWithPath)(self, _cmd, path, err);
}

__attribute__((constructor)) static void axe_devset_init(void) {
  if (!wanted()) return;
  dlopen("/Library/Developer/PrivateFrameworks/CoreSimulator.framework/CoreSimulator", RTLD_NOW | RTLD_GLOBAL);
  Class c = NSClassFromString(@"SimServiceContext");
  if (!c) { fprintf(stderr, "axe-devset: no SimServiceContext\n"); return; }
  Method a = class_getInstanceMethod(c, @selector(defaultDeviceSetWithError:));
  Method b = class_getInstanceMethod(c, @selector(deviceSetWithPath:error:));
  if (!a || !b) { fprintf(stderr, "axe-devset: CoreSimulator lacks the device set methods\n"); return; }
  origWithPath = method_setImplementation(b, (IMP)devsetWithPath);
  origDefault = method_setImplementation(a, (IMP)devsetDefault);
}
DEVSET_M
}
# ensure_axe_set: axe_set_dir = the device-set AXe (devset.dylib beside a signed copy of the pinned axe), built when absent.
axe_set_dir=""
ensure_axe_set() {
  local pinned="$tools_root/axe-$axe_version" key tmp
  key="$(axe_devset_m | shasum -a 256 | cut -c1-12)"
  axe_set_dir="$tools_root/axe-devset-$axe_version-$key"
  [[ -x "$axe_set_dir/axe" && -s "$axe_set_dir/devset.dylib" ]] && return 0
  [[ ! -e "$axe_set_dir" ]] || rm -rf "$axe_set_dir"  # a half-made copy: every axe_set would fail in dyld on it
  # The pinned release, not a host's own axe on PATH: the copy is re-signed, and its Frameworks are linked from beside it.
  if [[ ! -x "$pinned/axe" ]]; then (PATH="/usr/bin:/bin:/usr/sbin:/sbin"; ensure_axe) || die "no pinned AXe $axe_version"; fi
  pick_xcode
  tmp="$(mktemp -d "$tools_root/.axe-devset.XXXXXX")"
  axe_devset_m >"$tmp/devset.m"
  if xcrun clang -arch arm64 -arch x86_64 -dynamiclib -fobjc-arc -framework Foundation -o "$tmp/devset.dylib" "$tmp/devset.m" >"$tmp/build.log" 2>&1 \
    && codesign --force --sign - "$tmp/devset.dylib" >>"$tmp/build.log" 2>&1 \
    && cp "$pinned/axe" "$tmp/axe" && codesign --force --sign - "$tmp/axe" >>"$tmp/build.log" 2>&1 \
    && ln -s "$pinned/Frameworks" "$tmp/Frameworks" && ln -s "$pinned/AXe_AXe.bundle" "$tmp/AXe_AXe.bundle"; then
    # rename(2): fails on a finished copy a concurrent build put there first (the same), where mv would nest this one in it
    python3 -I -c 'import os, sys; os.rename(sys.argv[1], sys.argv[2])' "$tmp" "$axe_set_dir" 2>/dev/null || rm -rf "$tmp"
  else
    cat "$tmp/build.log" >&2; rm -rf "$tmp"; die "building the device-set AXe (devset.dylib) failed (above)"
  fi
  [[ -x "$axe_set_dir/axe" ]] || die "no device-set AXe at $axe_set_dir"
}
# keep_pair_runtimes: glaeda-disk's pressure pass, on a mini no CI simulator job reaches (every pair host), deletes each
# simulator runtime no booted simulator uses (its pressure_sim_runtimes rule), and it reads only the default device set:
# a pair's phone, booted in the pair's own set, does not count. It deleted the runtime under running pairs, an hour
# after each phone booted (cmux29 2026-12-06: iOS 27.2 at 22:16Z, 27.0 at 00:41Z; cmux27 three times on 12-06; cmux25
# four runtimes on 12-04). This turns the rule off in the host's disk policy; its other rules still run.
keep_pair_runtimes() {
  local policy="$HOME/.config/glaeda/disk-policy.json"
  [[ -f "$policy" || -x "$HOME/.local/bin/glaeda-disk" || -x "$HOME/.local/bin/cmux-disk" ]] || return 0
  python3 -I - "$policy" <<'PY'
import json, os, stat, sys, tempfile
p = sys.argv[1]
mode = 0o600
try:
    with open(p) as f:
        doc = json.load(f)
    mode = stat.S_IMODE(os.stat(p).st_mode)
except FileNotFoundError:
    doc = {}
except ValueError:
    sys.exit("ios-live: %s is not JSON; pressure_sim_runtimes left as is" % p)
if not isinstance(doc, dict):
    sys.exit("ios-live: %s is not a JSON object; pressure_sim_runtimes left as is" % p)
if doc.get("pressure_sim_runtimes") is False:
    sys.exit(0)
doc["pressure_sim_runtimes"] = False
os.makedirs(os.path.dirname(p), exist_ok=True)
fd, tmp = tempfile.mkstemp(dir=os.path.dirname(p), prefix=".disk-policy.ios-live.")
with os.fdopen(fd, "w") as f:
    json.dump(doc, f, indent=2)
    f.write("\n")
os.chmod(tmp, mode)
os.replace(tmp, p)
print("ios-live: %s: pressure_sim_runtimes false (glaeda-disk keeps a pair phone's runtime under pressure)" % p,
      file=sys.stderr)
PY
}
# axe_set AXE_ARGS...: AXe against this slot's or pair's phone (its own set), as `axe` takes them (tap, type, swipe, describe-ui).
axe_set() {
  ensure_axe_set
  AXE_DEVICE_SET="$sims" DYLD_INSERT_LIBRARIES="$axe_set_dir/devset.dylib" "$axe_set_dir/axe" "$@"
}
# axe_shim FILE PLAIN SET: FILE runs AXe for a step whose phone is in a device set of its own. The set is SET when it
# holds the --udid device, else the step's set under its TMPDIR (cmux-next-ios-sim.sh sim_set_dir); with neither, or
# no --udid, PLAIN runs as it is.
axe_shim() {
  cat >"$1" <<AXE_SHIM
#!/bin/bash
udid=""; prev=""
for a in "\$@"; do [[ "\$prev" != --udid ]] || udid="\$a"; prev="\$a"; done
set_dir=""
if [[ -n "\$udid" ]]; then
  for d in $(printf %q "$3") "\${CMUX_CI_SIM_SET_ROOT:-\${TMPDIR:-/tmp}}"/cmux-ios-sim-sims.*; do
    [[ -d "\$d/\$udid" ]] && { set_dir="\$d"; break; }
  done
fi
[[ -n "\$set_dir" ]] || exec $(printf %q "$2") "\$@"
AXE_DEVICE_SET="\$set_dir" DYLD_INSERT_LIBRARIES=$(printf %q "$axe_set_dir/devset.dylib") exec $(printf %q "$axe_set_dir/axe") "\$@"
AXE_SHIM
  chmod +x "$1"
}
ensure_xcodegen() {
  local d="$tools_root/xcodegen-$xcodegen_version"
  xcodegen="$d/xcodegen/bin/xcodegen"
  [[ -x "$xcodegen" ]] && return 0
  # Fetched beside the final folder and renamed in, so a failed or concurrent download leaves no half tree.
  local tmp; tmp="$(mktemp -d "$tools_root/.xcodegen.XXXXXX")"
  bash "$src/scripts/ci/fetch-xcodegen.sh" "$xcodegen_version" "$xcodegen_sha256" "$tmp" >/dev/null \
    || { rm -rf "$tmp"; die "xcodegen fetch failed"; }
  mv "$tmp" "$d" 2>/dev/null || rm -rf "$tmp"
  [[ -x "$xcodegen" ]] || die "no xcodegen binary at $xcodegen"
}

# index_lock_clear: $src/.git/index.lock that a git which died left behind is removed, and said; nothing outside $src.
# A lock with a live git working in $src (its cwd there, or $src in its arguments), or one younger than
# IOS_LIVE_INDEX_LOCK_STALE_S (300 s), is never removed: the caller stops with the reason instead.
index_lock_clear() {
  local lock="$src/.git/index.lock" stale="${IOS_LIVE_INDEX_LOCK_STALE_S:-300}" seen
  [[ -e "$lock" || -L "$lock" ]] || return 0
  seen="$(python3 -I -c 'import os, subprocess, sys, time
lock, raw = sys.argv[1], sys.argv[2]
src = os.path.realpath(raw)
def cwd(pid):
    try: return os.path.realpath(os.readlink("/proc/%s/cwd" % pid))
    except OSError: pass
    try: out = subprocess.run(["lsof", "-a", "-d", "cwd", "-p", pid, "-Fn"], capture_output=True, text=True, timeout=20).stdout
    except Exception: return ""
    return next((os.path.realpath(l[1:]) for l in out.splitlines() if l.startswith("n")), "")
busy = []
for line in subprocess.run(["ps", "-A", "-o", "pid=", "-o", "command="], capture_output=True, text=True, check=True).stdout.splitlines():
    pid, _, cmd = line.strip().partition(" ")
    name = os.path.basename(cmd.split(" ", 1)[0]) if cmd.strip() else ""
    if name != "git" and not name.startswith("git-"): continue
    c = cwd(pid)
    if raw in cmd or src in cmd or c == src or c.startswith(src + "/"): busy.append(pid)
print("busy " + ",".join(busy) if busy else "age %d" % max(0, time.time() - os.lstat(lock).st_mtime))' "$lock" "$src")" \
    || die "$lock exists and its git processes could not be listed; nothing was checked out"
  case "$seen" in
    busy\ *) die "a git process (pid ${seen#busy }) is working in $src and holds $lock; nothing was checked out, try again when it ends" ;;
    age\ *) (( ${seen#age } >= stale )) \
      || die "$lock is ${seen#age } s old with no git process in $src; one under $stale s is left alone, nothing was checked out: try again then" ;;
    *) die "$lock exists and its age could not be read; nothing was checked out" ;;
  esac
  rm -f "$lock" || die "could not remove the stale $lock"
  echo "ios-live: removed the stale $lock (${seen#age } s old, no git process in $src)" >&2
}
# commit_here DIR REF: REF's commit sha in DIR from the objects DIR already has; it never fetches. In a partial clone a
# plain `rev-parse "$sha^{commit}"` (or `cat-file -e`, or `show $sha:path`) of a commit it lacks makes git fetch it from
# the promisor remote with no haves, potentially transferring its entire commit and tree history. A miss is fetched
# by name instead (checkout below), allowing git to negotiate with this clone's existing commits.
commit_here() {
  GIT_NO_LAZY_FETCH=1 git -C "$1" rev-parse -q --verify "$2^{commit}" 2>/dev/null
}

# src_at SHA: $src's HEAD is SHA, or the caller stops. What a receipt (state.json base) names is read from the tree.
src_at() {
  local have
  have="$(git -C "$src" rev-parse -q --verify HEAD 2>/dev/null)" || have=""
  [[ -n "$have" && "$have" == "$1" ]] || die "$src is at ${have:-no commit}, not ${1:-the commit asked for}; nothing built from it is recorded"
}

# checkout BASE [PATCH]: src at BASE (fetched when absent) plus PATCH; prints the full sha of src's HEAD.
# Callers read it in a command substitution, where bash drops `set -e`: a git step that failed went on to the next
# line. aws-m4pro-8 pair 1 (2026-12-14): `git checkout` stopped on an index.lock a dead git had left, this still
# printed the sha asked for, and pair-up built the commit that was there and recorded the other. So every step that
# moves the tree stops here by name, and the sha printed is HEAD's.
checkout() {
  local ref="$1" patch="${2:-}" sha
  if [[ ! -d "$src/.git" ]]; then
    # Borrowed only when full: a blobless mirror has no blobs to lend, and the clone could not fetch them.
    if [[ -d "$mirror" && -z "$(git -C "$mirror" config --get-regexp '^(extensions\.partialclone|remote\..*\.promisor)$' 2>/dev/null)" ]]; then
      git clone -q --shared --no-checkout "$mirror" "$src" \
        || die "git clone of $mirror into $src failed"  # objects/info/alternates: no copy, no GitHub
    else
      git clone -q --filter=blob:none --no-checkout "$repo_url" "$src" || die "git clone of $repo_url into $src failed"
    fi
  fi
  index_lock_clear
  # The tip by name (`origin/$branch`) is fetched first: the clone's last copy of it resolved without a fetch, so a
  # pair at "the tip" was built at whatever the tip was days ago (aws-m4pro-7, 2026-12-01: 6470c206, before --hold).
  if [[ "$ref" == "origin/$branch" ]]; then
    git -C "$src" fetch --no-recurse-submodules -q origin "$branch" || true
    # A host mirror that stopped fetching still answers with its old tip (cmux11s-mac-mini, 2026-12-01: its LAN source
    # was down from 14:40Z, and its pair rebuilt a tip that no longer compiled): when GitHub's tip differs, from GitHub.
    # GitHub not answering (the tip read or its fetch) is said, never read as no tip; the build then goes on from this
    # checkout's origin/$branch.
    local gh_tip
    gh_tip="$(set -o pipefail; GIT_TERMINAL_PROMPT=0 git -c http.lowSpeedLimit=1000 -c http.lowSpeedTime=30 ls-remote "$repo_url" "refs/heads/$branch" | cut -f1)" \
      || { echo "ios-live: GitHub did not answer for the tip of $branch; building this checkout's origin/$branch, which may lag" >&2; gh_tip=""; }
    if [[ -n "$gh_tip" && "$gh_tip" != "$(git -C "$src" rev-parse -q --verify "origin/$branch" 2>/dev/null)" ]]; then
      GIT_TERMINAL_PROMPT=0 git -C "$src" fetch --no-recurse-submodules -q "$repo_url" "+refs/heads/$branch:refs/remotes/origin/$branch" \
        || echo "ios-live: could not fetch $branch's tip ${gh_tip:0:12} from GitHub; building this checkout's origin/$branch, which may lag" >&2
    fi
  fi
  if ! sha="$(commit_here "$src" "$ref")"; then
    git -C "$src" fetch --no-recurse-submodules -q origin "$branch" "$ref" 2>/dev/null || git -C "$src" fetch --no-recurse-submodules -q origin "$branch" || true
    # A head the mirror has not fetched yet (a fresh push) comes from GitHub by URL.
    commit_here "$src" "$ref" >/dev/null \
      || [[ "$(git -C "$src" remote get-url origin)" == "$repo_url" ]] \
      || git -C "$src" -c protocol.version=2 fetch --no-recurse-submodules -q --no-tags "$repo_url" "$ref" 2>/dev/null || true
    sha="$(commit_here "$src" "$ref")" || die "no commit $ref on origin (push it, or use a feat-cmux-next ancestor)"
  fi
  git -C "$src" checkout -q --detach -f "$sha" || die "git checkout of ${sha:0:12} in $src failed; nothing was built"
  # Build products inside the tree survive: the FFI and the generated project.
  git -C "$src" clean -qfd -e cmux-next-ios/CmuxMobileKit/Frameworks -e cmux-next-ios/CmuxMobileApp.xcodeproj \
    -e cmux-next-ios/CmuxMobileKit/Sources/CmuxMobileLinkFFI || die "git clean in $src failed; nothing was built"
  src_at "$sha"
  if [[ -n "$patch" && -s "$patch" ]]; then
    git -C "$src" apply --whitespace=nowarn "$patch" || die "your patch does not apply on $sha"
  fi
  git -C "$src" rev-parse -q --verify HEAD || die "$src has no HEAD after its checkout"
}

# --- the FFI cache and build slots (both at the top of this file) ------------------------------------------------------
# ffi_cache_env: CMUX_CI_CACHE_DIR for scripts/ci/ios_ffi_cache.py when the caller named none, and no job identity, so
# this host only reads the fleet's store: export and the key claim need a step's CI_JOB_DIR and CMUX_CI_JOB_ID.
fleet_cache_dirs="${IOS_LIVE_FLEET_CACHE_DIRS:-/Volumes/ephemeral0/cmux-ci/fleet-worker/cache/cmux-ci /Users/Shared/cmux-build-fleet/cache/cmux-ci}"
ffi_cache_env() {
  unset CI_JOB_DIR CMUX_CI_JOB_ID CMUX_CI_COMPONENT_EARLY
  [[ -z "${CMUX_CI_CACHE_DIR:-}" ]] || return 0
  local d
  for d in $fleet_cache_dirs; do
    if [[ -d "$d" && -w "$d" ]]; then export CMUX_CI_CACHE_DIR="$d"; return 0; fi
  done
  mkdir -p "$base_root/cache" && export CMUX_CI_CACHE_DIR="$base_root/cache"
}

build_slot_count() {
  local n="${IOS_LIVE_BUILD_SLOTS:-$(host_own build_slots)}"
  if [[ -z "$n" ]]; then
    n="$(sysctl -n hw.ncpu 2>/dev/null || getconf _NPROCESSORS_ONLN 2>/dev/null || echo 4)"
    n=$(( n / 4 )); (( n >= 1 )) || n=1
  fi
  [[ "$n" =~ ^[1-9][0-9]?$ ]] || die "bad IOS_LIVE_BUILD_SLOTS $n"
  echo "$n"
}
# build_slot_py MODE LOCK_DIR N WAIT_FILE [--say=FILE] ...: exec a build holding the first free LOCK_DIR/build.I.lock
# (I in 1..N), which the build and its children inherit, as with_lock's flock.
#   run LABEL LOG CMD...      CMD is a build; its stdout and stderr go to LOG (- leaves them alone).
#   shim SHIM_DIR TOOL ARG... TOOL (xcodebuild, cargo) from PATH after SHIM_DIR; only a build action takes a slot.
# A caller that holds a slot (IOS_LIVE_BUILD_SLOT, set for the build) takes no second one. With every slot held it says
# so once (stderr, and FILE), keeps WAIT_FILE.waiting.PID while it waits, polls every IOS_LIVE_BUILD_POLL s (5), then
# appends "START_MS END_MS" of its wait to WAIT_FILE. The holder of slot I is in LOCK_DIR/build.I.holder.
# Warm prep builds (IOS_LIVE_WARM=1, the warm keeper's _warm-one) give way to real ones: a warm build runs at nice 10 or
# more and leads its own process group; it takes no slot while a real build waits (LOCK_DIR/build.want.PID, kept by a
# real build until it has a slot); and a real build that finds every slot held stops a warm build holding one (SIGTERM
# to its group, SIGKILL after IOS_LIVE_PREEMPT_KILL_S, default 60), then takes that slot. The warm keeper builds again
# at a later tick. cmux13s-mac-mini (1 build slot), 2026-12-06: a warm test tree build held the only slot for about
# 65 min (xcodebuild pid 53034 from 14:13Z) while a pair swap and another agent's build-for-testing waited.
build_slot_py='
import fcntl, json, os, signal, socket, sys, time
mode, lock_dir, n, wait_file, args = sys.argv[1], sys.argv[2], int(sys.argv[3]), sys.argv[4], sys.argv[5:]
say = args.pop(0)[len("--say="):] if args and args[0].startswith("--say=") else ""
XCODE_BUILDS = {"build", "build-for-testing", "test", "archive", "analyze", "install", "installsrc", "docbuild"}
XCODE_NO_BUILD = {"clean", "test-without-building"}
# Flags that take no value: the word after one is an action. After any other flag the word is its value.
XCODE_PLAIN = {"-quiet", "-verbose", "-json", "-alltargets", "-allowProvisioningUpdates",
               "-allowProvisioningDeviceRegistration", "-parallelizeTargets", "-hideShellScriptEnvironment",
               "-skipMacroValidation", "-skipPackagePluginValidation", "-disableAutomaticPackageResolution",
               "-onlyUsePackageVersionsFromResolvedFile", "-skipUnavailableActions", "-showBuildTimingSummary"}
# Invocations that build nothing; any other xcodebuild with no action builds (its default action).
XCODE_MODES = {"-version", "-list", "-showsdks", "-showBuildSettings", "-showdestinations", "-showTestPlans",
               "-resolvePackageDependencies", "-exportArchive", "-exportNotarizedApp", "-exportLocalizations",
               "-importLocalizations", "-create-xcframework", "-checkFirstLaunchStatus", "-runFirstLaunch",
               "-downloadPlatform", "-downloadAllPlatforms", "-importPlatform", "-license", "-help", "-usage",
               "-find", "-find-executable", "-find-library", "-showComponent"}
CARGO_BUILDS = {"build", "b", "run", "r", "rustc", "test", "t", "bench", "check", "c", "clippy", "doc", "d", "install"}
CARGO_VALUED = {"-Z", "-C", "--config", "--color", "--manifest-path"}

def builds(tool, a):
    if tool == "xcodebuild":
        words = [w for i, w in enumerate(a) if not w.startswith("-") and "=" not in w
                 and (i == 0 or not a[i - 1].startswith("-") or a[i - 1] in XCODE_PLAIN)]
        if any(w in XCODE_BUILDS for w in words):
            return True
        return not any(w in XCODE_NO_BUILD for w in words) and not any(w in XCODE_MODES for w in a)
    i = 0
    while i < len(a):
        if a[i] in CARGO_VALUED:
            i += 2
        elif a[i].startswith(("-", "+")):
            i += 1
        else:
            return a[i] in CARGO_BUILDS
    return False

log = "-"
if mode == "shim":
    shim_dir, tool, args = os.path.realpath(args[0]), args[1], args[2:]
    exe = next((os.path.join(d, tool) for d in os.environ.get("PATH", "").split(os.pathsep)
                if d and os.path.realpath(d) != shim_dir and os.path.isfile(os.path.join(d, tool))
                and os.access(os.path.join(d, tool), os.X_OK)), None)
    if exe is None:
        sys.exit("ios-live build shim: no %s on PATH after %s" % (tool, shim_dir))
    argv, label = [exe] + args, " ".join([tool] + args)[:160]
    if os.environ.get("IOS_LIVE_BUILD_SLOT") or not builds(tool, args):
        os.execv(exe, argv)
else:
    label, log, argv = args[0], args[1], args[2:]

def redirect():
    if log != "-":
        fd = os.open(log, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o644)
        os.dup2(fd, 1); os.dup2(fd, 2); os.close(fd)

if os.environ.get("IOS_LIVE_BUILD_SLOT"):
    redirect(); os.execvp(argv[0], argv)

warm = os.environ.get("IOS_LIVE_WARM") == "1"
kill_after = float(os.environ.get("IOS_LIVE_PREEMPT_KILL_S") or 60)

def tell(line):
    sys.stderr.write(line); sys.stderr.flush()
    if say:
        with open(say, "a") as f: f.write(line)

def alive(pid):
    try: os.kill(pid, 0)
    except ProcessLookupError: return False
    except PermissionError: return True
    return True

def real_waiting():  # a real build waits for a slot (its build.want.PID, the process alive); stale files go
    try: names = os.listdir(lock_dir)
    except OSError: return False
    for name in names:
        if not name.startswith("build.want."): continue
        try: pid = int(name[len("build.want."):])
        except ValueError: continue
        if alive(pid): return True
        try: os.remove(os.path.join(lock_dir, name))
        except OSError: pass
    return False

stopped = {}
def preempt():  # every slot held: stop the warm builds holding one (their records name them; a warm one leads its group)
    for i in range(1, n + 1):
        try:
            with open(os.path.join(lock_dir, "build.%d.holder" % i)) as f: h = json.load(f)
            pid = int(h["pid"])
        except Exception: continue
        if h.get("warm") is not True or pid <= 1 or pid == os.getpid() or not alive(pid): continue
        try:
            if os.getpgid(pid) != pid: continue
            if pid not in stopped:
                os.killpg(pid, signal.SIGTERM); stopped[pid] = time.time()
                tell("ios-live: stopped the warm prep build holding build slot %d (pid %d: %s): a real build comes first; %s\n"
                     % (i, pid, h.get("label", "?"), label))
            elif stopped[pid] and time.time() - stopped[pid] >= kill_after:
                os.killpg(pid, signal.SIGKILL); stopped[pid] = 0
        except OSError: pass

def gone(signum, frame):
    raise SystemExit(128 + signum)
for s in (signal.SIGTERM, signal.SIGHUP, signal.SIGINT):
    signal.signal(s, gone)
os.makedirs(lock_dir, exist_ok=True)
poll = float(os.environ.get("IOS_LIVE_BUILD_POLL") or 5)
t0, marker, held, want = time.time(), None, None, None
try:
    if not warm:
        want = os.path.join(lock_dir, "build.want.%d" % os.getpid())
        open(want, "w").close()
    while held is None:
        yielding = warm and real_waiting()
        for i in ([] if yielding else range(1, n + 1)):
            path = os.path.join(lock_dir, "build.%d.lock" % i)
            fd = os.open(path, os.O_RDWR | os.O_CREAT, 0o644)
            try:
                fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except OSError:
                os.close(fd)
                continue
            held = (fd, path, i)
            break
        if held is None:
            if marker is None:
                marker = "%s.waiting.%d" % (wait_file, os.getpid())
                open(marker, "w").close()
                tell("ios-live: waiting for a build slot: %s runs at most %d builds at once (IOS_LIVE_BUILD_SLOTS)%s; %s\n"
                     % (socket.gethostname().split(".")[0], n, ", and a warm build lets a real one go first" if yielding else "",
                        label))
            if not warm:
                preempt()
            time.sleep(poll)
    if marker is not None:
        with open(wait_file, "a") as f:
            f.write("%d %d\n" % (t0 * 1000, time.time() * 1000))
finally:
    for f in (marker, want):
        if f is not None:
            try: os.remove(f)
            except OSError: pass
for s in (signal.SIGTERM, signal.SIGHUP, signal.SIGINT):
    signal.signal(s, signal.SIG_DFL)
if warm:
    try: os.setpriority(os.PRIO_PROCESS, 0, max(10, os.getpriority(os.PRIO_PROCESS, 0)))
    except OSError: pass
    try: os.setpgid(0, 0)
    except OSError: pass
try:
    with open(os.path.join(lock_dir, "build.%d.holder" % held[2]), "w") as f:
        json.dump({"pid": os.getpid(), "warm": warm, "label": label, "since": int(time.time())}, f)
except OSError: pass
os.set_inheritable(held[0], True)
os.environ["IOS_LIVE_BUILD_SLOT"] = held[1]
redirect()
# SILENCE WATCHDOG: the build is a supervised child, not an exec. A build whose log goes quiet for
# IOS_LIVE_SILENCE_S (default 1200 s) is killed and this leg fails with a named stop (exit 124); a bigger
# timeout is not the fix (an xcodebuild sat 18.7 h, 2026-12-12). A leg with no watched log runs unwatched.
import subprocess
watch = log if log != "-" else os.environ.get("IOS_LIVE_SILENCE_FILE", "")
silence = float(os.environ.get("IOS_LIVE_SILENCE_S") or 1200)
if not watch or silence <= 0:
    os.execvp(argv[0], argv)
start = time.time()
child = subprocess.Popen(argv, preexec_fn=os.setpgrp, pass_fds=(held[0],))
def stop_group(sig):
    try: os.killpg(child.pid, sig)
    except OSError: pass
for s in (signal.SIGTERM, signal.SIGHUP, signal.SIGINT):
    signal.signal(s, lambda n, f: stop_group(n))
while child.poll() is None:
    time.sleep(min(10, max(0.05, silence / 4)))
    try: last = max(os.stat(watch).st_mtime, start)
    except OSError: last = start
    if child.poll() is None and time.time() - last > silence:
        sys.stderr.write("ios-live: STOPPED %s: %s quiet for %d s (silence watchdog, IOS_LIVE_SILENCE_S=%d)\n" % (label or "build", watch, time.time() - last, silence))
        stop_group(signal.SIGTERM)
        for _ in range(100):
            if child.poll() is not None: break
            time.sleep(0.1)
        stop_group(signal.SIGKILL)
        child.wait()
        sys.exit(124)
sys.exit(child.returncode if child.returncode >= 0 else 128 - child.returncode)
'
# build_slot_run LABEL LOG CMD...: CMD under a build slot (build_slot_py run); its wait goes to build_wait_file.
build_wait_file="$root/logs/build-wait.ms"
build_slot_run() {
  local n; n="$(build_slot_count)" || exit 1
  python3 -I -c "$build_slot_py" run "$base_root/logs" "$n" "$build_wait_file" "$@"
}
# build_wait_ms FILE: how long the waits in FILE took, overlapping waits counted once (a test run builds two at once).
build_wait_ms() {
  python3 -I -c 'import sys
try: spans = sorted(tuple(int(x) for x in l.split()) for l in open(sys.argv[1]) if len(l.split()) == 2)
except OSError: spans = []
total, end = 0, None
for a, b in spans:
    if end is None or a > end: total += b - a; end = b
    elif b > end: total += b - end; end = b
print(total)' "$1"
}
# build_shims TDIR: TDIR/bin/xcodebuild and TDIR/bin/cargo, first on a test run's PATH: a build action takes a build
# slot (build_slot_py shim); its wait goes to TDIR/build-wait.ms and its line to TDIR/run.log too.
build_shims() {
  local bin="$1/bin" py t n
  py="$(command -v python3)"; n="$(build_slot_count)" || exit 1
  mkdir -p "$bin"
  printf '%s\n' "$build_slot_py" >"$bin/build-slot.py"
  for t in xcodebuild cargo; do
    printf '#!/bin/bash\nIOS_LIVE_SILENCE_FILE=${IOS_LIVE_SILENCE_FILE:-%q} exec %q -I %q shim %q %q %q --say=%q %q %q "$@"\n' \
      "$1/run.log" "$py" "$bin/build-slot.py" "$base_root/logs" "$n" "$1/build-wait.ms" "$1/run.log" "$bin" "$t" >"$bin/$t"
    chmod +x "$bin/$t"
  done
}

# test_proof SUMMARY: why a run that exited 0 proves nothing (printed), or nothing. A step that ran prints its header and
# its build line; a test run, test results from an xcresult with at least one test run; shots, its screens line.
# cmux10s-mac-mini, 2026-12-04 (runs 20261204T140113Z-59596, 20261204T140634Z-6446): a ref whose sim script sourced a
# lib file the commit lacks exited 0 in 1-3 s under /bin/bash 3.2 (a failed `source` under set -e with an EXIT trap
# exits 0), and `ios-live test` reported a pass with no build and no test.
test_proof() { python3 -I -c '
import re, sys
try:
    text = open(sys.argv[1]).read()
except OSError:
    print("the step wrote no SUMMARY.md"); sys.exit(0)
head = re.search(r"^# cmux-next-ios simulator step \((\S+)\)$", text, re.M)
if not head:
    print("SUMMARY.md has no step header, so the step never ran (it says: %s)" % " ".join(text.split())[:120]); sys.exit(0)
if not re.search(r"^- build: \d+ s ", text, re.M):
    print("SUMMARY.md has no build line: nothing was built"); sys.exit(0)
if head.group(1) == "test":
    runs = re.findall(r"^- (CmuxMobileKit tests \(iOS simulator\)|UI tests .*?): exit -?\d+, (.*)$", text, re.M)
    if not runs:
        print("SUMMARY.md has no test results: no xcresult"); sys.exit(0)
    ran = 0
    for name, rest in runs:
        counts = re.match(r"passed (\d+), failed (\d+)", rest)
        if not counts:
            print("%s left no xcresult (%s)" % (name.strip(), rest.split(",")[0])); sys.exit(0)
        ran += int(counts.group(1)) + int(counts.group(2))
    if ran == 0:
        print("0 tests executed"); sys.exit(0)
elif head.group(1) == "shots" and not re.search(r"^- screens: \d+ s$", text, re.M):
    print("SUMMARY.md has no screens line: no screenshot was taken")
' "$1"; }

# The test device: iPhone 17 Pro, unless the run names one (device=NAME) or its scene picks one (appstore=). Named, so
# cmux-next-ios-sim.sh takes the newest runtime that has it: its fallback, the newest runtime's first iPhone, was the
# two-display iPhone Duo on cmux10s-mac-mini (2026-12-04: its newest runtime, iOS 27.2 iPhone19,4, lists only that).
test_device="iPhone,17,Pro"
# device_say DEVICE: "iPhone 17 Pro, iOS 27.2 (24B8117)", the device type and runtime the run gets, by
# scripts/ci/ios_sim_runtime.py of this slot's test tree (else its app checkout); the bare name when neither is there.
# With CMUX_CI_IOS_SIM_RUNTIME (the run's runtime, `ios-live test --runtime BUILD`) it names that runtime, as the step
# picks it; when the host has none of those builds it prints the ones it has and returns 3. Before, it always named the
# newest runtime: a run asked for iOS 26.5 (23F77) said "iOS 27.2 (24B8117)" and booted 26.5 (2026-12-06).
device_say() {
  local py="" d out rc=0
  [[ "$1" != appstore ]] || { echo "the 6.9-inch iPhone the appstore= scene takes${CMUX_CI_IOS_SIM_RUNTIME:+, iOS runtime $CMUX_CI_IOS_SIM_RUNTIME}"; return 0; }
  for d in "$root/test-src" "$root/src"; do
    if [[ -f "$d/scripts/ci/ios_sim_runtime.py" ]]; then py="$d/scripts/ci/ios_sim_runtime.py"; break; fi
  done
  if [[ -n "$py" ]]; then
    out="$(bounded 30 xcrun simctl list -j runtimes devicetypes 2>/dev/null | python3 -I -c '
import importlib.util, json, os, re, sys
spec = importlib.util.spec_from_file_location("ios_sim_runtime", sys.argv[1])
m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
listing = json.load(sys.stdin)
declared = [b for b in re.split(r"[\s,]+", os.environ.get("CMUX_CI_IOS_SIM_RUNTIME", "").strip()) if b]
ios = [x for x in listing.get("runtimes", []) if x.get("isAvailable") and x.get("platform") == "iOS"]
if declared and not any(x.get("buildversion") in declared for x in ios):
    have = ", ".join("%s (%s)" % (x.get("name", x.get("identifier")), x.get("buildversion")) for x in ios) or "none"
    print("iOS runtime %s is not on this host; it has %s" % (" or ".join(declared), have)); sys.exit(3)
rt, _, name = m.select(listing, declared, sys.argv[2])
r = next(x for x in listing["runtimes"] if x["identifier"] == rt)
print("%s, %s (%s)" % (name, r.get("name", rt), r.get("buildversion", "?")))' "$py" "$1" 2>/dev/null)" || rc=$?
    [[ "$rc" != 3 ]] || { echo "$out"; return 3; }
    [[ "$rc" != 0 || -z "$out" ]] || { echo "$out"; return 0; }
  fi
  echo "${1//,/ }${CMUX_CI_IOS_SIM_RUNTIME:+, iOS runtime $CMUX_CI_IOS_SIM_RUNTIME}"
}

# The Rust FFI is the slow part (about 5 min cold). It is rebuilt only when its inputs change: from
# the fleet's FFI cache when this host has it, else by cargo; a host with no Rust iOS targets
# (a laptop) gets it copied in with `ios-live ffi-sync`.
ffi_stamp() { git -C "$src" ls-files -s cmux-next-ios/rust | git hash-object --stdin; git -C "$src" diff HEAD -- cmux-next-ios/rust | git hash-object --stdin; }
build_ffi() {
  [[ -x "${CARGO_HOME:-$HOME/.cargo}/bin/rustup" ]] && PATH="${CARGO_HOME:-$HOME/.cargo}/bin:$PATH"
  # A fleet Mac's rustup is Homebrew's (cmux33, 2026-11-29: ~/.cargo/bin empty), and a reach command's PATH has no
  # /opt/homebrew/bin, so a cache miss died with "this host has no rustup". Appended, as cmux-next-ios-sim.sh does.
  command -v rustup >/dev/null 2>&1 || PATH="$PATH:/opt/homebrew/bin:/usr/local/bin"
  local stamp xcf="$src/cmux-next-ios/CmuxMobileKit/Frameworks/CmuxMobileLinkFFI.xcframework"
  stamp="$(ffi_stamp | tr '\n' '-')"
  # An FFI build runs in the cache's warm cargo targets (ffi_cache_env), so the checkout's own (about 9 GiB) is left over.
  rm -rf "$src/cmux-next-ios/rust/target"
  if [[ -f "$xcf/Info.plist" && "$(cat "$root/ffi.stamp" 2>/dev/null)" == "$stamp" ]]; then ffi_how=unchanged; return 0; fi
  if [[ -f "$base_root/ffi/synced" ]]; then  # copied in by `ios-live ffi-sync` (a host with no Rust iOS targets)
    mkdir -p "$src/cmux-next-ios/CmuxMobileKit"
    rsync -a "$base_root/ffi/Frameworks" "$base_root/ffi/Sources" "$src/cmux-next-ios/CmuxMobileKit/"
    ffi_how="synced from $(cat "$base_root/ffi/synced")"; echo "$stamp" >"$root/ffi.stamp"; return 0
  fi
  ffi_cache_env
  # The key as the fleet's steps make it, so this host restores their builds: cmux-next-ios-sim.sh names the workspace's
  # pinned toolchain (RUSTUP_TOOLCHAIN is one of the key's inputs; the FFI's own rust-toolchain.toml pins the same).
  if [[ -z "${RUSTUP_TOOLCHAIN:-}" && -f "$src/cmux-tui/rust-toolchain.toml" ]]; then
    local pin; pin="$(sed -n 's/^channel *= *"\(.*\)".*/\1/p' "$src/cmux-tui/rust-toolchain.toml" | head -n 1)"
    [[ -z "$pin" ]] || export RUSTUP_TOOLCHAIN="$pin"
  fi
  local key=""
  key="$(cd "$src" && python3 -I scripts/ci/ios_ffi_cache.py key "$src" "$root/logs/ffi-inputs.json" 2>/dev/null)" || key=""
  if [[ "$key" =~ ^[0-9a-f]{64}$ ]] && (cd "$src" && python3 -I scripts/ci/ios_ffi_cache.py restore "$src" "$key" "$root/logs/ffi-inputs.json") >"$root/logs/ffi-cache.log" 2>&1 \
    && [[ -f "$xcf/Info.plist" ]]; then
    ffi_how="cache hit $(grep -h '^ios-ffi cache: hit' "$root/logs/ffi-cache.log" | tail -n 1 | sed 's/^ios-ffi cache: hit //')"
  elif command -v rustup >/dev/null 2>&1; then
    # A miss builds as the simulator CI step does (scripts/ci/cmux-next-ios-sim.sh):
    # build-xcframework.sh adds the iOS targets the workspace's pinned toolchain lacks, the build
    # runs in a warm cargo target dir of the cache under a build slot, and the result
    # is stored under its key so the next run on this host restores it.
    local rc_file="$root/logs/ffi-build.rc" rc=0
    rm -f "$rc_file"
    (cd "$src" && JOBS="$jobs" build_slot_run "the FFI build" "$root/logs/ffi.log" python3 -I scripts/ci/ios_ffi_cache.py build \
      "$src" "$rc_file" bash cmux-next-ios/rust/scripts/build-xcframework.sh) || rc=$?
    [[ -f "$rc_file" ]] && rc="$(cat "$rc_file")"
    [[ "$rc" == 0 ]] || { tail -40 "$root/logs/ffi.log"; die "FFI build failed (log $root/logs/ffi.log)"; }
    ffi_how=built
    if [[ "$key" =~ ^[0-9a-f]{64}$ ]]; then
      (cd "$src" && python3 -I scripts/ci/ios_ffi_cache.py probe "$root/logs/ffi-inputs.json" "$root/logs/ffi-tip.json" \
        && python3 -I scripts/ci/ios_ffi_cache.py store "$src" "$root/logs/ffi-inputs.json" "$root/logs/ffi-tip.json") \
        >>"$root/logs/ffi-cache.log" 2>&1 && ffi_how="built, stored ${key:0:12}" \
        || echo "ios-live: storing the FFI build in the cache failed (log $root/logs/ffi-cache.log); built anyway" >&2
    fi
  else
    die "the Rust FFI changed, the FFI cache has no build of it and this host has no rustup: ios-live ffi-sync FROM_HOST (a fleet host that built it)"
  fi
  echo "$stamp" >"$root/ffi.stamp"
}

project_stamp() { git -C "$src" hash-object cmux-next-ios/project.yml; { git -C "$src" ls-files cmux-next-ios/App; git -C "$src" ls-files -o --exclude-standard cmux-next-ios/App; } | git hash-object --stdin; }
gen_project() {
  local stamp; stamp="$(project_stamp | tr '\n' '-')"
  if [[ -d "$src/cmux-next-ios/CmuxMobileApp.xcodeproj" && "$(cat "$root/project.stamp" 2>/dev/null)" == "$stamp" ]]; then gen_how=unchanged; return 0; fi
  (cd "$src/cmux-next-ios" && "$xcodegen" generate -q) >"$root/logs/xcodegen.log" 2>&1 || { cat "$root/logs/xcodegen.log"; die "xcodegen failed"; }
  echo "$stamp" >"$root/project.stamp"; gen_how=generated
}

# Live code needs both the script and an app that starts its watcher (CmuxLiveCode's LiveCodeRedraw). cmux#73277 put
# the iPhone app back to 2026-11-22 and left the script: every `up` built live code, the app launched and never watched
# (ios-sim.sh run: "did not start watching ... in 10 s"), so no slot came up. Without the watcher the slot builds plain.
has_live_code() {
  [[ -f "$src/scripts/live-code/ios-sim.sh" ]] || return 1
  grep -rqs --include='*.swift' -e 'LiveCodeRedraw' "$src/cmux-next-ios/App" "$src/cmux-next-ios/CmuxMobileKit/Sources"
}

# A slot keeps its DerivedData across bases, and Xcode keys an explicit .pcm by its compile arguments without checking
# its input headers: when a binary target's pin moves (same header path, same arguments) the old .pcm is reused and
# clang refuses it. cmux11s-mac-mini slot 2, 2026-12-04: the GhosttyNextKit pin moved (d4b0f4a7; ghostty.h 89704 ->
# 91746 bytes, both dated 1980-01-01 as the release zip has them) and every `ios-live up` there failed for 12 h on
# "ghostty.h has been modified since the module file .../SwiftExplicitPrecompiledModules/GhosttyNextKit-*.pcm was
# built". A build killed mid-write or a full disk leaves "is not a valid module file". The signs and the folders are
# the fleet worker's (hq build-fleet/cmd/worker/step_warm_modules.go): the modules without XCBuildData would leave
# scans the build database still lists.
stale_module_sign="has been modified since the (module|precompiled) file '|Failed to query serialized dependencies at '|fatal error: module file '[^']*' not found|error reading dependency file '|is not a valid module file"
stale_module_paths=(ModuleCache.noindex Build/Intermediates.noindex/ExplicitPrecompiledModules
  Build/Intermediates.noindex/SwiftExplicitPrecompiledModules Build/Intermediates.noindex/XCBuildData)
# healing_build DD LABEL LOG CMD...: build_slot_run LABEL LOG CMD. When CMD fails on stale modules in the DerivedData
# DD, their folders are set aside (moved, then removed), one stderr line says so, the first try's log is kept as
# LOG's .first.log, and CMD runs once more. The live code build's LOG holds only its error lines: the xcodebuild log
# it names ("xcodebuild failed (log FILE)") is read too.
healing_build() {
  local dd="$1" label="$2" log="$3" rc=0 named sign aside p moved=()
  shift 3
  build_slot_run "$label" "$log" "$@" || rc=$?
  (( rc != 0 )) || return 0
  named="$(sed -n 's/.*xcodebuild failed (log \(.*\))$/\1/p' "$log" 2>/dev/null | tail -n 1)"
  [[ -f "$named" ]] || named=/dev/null
  sign="$(grep -h -o -m 1 -E "$stale_module_sign" "$log" "$named" 2>/dev/null | head -n 1)" || true
  [[ -n "$sign" ]] || return "$rc"
  aside="$dd.stale-$(date -u +%Y%m%dT%H%M%SZ)-$$"
  for p in "${stale_module_paths[@]}"; do
    [[ -e "$dd/$p" ]] || continue
    mkdir -p "$(dirname "$aside/$p")" && mv "$dd/$p" "$aside/$p" && moved+=("${p##*/}")
  done
  (( ${#moved[@]} > 0 )) || { rm -rf "$aside"; return "$rc"; }
  echo "ios-live: stale precompiled modules ($sign): set aside ${moved[*]} of $dd, building once more" >&2
  rm -rf "$aside"
  mv "$log" "${log%.log}.first.log"
  build_slot_run "$label" "$log" "$@"
}

build_app() {
  local log="$root/logs/build-$(date -u +%Y%m%dT%H%M%SZ).log" tag_settings=()
  # A pair's phone is its Mac's tag's app (dev.cmux.mobile.TAG), a plain build (the live code build takes no tag).
  [[ -z "$pair" ]] || tag_settings=("CMUX_MOBILE_DEV_TAG=.$(pair_tag "$pair")" "CMUX_MOBILE_TAG=.$(pair_tag "$pair")")
  if has_live_code && [[ -z "$pair" ]]; then
    build_kind=live-code
    (cd "$src" && XCODEGEN="$xcodegen" JOBS="$jobs" healing_build "$root/live/dd" "the app build" "$log" bash scripts/live-code/ios-sim.sh build "$root/live" Demo) \
      || { tail -30 "$log"; die "live code build failed (log $log)"; }
    app="$(cat "$root/live/app-path")"
  else
    build_kind=plain
    healing_build "$root/dd" "the app build" "$log" xcodebuild -project "$src/cmux-next-ios/CmuxMobileApp.xcodeproj" -scheme CmuxMobileApp -configuration Demo \
      -destination 'generic/platform=iOS Simulator' -derivedDataPath "$root/dd" -jobs "$jobs" \
      CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY=- DEVELOPMENT_TEAM= ARCHS=arm64 ONLY_ACTIVE_ARCH=YES \
      COMPILER_INDEX_STORE_ENABLE=NO ${tag_settings[@]+"${tag_settings[@]}"} \
      'SWIFT_ACTIVE_COMPILATION_CONDITIONS=$(inherited) DEBUG CMUX_MOBILE_DEMO' build \
      || { grep -E "error:" "$log" | sort -u | head -30 >&2; die "build failed (log $log)"; }
    app="$root/dd/Build/Products/Demo-iphonesimulator/CmuxMobileApp.app"
  fi
  ln -sf "$log" "$root/logs/build-latest.log"
  bundle_id="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$app/Info.plist")"
}

# --- the app cache: one app build per commit per host (the top of this file) ----------------------------------------
# IOS_LIVE_APP_CACHE: 1 (default) an `up` with no patch installs the cached app of its commit, else builds and stores it;
# publish: builds in the slot's own DerivedData anyway (the warm keeper, which keeps that DerivedData at the tip) and
# stores it; only: installs from the cache or fails, never builds (the supervisor's fill); 0: off. Only a plain build
# is stored (a live code build's swift patches need the slot's own build) and never a pair's (its app carries its tag).
app_cache="$base_root/app-cache"
app_cache_mode="${IOS_LIVE_APP_CACHE:-1}"
app_cache_keep="${IOS_LIVE_APP_CACHE_KEEP:-6}"
[[ "$app_cache_mode" =~ ^(0|1|publish|only)$ ]] || { echo "ios-live: bad IOS_LIVE_APP_CACHE $app_cache_mode (0, 1, publish, only)" >&2; exit 1; }
[[ "$app_cache_keep" =~ ^[1-9][0-9]?$ ]] || { echo "ios-live: bad IOS_LIVE_APP_CACHE_KEEP $app_cache_keep" >&2; exit 1; }
# app_cache_xcode: the Xcode build that makes the app (its ProductBuildVersion), part of the cache key.
app_cache_xcode() {
  local plist v=""
  plist="${DEVELOPER_DIR:-$(xcode-select -p)}/../version.plist"
  [[ -f "$plist" ]] && v="$(/usr/libexec/PlistBuddy -c 'Print :ProductBuildVersion' "$plist" 2>/dev/null || true)"
  [[ "$v" =~ ^[A-Za-z0-9.]+$ ]] || v="unknown"
  echo "$v"
}
# app_cache_sha REF: the commit an `up` at REF builds, with no checkout: a full sha as it is, the tip of $branch from
# GitHub (as checkout reads it). Nothing for any other ref, or when GitHub does not answer (git says why on stderr):
# that `up` builds as before.
app_cache_sha() {
  local s=""
  if [[ "$1" =~ ^[0-9a-f]{40}$ ]]; then echo "$1"; return 0; fi
  [[ "$1" == "origin/$branch" ]] || return 0
  s="$(set -o pipefail; GIT_TERMINAL_PROMPT=0 git -c http.lowSpeedLimit=1000 -c http.lowSpeedTime=30 ls-remote "$repo_url" "refs/heads/$branch" | cut -f1)" || s=""
  [[ "$s" =~ ^[0-9a-f]{40}$ ]] && echo "$s"
  return 0
}
# app_cache_entry SHA: the cache's folder for SHA built by this Xcode, when it holds an app.
app_cache_entry() {
  local d; d="$app_cache/$1.$(app_cache_xcode)"
  [[ -f "$d/meta.json" ]] || return 1
  ls "$d"/*.app/Info.plist >/dev/null 2>&1 || return 1
  echo "$d"
}
# app_cache_lock SHA: hold app-cache/SHA.lock on fd 7 (bash keeps it open; python takes the flock on that open file),
# so a second `up` of SHA waits for the slot that is building it, then installs its app. fd 7 is closed for the builds
# and the launch (7>&-), so nothing they leave running keeps it. app_cache_unlock lets go.
app_cache_lock() {
  mkdir -p "$app_cache"
  exec 7>>"$app_cache/$1.lock"
  if ! python3 -I -c 'import fcntl; fcntl.flock(7, fcntl.LOCK_EX | fcntl.LOCK_NB)' 2>/dev/null; then
    echo "ios-live: another slot is building ${1:0:12}; waiting for it, to install its app" >&2
    python3 -I -c 'import fcntl; fcntl.flock(7, fcntl.LOCK_EX)'
  fi
}
app_cache_unlock() { exec 7>&-; }
# app_cache_store SHA: the slot's just-built app ($app) into the cache under SHA (a copy-on-write clone on APFS), then
# only the newest IOS_LIVE_APP_CACHE_KEEP (6) commits kept. A failure only says so: the slot's own build stands.
app_cache_store() {
  local sha="$1" xc d tmp old
  xc="$(app_cache_xcode)"; d="$app_cache/$sha.$xc"
  [[ -d "$d" ]] && return 0
  tmp="$app_cache/.tmp-$sha-$$"
  rm -rf "$tmp"; mkdir -p "$tmp"
  if { cp -c -R "$app" "$tmp/" 2>/dev/null || cp -R "$app" "$tmp/"; } \
    && printf '{"sha": "%s", "xcode": "%s", "built_in": "%s", "at": "%s"}\n' "$sha" "$xc" "$root" "$(date -u +%FT%TZ)" >"$tmp/meta.json" \
    && mv "$tmp" "$d" 2>/dev/null; then
    echo "ios-live: app of ${sha:0:12} stored in the host's app cache ($d)" >&2
  else
    rm -rf "$tmp"; echo "ios-live: storing the app of ${sha:0:12} in the app cache failed; built anyway" >&2
  fi
  # Oldest first past the newest $app_cache_keep. A slot that installed one has its own clone (slot/app), so removing
  # an entry never takes an app away from a slot.
  for old in $(ls -1dt "$app_cache"/*.*/ 2>/dev/null | tail -n "+$((app_cache_keep + 1))"); do
    old="${old%/}"; rm -rf "$old" "${old%.*}.lock"
  done
}
# app_cache_install OWNER KIND SHA DIR T0: the slot's app is DIR's (cloned into slot/app), installed and launched; no
# checkout, FFI or build. state.json says so (app_cache hit, build_ms 0); dd_base stays the slot's own DerivedData's.
app_cache_install() {
  local owner="$1" kind="$2" sha="$3" d="$4" t0="$5" t4 t5 a
  a="$(ls -d "$d"/*.app | head -n 1)"
  rm -rf "$root/app.tmp"; mkdir -p "$root/app.tmp"
  cp -c -R "$a" "$root/app.tmp/" 2>/dev/null || cp -R "$a" "$root/app.tmp/" || die "could not copy the cached app $a"
  rm -rf "$root/app"; mv "$root/app.tmp" "$root/app"
  app="$root/app/$(basename "$a")"; build_kind=plain
  bundle_id="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$app/Info.plist")"
  t4=$(now_ms)
  ensure_device ${slot:+--model} 7>&-; install_and_launch 7>&-; t5=$(now_ms)
  rm -f "$root/current.patch"; rm -rf "$root/live-patches"
  state_set base="$sha" patch=none owner="$owner" udid="$udid" bundle_id="$bundle_id" app="$app" \
    build_kind=plain last_kind="$kind" ffi_how="app cache" gen_how="app cache" app_cache="hit $(basename "$d")" \
    ffi_ms=0 gen_ms=0 build_ms=0 build_wait_ms=0 install_launch_ms=$((t5-t4)) total_ms=$((t5-t0))
  cat "$root/state.json"
}

# sim_create NAME TYPE RUNTIME: `simctl create`, once more after a stale CoreSimulatorService is restarted. A service up
# for days can lose a runtime it still lists as available: every create in a device set says "runtime path not found"
# with the runtime mounted and Ready (cmux25 pair 1, 2026-12-05: this user's service up 4d11h; a restart fixed it).
# Only when no simulator of this user runs (no launchd_sim), so no booted device of another slot or pair goes down.
# The service is signalled through launchd by its job label in this user's domain, never by a name or pattern:
# a pattern also matches any other process whose arguments name the service (the fleet rule lint).
sim_create() {
  local err out
  err="$(mktemp "${TMPDIR:-/tmp}/sim-create.XXXXXX")"  # X's: GNU mktemp (the tests' Linux runner) needs them
  if out="$(simctl create "$@" 2>"$err")"; then rm -f "$err"; printf '%s\n' "$out"; return 0; fi
  cat "$err" >&2
  if ! grep -q "runtime path not found" "$err" || pgrep -u "$(id -u)" -x launchd_sim >/dev/null; then
    rm -f "$err"; die "simctl create $* failed (above)"
  fi
  rm -f "$err"
  ( trap '' PIPE; echo "ios-live: $(date -u +%FT%TZ) simctl create: runtime path not found with no simulator running; restarting this user's CoreSimulatorService and creating again" >&2 ) || true
  launchctl kill SIGTERM "user/$(id -u)/com.apple.CoreSimulator.CoreSimulatorService" || true
  sleep 2
  simctl create "$@"
}
# The model of a slot's or pair's phone: iPhone 17 Pro, the phone Aziz's proofs run on (~/.cmux/ios-next/VERIFY-RULES.md),
# on the newest iOS runtime that has it. Before, the device type was the last iPhone "Pro" (not Max) in simctl's list,
# which was an iPhone 11 Pro on every pair host (2026-12-06: cmux25, 27, 28, 29, 12s and 13s).
device_model="iPhone 17 Pro"
# device_pick: "RUNTIME_ID<TAB>DEVICE_TYPE_ID<TAB>WHAT" for a new device: device_model on the newest available iOS runtime
# that supports it; when none does, the newest runtime's last one-screen iPhone, said on stderr. Fails (rc 3) with no iOS
# runtime. WHAT reads "iPhone 17 Pro, iOS 27.2 (24B8117)".
device_pick() {
  pick_xcode
  bounded 60 xcrun simctl list -j runtimes | python3 -I -c '
import json, sys
want = sys.argv[1]
TWO_DISPLAY = ("iPhone Duo",)  # never a pair phone: its screenshots and layout are their own leg
def version(r): return [int(x) if x.isdigit() else 0 for x in str(r.get("version", "0")).split(".")]
def types(r): return [t for t in r.get("supportedDeviceTypes", []) if t.get("name") and t.get("identifier")]
def what(r, t): return "%s, %s (%s)" % (t["name"], r.get("name", r["identifier"]), r.get("buildversion", "?"))
ios = sorted((r for r in json.load(sys.stdin).get("runtimes", []) if r.get("platform") == "iOS" and r.get("isAvailable")), key=version)
if not ios: sys.exit(3)
for r in reversed(ios):
    t = next((t for t in types(r) if t["name"] == want), None)
    if t:
        if r is not ios[-1]:
            print("ios-live: the newest iOS runtime, %s, has no %s; it is made on %s" % (ios[-1].get("name"), want, r.get("name")), file=sys.stderr)
        print("%s\t%s\t%s" % (r["identifier"], t["identifier"], what(r, t))); sys.exit(0)
r = ios[-1]
phones = [t for t in types(r) if t["name"].startswith("iPhone")]
phones = [t for t in phones if t["name"] not in TWO_DISPLAY] or phones
if not phones: sys.exit(3)
print("ios-live: no iOS runtime here has %s; falling back to %s" % (want, what(r, phones[-1])), file=sys.stderr)
print("%s\t%s\t%s" % (r["identifier"], phones[-1]["identifier"], what(r, phones[-1])))' "$device_model"
}
# ensure_device [--model]: udid = this slot's or pair's device (by name, in its own set), made when there is none, booted.
# --model (an agent slot's rebuild and app cache, and pair-up, which pairs the new phone): first the set's
# devices whose runtime is gone are deleted (cmux29 pair 1's CE16510A after the host lost iOS 27.2, 2026-12-06), and a
# device of another model or runtime than device_pick's (or a second one of the same name) is deleted and made again, so
# every phone moves to the iPhone 17 Pro on the newest runtime at its next build (a pair pairs its new phone again at the
# hold's start). The other commands (shot, tap, tree, video, the hold, pair swap) take the device as it is, a booted one
# first. A person's phone (their sign-in and their Macs' approvals live in it) and the host's default device are never
# made again, whoever asks: --model is ignored there.
ensure_device() {
  local model="" pick="" runtime="" dtype="" what="" u rt ty st keep="" mine=() rows
  [[ "${1:-}" != --model ]] || model=1
  if [[ -n "$person" || -z "$slot$pair" ]]; then model=""; fi
  if [[ -n "$model" ]]; then
    simctl delete unavailable >/dev/null 2>&1 || true  # this set only (simctl is --set "$sims")
    pick="$(device_pick)" || die "no iOS simulator runtime on this host (xcodebuild -downloadPlatform iOS)"
    IFS=$'\t' read -r runtime dtype what < <(printf '%s\n' "$pick")
  fi
  # Every available device of this name, booted first: a runtime that comes back brings its old phone back beside the
  # one made while it was gone (cmux29 pair 1, 2026-12-07: CE16510A on iOS 27.2 again next to 1D4DD6FB on 27.0).
  # A listing that fails stops here: read as "no phone", it would make and boot a second phone of the name.
  rows="$(simctl list devices -j | python3 -I -c '
import json, sys
found = [(d.get("state") != "Booted", rt, d) for rt, devs in json.load(sys.stdin)["devices"].items() for d in devs
         if d["name"] == sys.argv[1] and d.get("isAvailable", True)]
for _, rt, d in sorted(found, key=lambda f: f[0]):
    print("\x1f".join([d["udid"], rt, d.get("deviceTypeIdentifier", ""), d.get("state", "")]))' "$device_name")" \
    || die "simctl list devices failed; $device_name left as it is"
  while IFS=$'\x1f' read -r u rt ty st; do [[ -n "$u" ]] && mine+=("$u"$'\t'"$rt"$'\t'"$ty"); done < <(printf '%s\n' "$rows")
  udid=""
  if [[ -z "$model" ]]; then
    [[ ${#mine[@]} -eq 0 ]] || udid="${mine[0]%%$'\t'*}"
  else
    # The first that is device_pick's model on its runtime stays; every other of this name goes.
    for u in ${mine[@]+"${mine[@]}"}; do
      if [[ -z "$keep" && "${u#*$'\t'}" == "$runtime"$'\t'"$dtype" ]]; then keep="${u%%$'\t'*}"; continue; fi
      IFS=$'\t' read -r u rt ty < <(printf '%s\n' "$u")
      echo "ios-live: $device_name ($u) is ${ty##*.} on ${rt##*.}; deleting it for $what" >&2
      simctl shutdown "$u" >/dev/null 2>&1 || true
      simctl delete "$u" || die "could not delete $device_name ($u)"
    done
    udid="$keep"
  fi
  if [[ -z "$udid" ]]; then
    [[ -n "$pick" ]] || { pick="$(device_pick)" || die "no iOS simulator runtime on this host (xcodebuild -downloadPlatform iOS)"; }
    IFS=$'\t' read -r runtime dtype what < <(printf '%s\n' "$pick")
    udid="$(sim_create "$device_name" "$dtype" "$runtime")"
    echo "ios-live: made $device_name ($udid): $what" >&2
    [[ -z "$pooled" ]] || slim_device
  fi
  if ! simctl list devices | grep -F "$udid" | grep -q Booted; then
    sim_boot_and_wait "$sims" "$udid"
    simctl ui "$udid" appearance dark >/dev/null 2>&1 || true
    keyboard_intro_off
    [[ -z "$pooled" ]] || animations_off
  fi
}

# A slot's device is slimmed once, shut down, before its first boot: the fleet's pinned simslim
# (hq build-fleet sim_slim.go) when this host has it, keeping push and universal links.
simslim_bin=/Users/Shared/cmux-build-fleet/tools/bin/simslim
slim_device() {
  [[ -x "$simslim_bin" ]] || { echo "ios-live: no simslim on this host; $device_name stays stock" >&2; return 0; }
  local profile="$root/simslim-profile.json"
  printf '{"name": "cmux-ios-live", "description": "ios-live slot (scripts/ios-live/host.sh)", "keep": ["com.apple.apsd", "com.apple.swcd"]}\n' >"$profile"
  { "$simslim_bin" --set "$sims" on "$udid" --profile "$profile" && "$simslim_bin" --set "$sims" verify "$udid" --profile "$profile"; } \
    >"$root/logs/simslim.log" 2>&1 || echo "ios-live: simslim failed (log $root/logs/simslim.log); $device_name stays stock" >&2
}

# The keyboard's one-time slide-to-type card ("Speed up your typing") marked shown, so it never covers the keys
# an agent or a UI test taps. The same preference as scripts/ci/lib/ios-sim-keyboard.sh (tests/test_ios_sim_keyboard.py).
keyboard_intro_off() {
  simctl spawn "$udid" defaults write com.apple.keyboard.preferences DidShowContinuousPathIntroduction -bool true >/dev/null 2>&1 || true
}

# Animations off on a slot's device: Reduce Motion, and UIKit's animation speed-up for agents' taps.
animations_off() {
  simctl spawn "$udid" defaults write com.apple.Accessibility ReduceMotionEnabled -bool true >/dev/null 2>&1 || true
  simctl spawn "$udid" defaults write com.apple.UIKit UIAnimationDragCoefficient -float 0.01 >/dev/null 2>&1 || true
}

launch_env_args() {  # the app's launch environment, as KEY=VALUE words
  [[ -f "$root/launch.env" ]] || return 0
  grep -v '^[[:space:]]*\(#\|$\)' "$root/launch.env" || true
}

# signin_export: the host's agent session as SIMCTL_CHILD_CMUX_MOBILE_STACK_REFRESH_TOKEN in this shell's environment
# (never an argument: another user's ps can read arguments, not environments), unless the slot's launch.env names
# a Stack project of its own (a person's production account). A pair's phone also gets its Mac to focus (pair.json).
signin_export() {
  local tok mac
  if [[ -f "$signin_file" ]] && ! grep -q '^CMUX_MOBILE_STACK_' "$root/launch.env" 2>/dev/null; then
    tok="$(python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1])).get("refresh_token",""))' "$signin_file" 2>/dev/null || true)"
    [[ -z "$tok" ]] || export SIMCTL_CHILD_CMUX_MOBILE_STACK_REFRESH_TOKEN="$tok"
  fi
  if [[ -n "$pair" && -f "$root/pair.json" ]]; then
    mac="$(python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1])).get("mac_id",""))' "$root/pair.json" 2>/dev/null || true)"
    [[ -z "$mac" ]] || export SIMCTL_CHILD_CMUX_MOBILE_FOCUS_MAC="$mac"
  fi
}
launch_args=()
install_and_launch() {
  local words=() w
  signin_export
  while IFS= read -r w; do words+=("$w"); done < <(launch_env_args)
  if [[ "$build_kind" == live-code ]]; then
    IOS_SIM_SET="$sims" bash "$src/scripts/live-code/ios-sim.sh" run "$root/live" "$udid" ${words[@]+"${words[@]}"} >"$root/logs/run.log" 2>&1 \
      || { cat "$root/logs/run.log"; die "launch failed"; }
  else
    simctl install "$udid" "$app"
    simctl terminate "$udid" "$bundle_id" >/dev/null 2>&1 || true
    local envs=() setup=()
    for w in ${words[@]+"${words[@]}"}; do envs+=("SIMCTL_CHILD_$w"); done
    # A pair's phone is a fresh install signed in at launch, which drops the plist's setupComplete: without the argument
    # every launch (supervise, swap) opened on setup's intro over the shell (cmux28, cmux13s pairs, 2026-12-05; the
    # pair e2e's SETUP_DONE). First, so a launch argument of the caller's still wins.
    [[ -z "$pair" ]] || setup=(-cmuxMobile.setupComplete YES)
    env ${envs[@]+"${envs[@]}"} xcrun simctl --set "$sims" launch "$udid" "$bundle_id" ${setup[@]+"${setup[@]}"} \
      ${launch_args[@]+"${launch_args[@]}"} >/dev/null
  fi
}

# rebuild OWNER KIND BASE [PATCH]: checkout, FFI, project, build, install, launch, timings.
rebuild() {
  local owner="$1" kind="$2" ref="$3" patch="${4:-}" t0 t1 t2 t3 t4 t5 base digest=none cache_sha="" cached="" cache_how=off
  t0=$(now_ms)
  # The app cache: an `up` with no patch (not a pair's) at a commit this host built already installs that app.
  if [[ "$kind" == up && -z "$patch" && -z "$pair" && "$app_cache_mode" != 0 ]]; then
    cache_sha="$(app_cache_sha "$ref")"
    if [[ -n "$cache_sha" ]]; then
      pick_xcode
      if [[ "$app_cache_mode" != publish ]] && cached="$(app_cache_entry "$cache_sha")"; then
        app_cache_install "$owner" "$kind" "$cache_sha" "$cached" "$t0"; return 0
      fi
      [[ "$app_cache_mode" != only ]] || die "the app cache has no app of ${cache_sha:0:12} (IOS_LIVE_APP_CACHE=only builds nothing)"
      app_cache_lock "$cache_sha"  # a slot building it now: wait for it, then take its app
      if [[ "$app_cache_mode" != publish ]] && cached="$(app_cache_entry "$cache_sha")"; then
        app_cache_unlock; app_cache_install "$owner" "$kind" "$cache_sha" "$cached" "$t0"; return 0
      fi
      ref="$cache_sha"; cache_how=miss
    fi
  fi
  [[ "$app_cache_mode" != only ]] || die "IOS_LIVE_APP_CACHE=only installs only a cached app; nothing to install for ${ref:0:40}"
  base="$(checkout "$ref" "$patch")"
  [[ -n "$patch" && -s "$patch" ]] && digest="$(shasum -a 256 "$patch" | cut -c1-12)"
  pick_xcode; ensure_xcodegen
  : >"$build_wait_file"  # this rebuild's waits for a build slot (build_slot_run), in ffi_ms and build_ms
  t1=$(now_ms); build_ffi 7>&-; t2=$(now_ms); gen_project 7>&-; t3=$(now_ms); build_app 7>&-; t4=$(now_ms)
  if [[ "$kind" == up && -z "$patch" && -z "$pair" && "$app_cache_mode" != 0 && "$build_kind" == plain ]]; then
    app_cache_store "$base"; cache_how=stored
  fi
  [[ -z "$cache_sha" ]] || app_cache_unlock
  rm -rf "$root/app"  # a cached app this slot ran before: it runs its own build now
  ensure_device ${slot:+--model} 7>&-; install_and_launch 7>&-; t5=$(now_ms)
  [[ -n "$patch" && -s "$patch" ]] && cp "$patch" "$root/current.patch" || rm -f "$root/current.patch"
  rm -rf "$root/live-patches"  # the new build has none of the live patches in it
  # dd_base: the commit the slot's own DerivedData was last built at (a take prefers a slot whose dd_base is its base).
  state_set base="$base" patch="$digest" owner="$owner" udid="$udid" bundle_id="$bundle_id" app="$app" \
    build_kind="$build_kind" last_kind="$kind" ffi_how="$ffi_how" gen_how="$gen_how" app_cache="$cache_how" dd_base="$base" \
    ffi_ms=$((t2-t1)) gen_ms=$((t3-t2)) build_ms=$((t4-t3)) build_wait_ms="$(build_wait_ms "$build_wait_file")" \
    install_launch_ms=$((t5-t4)) total_ms=$((t5-t0))
  cat "$root/state.json"
}

abs() { case "$1" in /*) echo "$1" ;; *) echo "$HOME/$1" ;; esac; }

# --- admission and the drive lock ----------------------------------------------------------------
# admit OWNER: may OWNER drive this device? A person slot admits NAME and NAME/* (the person and their
# agents); anything else needs the timed lease.
admit() {
  local owner="${1:-}"
  if [[ -n "$person" ]]; then
    [[ "$owner" == "$person" || "$owner" == "$person/"* ]] && return 0
    die "$device_name is $person's: only $person or $person/* may drive it (you are ${owner:-nobody})"
  fi
  lease holds "$owner"
}

# with_lock wait|try FILE CMD...: exec CMD holding FILE's flock, which CMD and its children inherit and
# which goes with the last of them. `try` exits 75 when someone else holds it.
with_lock() {
  exec python3 -I -c '
import errno, fcntl, os, sys
mode, path, argv = sys.argv[1], sys.argv[2], sys.argv[3:]
fd = os.open(path, os.O_RDWR | os.O_CREAT, 0o644)
try: fcntl.flock(fd, fcntl.LOCK_EX | (fcntl.LOCK_NB if mode == "try" else 0))
except OSError as e:
    if e.errno in (errno.EAGAIN, errno.EWOULDBLOCK, errno.EACCES): sys.exit(75)
    raise
os.set_inheritable(fd, True)
os.environ["IOS_LIVE_LOCKED"] = path
os.execvp(argv[0], argv)' "$@"
}
drive_lock="$root/lease/drive.lock"
self="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/$(basename "${BASH_SOURCE[0]}")"
lock_busy() { python3 -I -c '
import fcntl, os, sys
fd = os.open(sys.argv[1], os.O_RDWR | os.O_CREAT, 0o644)
try: fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
except OSError: sys.exit(0)
sys.exit(1)' "$1"; }

# hold_heal: the hold of a pair whose apps are gone builds the pair again at the tip, detached (pair-start), when nobody
# holds it and no pair-up runs, once per tip: never at the base whose Mac build failed twice (failed_base, pair-up),
# nor again at a tip this heal already tried (heal_base; a pair-up that ends well clears it). Before, only a failed_base
# started a build, so a Mac app that vanished with none waited forever: a pair-up's retry clears mac-dd
# (clear-stale-scheme-build-state.sh) under the running hold, and a pair-up cut short then, or one that fails before
# its Mac build (its FFI build), sets no failed_base (cmux12s-mac-mini pair 1, 2026-12-06: "not built; waiting" from
# 14:20Z for 10 h, with no holder).
hold_heal() {
  local failed tried holder tip
  failed="$(state_get failed_base)"; tried="$(state_get heal_base)"
  holder="$(lease show | python3 -I -c 'import json,sys; print(json.load(sys.stdin).get("owner",""))' 2>/dev/null)" || true
  [[ -z "$holder" ]] && ! lock_busy "$drive_lock" || return 0
  git -C "$src" fetch --no-recurse-submodules -q origin "$branch" || true
  tip="$(git -C "$src" rev-parse -q --verify "origin/$branch^{commit}" 2>/dev/null)" || true
  [[ -n "$tip" && "$tip" != "$failed" && "$tip" != "$tried" ]] || return 0
  echo "$(date -u +%FT%TZ) pair $pair: not built${failed:+ (failed at ${failed:0:12})}; building at the tip ${tip:0:12}"
  state_set heal_base="$tip" >/dev/null
  bash "$self" pair-start
}

# --- live patches that survive a relaunch ---------------------------------------------------------
# A relaunched app runs the code as built: its engine ignores the dylibs already in its live folder.
# Every `swift` patch is the whole change against the base, so the newest one is all there is to
# re-apply. live-patches/ keeps them in order: swift pushes, undo pops, a rebuild clears.
live_patch_top() { ls "$root/live-patches" 2>/dev/null | sort | tail -n 1 | sed "s|^|$root/live-patches/|" | grep . || true; }
live_patch_apply() {  # live_patch_apply PATCH: its Swift files into the running app
  local patch="$1" files=() f
  checkout "$(state_get base)" "$patch" >/dev/null
  while IFS= read -r f; do files+=("$src/$f"); done < <(git -C "$src" diff --name-only HEAD -- 'cmux-next-ios/*.swift')
  [[ ${#files[@]} -gt 0 ]] || die "the patch changes no Swift file of cmux-next-ios"
  for f in "${files[@]}"; do [[ -f "$f" ]] || die "$f is new or deleted: that needs swap"; done
  IOS_SIM_SET="$sims" bash "$src/scripts/live-code/ios-sim.sh" patch "$root/live" "${files[@]}"
}

# --- supervision ------------------------------------------------------------------------------------
# bounded SECS CMD...: CMD, killed after SECS (a wedged CoreSimulator hangs simctl). macOS has no timeout(1).
bounded() { perl -e '$s = shift; $p = fork // die; if (!$p) { exec @ARGV or exit 127 } $SIG{ALRM} = sub { kill "KILL", $p; exit 124 }; alarm $s; waitpid $p, 0; exit($? & 127 ? 128 + ($? & 127) : $? >> 8)' "$@"; }
find_udid() { simctl list devices -j 2>/dev/null | python3 -c '
import json, sys
for devs in json.load(sys.stdin)["devices"].values():
    for d in devs:
        if d["name"] == sys.argv[1] and d.get("isAvailable", True): print(d["udid"], d["state"]); raise SystemExit' "$device_name"; }
device_state() { local u s; read -r u s < <(find_udid) || true; echo "${s:-missing}"; }
# app_running: 0 when this device's app runs, 1 when it does not, 2 when this pass cannot tell (app_unknown says why).
# A simulator app is a process of this Mac whose executable lies in its own device's data folder
# (SIMS/UDID/data/Containers/Bundle/Application/UUID/NAME.app/EXE), so the host's process list shows it at once, and the
# UDID in that path is this device's alone: another slot's or pair's app never counts. Only when the list shows none
# does it ask the device's launchd (`simctl spawn launchctl list`), and a listing that times out or fails is "cannot
# tell", never "not running". That listing alone was the check before supervisor_version 11: it took 22-24 s on cmux29
# (2026-12-06, at load 3 as at load 20), its 20 s bound read as "not running", and supervise relaunched pair 1's running
# app every ~3 min (~130 s each), which blocked every phone leg run on that pair.
# app_name (the built app's NAME.app, from state.json's app) narrows the list to that app; empty, any app counts.
app_running() {
  local mark="/$udid/data/Containers/Bundle/Application/" line rest bundle listing rc=0
  app_unknown=""
  while IFS= read -r line; do
    # In the executable's own path (argv[0], before any space), not in another command's arguments.
    [[ "$line" == /*"$mark"* && "${line%%"$mark"*}" != *" "* ]] || continue
    rest="${line#*"$mark"}"; rest="${rest#*/}"; bundle="${rest%%/*}"
    [[ "$bundle" == *.app && "$rest" == "$bundle"/* ]] || continue
    if [[ -z "${app_name:-}" || "$bundle" == "$app_name" ]]; then return 0; fi
  done < <(ps -A -ww -o command= 2>/dev/null | grep -F -- "$mark")  # grep first: bash reads a pipe a byte at a time
  listing="$(bounded 20 xcrun simctl --set "$sims" spawn "$udid" launchctl list 2>/dev/null)" || rc=$?
  if (( rc != 0 )); then
    app_unknown="no app process, and the device's launchctl list $( ((rc == 124)) && echo "timed out after 20 s" || echo "failed (exit $rc)")"
    return 2
  fi
  awk -v b="UIKitApplication:$bundle_id" 'index($3, b) == 1 && $1 ~ /^[0-9]+$/ { f = 1 } END { exit !f }' < <(printf '%s\n' "$listing")
}
# device_tree: "PID RSS_KB" of this device's launchd_sim and everything under it (every process the
# device runs). Matched by the device's UDID in launchd_sim's arguments, so never another device's.
device_tree() { ps -A -o pid=,ppid=,rss=,command= | python3 -I -c '
import sys
udid, rows = sys.argv[1], [l.split(None, 3) for l in sys.stdin]
rows = [r for r in rows if len(r) >= 3]
tree = {r[0] for r in rows if len(r) == 4 and r[3].split()[0].endswith("/launchd_sim") and udid in r[3]}
grew = True
while grew:
    more = {r[0] for r in rows if r[1] in tree} - tree
    grew = bool(more); tree |= more
for r in rows:
    if r[0] in tree: print(r[0], r[2])' "$udid"; }
device_rss_mb() { device_tree | awk '{ k += $2 } END { printf "%d\n", k / 1024 }'; }
kill_device_tree() {
  local pids; pids="$(device_tree | awk '{print $1}' | tr '\n' ' ')"
  [[ -n "${pids// }" ]] || return 0
  kill -TERM $pids 2>/dev/null || true; sleep 2; kill -KILL $pids 2>/dev/null || true
}
boot_once() {
  sim_boot_and_wait "$sims" "$udid" 90 120 >/dev/null 2>&1 || return 1
  simctl ui "$udid" appearance dark >/dev/null 2>&1 || true
  animations_off
}
# recover_device: Booted again, the gentlest way that works; sets how. Never erases, never touches
# another device, never quits Simulator.
recover_device() {
  pick_xcode
  how=boot; boot_once && return 0
  how="shutdown, boot"; bounded 60 xcrun simctl --set "$sims" shutdown "$udid" >/dev/null 2>&1 || true; boot_once && return 0
  how="killed its launchd_sim, boot"; kill_device_tree
  bounded 60 xcrun simctl --set "$sims" shutdown "$udid" >/dev/null 2>&1 || true; boot_once
}
restart_record() {  # restart_record CAUSE HOW MS RESULT: appended to state.json restarts (the last 20 kept)
  python3 -I -c 'import json, os, sys, time
path = sys.argv[1]
try: s = json.load(open(path))
except Exception: s = {}
r = s.get("restarts") or []
r.append({"at": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()), "cause": sys.argv[2], "how": sys.argv[3], "ms": int(sys.argv[4]), "result": sys.argv[5]})
s["restarts"] = r[-20:]
json.dump(s, open(path + ".tmp", "w"), indent=1); os.replace(path + ".tmp", path)' "$root/state.json" "$@"
}
# supervise_one: this slot's device Booted and its app running, its live patches back on. Runs under
# the drive lock (`try`), so it never races a swap. A slot nobody has built yet is left alone.
supervise_one() {
  bundle_id="$(state_get bundle_id)"; [[ -n "$bundle_id" ]] || return 0
  local st cause="" t0 result=ok top running=0
  app_name="$(state_get app)"; app_name="${app_name%/}"; app_name="${app_name##*/}"
  read -r udid st < <(find_udid) || true
  [[ -n "${udid:-}" ]] || { echo "ios-live supervise: $device_name is missing; the next up recreates it" >&2; return 0; }
  t0=$(now_ms); how=""
  if [[ "$st" != Booted ]]; then
    cause="device $st"
    recover_device || result="device did not boot"
  fi
  [[ "$result" != ok ]] || app_running || running=$?
  # Cannot tell (no app process, and the device's listing timed out or failed): no relaunch this pass, the next looks again.
  (( running != 2 )) || echo "ios-live supervise: $(date -u +%FT%TZ) $device_name: cannot tell whether the app runs ($app_unknown); no relaunch this pass"
  if (( running == 1 )); then
    # A pair's hold owns its phone's first launch: a hold that started after supervise_all saw pair.json has moved
    # it aside and stopped the phone (cmux_next_pair_e2e.py quiet_phone), and a launch now pairs the phone before the
    # hold asks, so the hold never sees it pair and starts again (cmux13s-mac-mini pair 1, 2026-12-05).
    [[ -z "$pair" || -f "$root/pair.json" ]] || return 0
    cause="${cause:+$cause; }app not running"
    if ! bounded 120 bash "$self" _launch >"$root/logs/supervise-launch.log" 2>&1; then
      # Booted but no launch: a wedged device. Shut it down, boot, try once more.
      bounded 60 xcrun simctl --set "$sims" shutdown "$udid" >/dev/null 2>&1 || true
      recover_device && bounded 120 bash "$self" _launch >>"$root/logs/supervise-launch.log" 2>&1 \
        || result="launch failed (log $root/logs/supervise-launch.log)"
      how="${how:+$how; }relaunch after a failed launch"
    else
      how="${how:+$how; }relaunch"
    fi
    top="$(live_patch_top)"
    if [[ "$result" == ok && -n "$top" && "$(state_get build_kind)" == live-code ]]; then
      bounded 120 bash "$self" _reapply >>"$root/logs/supervise-launch.log" 2>&1 \
        && how="$how; live patch $(basename "$top") re-applied" || how="$how; live patch NOT re-applied (log $root/logs/supervise-launch.log)"
    fi
  fi
  [[ -n "$cause" ]] || return 0
  local ms=$(( $(now_ms) - t0 ))
  restart_record "$cause" "$how" "$ms" "$result"
  echo "ios-live supervise: $(date -u +%FT%TZ) $device_name: $cause -> $how ($ms ms, $result)"
}

# Every person slot, and every slot someone holds. Each in its own process (its own root) under its own lock. The disk
# cap first: a relaunch on a loaded host can take 40 min (cmux11s-mac-mini, 2026-12-04: 2303611 ms), and the cap must not
# wait behind it (its trim runs detached).
# The pairs' launchd hold runs bin/pair-host.sh, a copy only pair-install wrote, and pair-install runs only after a
# pair-up that built: a copy from before a build fix failed at every tip and so was never replaced (a pair host's
# pair 1 ran its 2026-12-01 copy for 13 days, "not built (failed at ...)" every 5 min). The supervisor is the copy every
# take keeps at the newest supervisor_version, so it puts itself in the keeper's place when the keeper's is older; the
# running hold keeps its open file (a new inode) and its next start, or its heal's pair-start, runs this one.
pair_keeper_sync() {
  local keeper="$base_root/bin/pair-host.sh" v
  [[ -f "$keeper" && "$self" != "$keeper" ]] || return 0
  v="$( { sed -n 's/^supervisor_version=\([0-9]*\).*/\1/p' "$keeper" 2>/dev/null || true; } | head -n 1)"
  (( ${v:-0} < supervisor_version )) || return 0
  cp "$self" "$keeper.tmp" && mv "$keeper.tmp" "$keeper" || { rm -f "$keeper.tmp"; return 0; }
  echo "ios-live supervise: $(date -u +%FT%TZ) pair keeper bin/pair-host.sh: version ${v:-0} -> $supervisor_version (the supervisor's copy)"
}

# The supervisor follows the tip (supervisor_version 15): it was replaced only by a slot-take whose client is newer, so
# a host nobody took kept its copy for days (2026-12-14: no slot host ran 14, merged at 11:44Z, by 23:00Z; one ran 11
# from 2026-12-06), and pair_keeper_sync, which only a 14 runs, never reached its pairs. At most every 5 min it reads
# scripts/ios-live/host.sh at the fleet mirror's tip and, when that copy's supervisor_version is higher than the
# installed one's and it parses (bash -n), puts it in bin/supervise-host.sh (tmp + mv: this pass keeps its open file;
# launchd's next start runs the tip's). No mirror, no tip or an older tip: nothing changes.
supervisor_follow_tip() {
  local bin="$base_root/bin/supervise-host.sh" stamp="$base_root/logs/self-update.stamp" tip v have tmp
  [[ -f "$bin" && -d "$mirror" ]] || return 0
  python3 -I -c 'import os, sys, time
sys.exit(0 if time.time() - os.stat(sys.argv[1]).st_mtime < 300 else 1)' "$stamp" 2>/dev/null && return 0
  touch "$stamp" 2>/dev/null || true
  tip="$(git -C "$mirror" rev-parse -q --verify "refs/heads/$branch^{commit}" 2>/dev/null)" || return 0
  tmp="$bin.tip.$$"
  git -C "$mirror" show "$tip:scripts/ios-live/host.sh" >"$tmp" 2>/dev/null || { rm -f "$tmp"; return 0; }
  v="$( { sed -n 's/^supervisor_version=\([0-9]*\).*/\1/p' "$tmp" 2>/dev/null || true; } | head -n 1)"
  have="$( { sed -n 's/^supervisor_version=\([0-9]*\).*/\1/p' "$bin" 2>/dev/null || true; } | head -n 1)"
  if (( ${v:-0} > ${have:-0} )) && bash -n "$tmp" 2>/dev/null; then
    mv "$tmp" "$bin" || { rm -f "$tmp"; return 0; }
    echo "ios-live supervise: $(date -u +%FT%TZ) supervisor bin/supervise-host.sh: version ${have:-0} -> $v (the tip ${tip:0:12})"
  else
    rm -f "$tmp"
  fi
}

supervise_all() {
  local d n
  supervisor_follow_tip
  pair_keeper_sync
  # The disk cap before each supervise-one too: a relaunch can hold the pass for half an hour, and launchd starts no
  # other pass meanwhile, so holds are renewed and released on time.
  disk_cap_tick
  for d in "$base_root"/people/*/; do
    [[ -f "$d/person.json" ]] || continue
    n="$(basename "$d")"
    disk_cap_tick
    (IOS_LIVE_SLOT="" IOS_LIVE_PERSON="$n" with_lock try "$d/lease/drive.lock" bash "$self" supervise-one) || true
  done
  # A pair's phone, once its hold has paired it (pair.json): the hold owns the Mac app and the first launch.
  for d in "$base_root"/pairs/*/; do
    n="$(basename "$d")"
    [[ "$n" =~ ^[1-9]$ && -f "$d/pair.json" ]] || continue
    disk_cap_tick
    (IOS_LIVE_PERSON="" IOS_LIVE_SLOT="" IOS_LIVE_PAIR="$n" with_lock try "$d/lease/drive.lock" bash "$self" supervise-one) || true
  done
  pick_xcode
  # Held slots stay up. Slots held by the disk cap, or unleased/expired slots above warm_cap_slots,
  # have their idle booted simulators shut down so capped/unleased slots do not accumulate launchd_sim
  # trees for 20+ hours (macOS simulator hosts, 2026-12-05).
  for d in "$base_root"/slots/*/; do
    n="$(basename "$d")"
    [[ "$n" =~ ^[1-9][0-9]?$ ]] || continue
    slot_state="$(python3 -I -c 'import json, sys, time
try: o = json.load(open(sys.argv[1]))
except Exception: print("free"); raise SystemExit
if o.get("until", 0) <= time.time(): print("free")
elif o.get("owner") == sys.argv[2]: print("cap")
else: print("held")' "$d/lease/owner.json" "$cap_owner" 2>/dev/null || echo free)"
    if [[ "$slot_state" != held ]]; then
      if [[ "$slot_state" == cap || "$n" -gt "$warm_cap_slots" ]] && [[ -d "$d/sims" ]]           && pgrep -f "$d/sims/" >/dev/null 2>&1           && ! lock_busy "$d/lease/drive.lock" && ! lock_busy "$d/lease/test.lock"; then
        (IOS_LIVE_PERSON="" IOS_LIVE_SLOT="$n" with_lock try "$d/lease/drive.lock" bash "$self" _shutdown-idle)           && echo "ios-live supervise: $(date -u +%FT%TZ) slot $n ($slot_state): shut down idle simulator" || true
      fi
      continue
    fi
    disk_cap_tick
    (IOS_LIVE_PERSON="" IOS_LIVE_SLOT="$n" with_lock try "$d/lease/drive.lock" bash "$self" supervise-one) || true
  done
  idle_tick
  warm_tick
  fill_tick
}

# --- the disk cap (supervisor_version 6) -----------------------------------------------------------------------------
# The Data floor stops new work only once a host is under it, and a cold slot build that started over it takes 25-50 GiB
# more (src, test-src, test-dd): on 2026-12-04 cmux10s-mac-mini refilled 25 GiB within 30 min of a cleanup, and
# aws-m4pro-1 reached 0 bytes free and its test runs died on ENOSPC. A client older than #74522 also sends warm 6/600
# with every take, which host.conf keeps, so the warm keeper rebuilt up to six slots per tip move. An old client runs
# its own host.sh for slot-take and test-start, so the cap lives in the launchd supervisor (which only a copy with a
# higher supervisor_version replaces), and it acts through what every host.sh honours, the slot's lease/owner.json:
#   - warm_tick keeps at most warm_cap_slots (2) slots warm, at most one start per warm_cap_every (1800) s, whatever
#     host.conf or the env says;
#   - room: how many cold slot builds the volume takes now, (free - floor) / IOS_LIVE_COLD_SLOT_GIB (default 35: a full
#     slot on cmux11s-mac-mini, 2026-12-04, less the FFI target the FFI cache removes), less one for each slot someone
#     took in the last 90 min that is still growing (not up, and no test run of theirs has ended). A warm build starts
#     only with room for one, and this host.sh's slot-take takes a slot that is not up only with room for one;
#   - disk_cap_tick holds free slots under the lease owner ios-live-disk-cap: every free slot while the host is under
#     the floor, else the free slots that are not up beyond the room (the lowest stay open). A take by any host.sh skips
#     a held slot, so an old client gets a built slot or none. A hold lapses after 2 h unless renewed (the cap runs
#     before each slot's supervise-one, so a long pass still renews it), and goes as soon as there is room;
#   - under the floor plus one cold slot the supervisor trims (_disk-trim, in the background, at most every 10 min),
#     until the volume is back over that mark: test runs that ended over 2 h ago with nothing open in them (lsof), then
#     the build products of free slots, the highest slot first: the FFI cargo targets older builds left behind
#     (cmux-next-ios/rust/target, which every build since the FFI cache removes anyway), then pair-e2e's kept Mac
#     DerivedData (test-dd/mac-dd, ~14 GiB, cmux-next-ios-sim.sh), the test tree's host-side cargo target
#     (test-src/cmux-tui/target), then test-dd. Only in a slot that is free (or the cap's own hold) and whose drive and test locks it
#     takes, so no build or run is using it. Never a held slot, a person slot, a checkout or a running app's build;
#   - a slot the cap has held for a day (parked: nobody can take it) gives up the rest first: its app and test DerivedData
#     (dd, test-dd) and its checkouts (test-src, src), which no other phase takes, so slots held for days kept them
#     (2026-12-08). A cold take checks it out again;
#   - then the pairs, each only while the trim takes its drive and test locks (pair_gone, pair_light, pair_floor in
#     disk_py): an abandoned pair's builds, then Index.noindex and SourcePackages kept twice (APFS clones), and only
#     under the floor itself ModuleCache.noindex and Build/Intermediates.noindex. Never a pair's Build/Products,
#     checkout, phone or state (supervisor_version 13).
# However full the volume is, once a day (idle_tick, _disk-trim idle; supervisor_version 18): a slot nobody used for 14 days
# gives up the same four folders. Use is a lease of anyone but the cap and the warm keeper, or a build in the slot, the
# keeper's too: a slot it keeps at the tip stays. So do a held slot, one whose drive or test lock is taken or whose
# simulator runs, and always the slot used last. A checkout with work of its own stays, less its cargo targets: a changed
# file (in a submodule too), a stash, or a commit GitHub does not have (own_work).
# IOS_LIVE_MIN_FREE_GIB=0 turns the cap off with the floor; IOS_LIVE_SUPERVISE=0 leaves the holds and trims off.
disk_py() {  # disk_py room | cap | trim | idle
  python3 -I -c '
import fcntl, filecmp, json, os, stat, subprocess, sys, tempfile, time
base, n, floor, cold, cap, repo_url, sub = sys.argv[1], int(sys.argv[2]), int(sys.argv[3]), int(sys.argv[4]), *sys.argv[5:8]
LOG_BASE = base
'"$lease_log_py"'
now = time.time()
# A hold outlives a supervise pass: one app relaunch held a pass for 38 min on cmux11s-mac-mini (2026-12-04), and a
# 10 min hold lapsed meanwhile. It is renewed once under 90 min is left, and released as soon as there is room.
PENDING_S, HOLD_S, RENEW_S, RUN_AGE_S = 90 * 60, 2 * 3600, 90 * 60, 2 * 3600
PARKED_S = 24 * 3600  # a cap hold this old: the slot is parked, its checkouts and DerivedData only take room
stamp = lambda: time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())
def free_gib():  # df -g as below_floor reads it; None when it says nothing readable (no floor, no cap)
    try:
        v = subprocess.run(["df", "-g", base], capture_output=True, text=True).stdout.splitlines()[1].split()[3]
        return int(v) if v.isdigit() else None
    except Exception: return None
def slot_nums():  # 1..n and every slot folder there is (a client with a higher count made more)
    nums = set(range(1, n + 1))
    try: nums |= {int(x) for x in os.listdir(os.path.join(base, "slots")) if x.isdigit() and x[0] != "0" and int(x) < 100}
    except OSError: pass
    return sorted(nums)
def lease_read(i):  # the slot lease under its lock, as slots_py reads it: (lock, path, live holder or {}, raw)
    d = os.path.join(base, "slots", str(i), "lease"); os.makedirs(d, exist_ok=True)
    lock = open(os.path.join(d, "lock"), "w"); fcntl.flock(lock, fcntl.LOCK_EX)
    path = os.path.join(d, "owner.json")
    try: raw = json.load(open(path))
    except Exception: raw = {}
    return lock, path, raw if raw.get("until", 0) > now else {}, raw
def holder(i):
    lock, _, cur, _ = lease_read(i); lock.close(); return cur
def up(i):  # slots_py built(): the slot has an app build
    try: return bool(json.load(open(os.path.join(base, "slots", str(i), "state.json"))).get("base"))
    except Exception: return False
def warm(i):  # costs little more disk to use: an app build, or a built test tree (most agents only run tests)
    return up(i) or os.path.isdir(os.path.join(base, "slots", str(i), "test-dd"))
def run_ended_since(i, t):  # a test run in slot i ended at or after t (its test tree is built)
    d = os.path.join(base, "slots", str(i), "tests")
    try: names = os.listdir(d)
    except OSError: return False
    for x in names:
        try:
            if os.stat(os.path.join(d, x, "rc")).st_mtime >= t: return True
        except OSError: pass
    return False
def cold_takes():  # (slot, owner, since) of the takes of a cold slot (pick "free") in the last lines of the lease log
    try:
        with open(os.path.join(base, "leases.jsonl"), "rb") as f:
            f.seek(0, 2); at = max(0, f.tell() - (1 << 20)); f.seek(at)
            lines = f.read().decode(errors="replace").splitlines()[1 if at else 0:]  # a cut first line is dropped
    except OSError: return set()
    out = set()
    for x in lines:
        try: e = json.loads(x)
        except ValueError: continue
        if e.get("event") == "take" and e.get("pick") == "free": out.add((str(e.get("slot")), e.get("owner"), e.get("since")))
    return out
def pending():  # slots still growing: taken cold (or by the warm keeper) in the last 90 min, not up, no test run ended since
    colds, k = cold_takes(), 0
    for i in slot_nums():
        cur = holder(i)
        if not cur or cur.get("owner") == cap or up(i) or now - cur.get("since", now) >= PENDING_S: continue
        if (str(i), cur.get("owner"), cur.get("since")) not in colds and cur.get("owner") != "ios-live-warm": continue
        if not run_ended_since(i, cur.get("since", now)): k += 1
    return k
def room(free):  # (cold slot builds the volume takes now, slots still growing)
    if free is None or floor == 0: return 99, 0
    if free < floor: return -1, 0
    if cold == 0: return 99, 0
    p = pending()
    return (free - floor) // cold - p, p
free = free_gib()
if sub == "room":
    r, p = room(free); print(r, "-" if free is None else free, p); sys.exit(0)
if sub == "cap":
    r, p = room(free)
    frees = [i for i in slot_nums() if (lambda c: not c or c.get("owner") == cap)(holder(i))]
    if free is None or floor == 0: hold = set()
    elif r < 0: hold = set(frees)
    else: hold = set([i for i in frees if not warm(i)][max(r, 0):])
    took, let_go = [], []
    for i in slot_nums():
        lock, path, cur, raw = lease_read(i)
        try:
            mine = cur.get("owner") == cap
            if i in hold and (mine or not cur):
                if mine and cur["until"] - now >= RENEW_S: continue
                if not cur and raw.get("owner") and raw.get("owner") != cap:
                    log("expired", str(i), raw["owner"], ts=raw.get("until"), since=raw.get("since"))
                new = {"owner": cap, "since": cur.get("since", int(now)) if mine else int(now), "until": int(now) + HOLD_S}
                json.dump(new, open(path + ".tmp", "w")); os.replace(path + ".tmp", path)
                log("renew" if mine else "take", str(i), cap, until=new["until"], since=new["since"], free_gib=free, room=r)
                if not mine: took.append(i)
            elif mine and i not in hold:
                os.remove(path); log("release", str(i), cap, since=cur.get("since"), free_gib=free, room=r); let_go.append(i)
        finally: lock.close()
    if took or let_go:
        why = ("under the %d GiB floor" % floor) if r < 0 else ("room for %d cold slot build%s of %d GiB over the %d GiB floor%s"
               % (max(r, 0), "" if r == 1 else "s", cold, floor, ", %d still growing" % p if p else ""))
        print("%s disk: Data %s GiB free, %s; holding free slots %s (took %s, released %s)" % (stamp(), free, why,
              ",".join(map(str, sorted(hold))) or "none", ",".join(map(str, took)) or "none", ",".join(map(str, let_go)) or "none"),
              flush=True)
    sys.exit(0)
if sub not in ("trim", "idle"): sys.exit("ios-live: disk_py room|cap|trim|idle")
mark = floor + cold
def say(msg): print("%s trim: %s" % (stamp(), msg), flush=True)
def done():
    f = free_gib(); return f is None or f >= mark
def size_mb(p):
    try: return int(subprocess.run(["du", "-sk", p], capture_output=True, text=True, timeout=600).stdout.split()[0]) // 1024
    except Exception: return -1
def open_by(p):  # why p counts as open ("" when nothing has a file open under it); no answer from lsof counts as open
    try: r = subprocess.run(["lsof", "-t", "+D", p], capture_output=True, text=True, timeout=120)
    except subprocess.TimeoutExpired: return "lsof gave no answer in 120 s"
    except Exception as e: return "no lsof (%s)" % e.__class__.__name__
    if r.stdout.split(): return "open in pid " + ",".join(r.stdout.split()[:5])
    return "" if r.returncode in (0, 1) else "lsof exit %d" % r.returncode
def remove(i, p, what):
    if not os.path.lexists(p): return
    mb = size_mb(p)
    subprocess.run(["rm", "-rf", p], capture_output=True)
    say("slot %d: removed %s (%s MB)" % (i, what, mb if mb >= 0 else "?"))
def in_slot(i, fn):  # fn(slot dir) while the slot is free (or the cap holds it) and nothing builds or runs in it
    s = os.path.join(base, "slots", str(i))
    if not os.path.isdir(s): return
    fds = []
    try:
        for name in ("drive.lock", "test.lock"):
            fd = os.open(os.path.join(s, "lease", name), os.O_RDWR | os.O_CREAT, 0o644); fds.append(fd)
            try: fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except OSError: return
        cur = holder(i)
        if cur and cur.get("owner") != cap: return
        fn(i, s)
    finally:
        for fd in fds: os.close(fd)
def old_runs(i, s):
    t = os.path.join(s, "tests")
    try: names = sorted(os.listdir(t))
    except OSError: return
    for x in names:
        d = os.path.join(t, x)
        try: age = now - os.stat(os.path.join(d, "rc")).st_mtime
        except OSError: continue  # no rc: not finished
        if age < RUN_AGE_S: continue
        why = open_by(d)
        if why: say("slot %d: kept test run %s (ended %.1f h ago): %s" % (i, x, age / 3600, why)); continue
        remove(i, d, "test run %s (ended %.1f h ago)" % (x, age / 3600))
def leftovers(i, s):
    for rel in ("src/cmux-next-ios/rust/target", "test-src/cmux-next-ios/rust/target"): remove(i, os.path.join(s, rel), rel)
def builds(i, s):  # the kept Mac DerivedData of pair-e2e (only a rerun of its tree uses it), the host-side cargo target, then
    # test-dd, which keeps the next test run of a slot warm
    for rel in ("test-dd/mac-dd", "test-src/cmux-tui/target", "test-dd"):
        cur = holder(i)  # a take since in_slot looked (its up and test runs wait for the locks held here) keeps the rest
        if done() or (cur and cur.get("owner") != cap): return
        remove(i, os.path.join(s, rel), rel)
def warm_build(i, s):
    # A cap-held slot has no caller waiting for its warm app. Once the host is below its Data
    # floor, the app DerivedData is regenerable and may be the only reclaimable tree left. Do
    # not remove it while its simulator is alive. The next supervisor pass shuts down idle
    # cap-held simulators, then this phase removes the highest slot first.
    cur = holder(i)
    if not cur or cur.get("owner") != cap or not under_floor(): return
    try:
        sim = subprocess.run(["pgrep", "-f", os.path.join(s, "sims")], capture_output=True, text=True,
                             timeout=10).stdout.split()
    except Exception:
        sim = ["unknown"]
    if sim:
        say("slot %d: kept dd (cap-held under floor; simulator still running)" % i)
        return
    if not done(): remove(i, os.path.join(s, "dd"), "dd (cap-held under floor)")
def parked(i, s):  # a slot the cap has held PARKED_S: nobody can take it, so nothing in it is warm for anyone
    cur = holder(i)
    if not cur or cur.get("owner") != cap or now - cur.get("since", now) < PARKED_S: return
    for rel in ("dd", "test-dd", "test-src", "src"):
        if done(): return
        remove(i, os.path.join(s, rel), "%s (parked %.0f h)" % (rel, (now - cur.get("since", now)) / 3600))
IDLE_S = 14 * 24 * 3600
HEAVY = ("dd", "test-dd", "test-src", "src")
def last_uses():  # slot -> when it was last used: its lease log whole (a slot idle for weeks is far from its end) and its builds
    seen = {}
    try:
        with open(os.path.join(base, "leases.jsonl"), errors="replace") as f:
            for x in f:
                try: e = json.loads(x)
                except ValueError: continue
                if not isinstance(e, dict) or e.get("owner") in (cap, "ios-live-warm") or e.get("event") == "expired": continue
                if isinstance(e.get("ts"), (int, float)): seen[str(e.get("slot"))] = max(seen.get(str(e.get("slot")), 0), e["ts"])
    except OSError: pass
    out = {}
    for i in slot_nums():
        s = os.path.join(base, "slots", str(i)); t = seen.get(str(i), 0)
        for x in ("state.json", "tests") + HEAVY:
            try: t = max(t, os.stat(os.path.join(s, x)).st_mtime)
            except OSError: pass
        if t: out[i] = t
    return out
def git(p, *a, t=300):  # its output; an error or no answer raises
    env = dict(os.environ, GIT_OPTIONAL_LOCKS="0", GIT_NO_LAZY_FETCH="1", GIT_TERMINAL_PROMPT="0",
               GIT_CEILING_DIRECTORIES=os.path.dirname(p))
    return subprocess.run(["git", "-C", p, *a], capture_output=True, text=True, timeout=t, env=env, check=True).stdout
def on_origin(url, sha):  # the repository at url hands out commit sha; asked from an empty one, as here it is there already
    with tempfile.TemporaryDirectory(prefix="ios-live-idle-") as d:
        try:
            git(d, "init", "-q", "--bare", ".")
            git(d, "fetch", "-q", "--depth", "1", "--filter=blob:none", "--no-tags", url, sha, t=120)
            return True
        except Exception: return False
def own_work(p, url, module=False):  # what only the checkout p has, "" for nothing; no answer counts as something
    try:
        k = len(git(p, "status", "--porcelain", "--ignore-submodules=none").splitlines())
        if k: return "%d changed files" % k
        if git(p, "stash", "list").strip(): return "a stash"
        # A slot checks out pull request commits by number, on no remote branch it knows: GitHub is asked for each such tip.
        # The HEAD of a submodule is the commit its parent names (else status says so).
        head = git(p, "rev-parse", "HEAD").strip()
        tips = {} if module else {head: "HEAD"}
        for x in git(p, "for-each-ref", "--format=%(objectname) %(refname)").splitlines():
            sha, ref = x.split(" ", 1)
            if not ref.startswith(("refs/remotes/", "refs/tags/")) and sha != head: tips[sha] = ref
        for sha, ref in tips.items():
            if git(p, "rev-list", "-n", "1", sha, "--not", "--remotes").strip() and not on_origin(url, sha):
                return "commit %s (%s) is not on GitHub" % (sha[:12], ref)
        for x in ([] if module else git(p, "submodule", "status", "--recursive").splitlines()):
            if x[:1] == "-": continue  # never checked out
            sub = os.path.join(p, x[1:].split(" ")[1])
            why = own_work(sub, git(sub, "config", "remote.origin.url").strip(), True)
            if why: return "%s: %s" % (os.path.relpath(sub, p), why)
        return ""
    except Exception as e: return "git gave no answer (%s)" % e.__class__.__name__
def sim_runs(s):  # a simulator of this slot runs, or nobody can say
    try: r = subprocess.run(["pgrep", "-f", os.path.join(s, "sims") + "/"], capture_output=True, text=True, timeout=10)
    except Exception: return True
    return r.returncode != 1
def idle(i, s):
    age = now - used[i]
    have = [rel for rel in HEAVY if os.path.isdir(os.path.join(s, rel))]
    if age < IDLE_S or i == newest or not have: return
    if sim_runs(s): say("slot %d: kept, not used for %.0f days: its simulator runs" % (i, age / 86400)); return
    for rel in have:
        p, what = os.path.join(s, rel), "%s (not used for %.0f days)" % (rel, age / 86400)
        why = own_work(p, repo_url) if rel in ("src", "test-src") else ""
        if not why: remove(i, p, what); continue
        say("slot %d: kept %s: %s" % (i, what, why))
        for t in ("cmux-tui/target", "cmux-next-ios/rust/target"): remove(i, os.path.join(p, t), rel + "/" + t)
if sub == "idle":
    used = last_uses()
    newest = max(used, key=used.get) if used else None
    for i in sorted(used): in_slot(i, idle)
    sys.exit(0)
# Pairs (pairs/N). A pair runs all the time (its launchd agent keeps the hold), so the slot phases above never take
# one, and a host whose only big user was a running pair stayed under its floor while every trim freed nothing. Leo: "we need tohave infinitely sustaining cleanups
# that automatically go ... these need to be on everywhere. there is too much duplication". Only while the pair takes
# its own drive and test locks here (no pair-up build, no test run), and never its running apps (Build/Products), its
# checkout, its phone (sims), its home or its state:
#   - pair_gone: a pair no launchd agent runs whose state is a day old: its DerivedData and cargo targets;
#   - pair_light (under the mark): Index.noindex (no IDE reads it on a host), and each SourcePackages file of mac-dd
#     that is byte for byte the one in dd becomes an APFS clone of it (cp -c), once per built base (about 4 GiB the
#     two builds kept twice);
#   - pair_floor (under the floor itself only, as each costs the next pair build its warm start): ModuleCache.noindex,
#     then Build/Intermediates.noindex, of dd and then mac-dd.
#     Then, a day after the pair was last built, the cargo targets of its checkout: only build caches, no app runs from them.
PAIR_TARGETS = ("src/cmux-tui/target", "src/cmux-next-ios/rust/target", "src/Native/OptChat/optchat-chief/target",
                "src/cmux-tui/crates/cmux-rd-host/target")
CLONE_MIN = 16384
def pair_nums():
    try: return sorted(int(x) for x in os.listdir(os.path.join(base, "pairs")) if x.isdigit() and int(x) < 100)
    except OSError: return []
def premove(p, path, what):
    if not os.path.lexists(path): return
    mb = size_mb(path)
    subprocess.run(["rm", "-rf", path], capture_output=True)
    say("pair %d: removed %s (%s MB)" % (p, what, mb if mb >= 0 else "?"))
def in_pair(p, fn):  # fn(pair, dir) while this pass holds the pair drive and test locks: nothing builds or runs tests in it
    d = os.path.join(base, "pairs", str(p))
    if not os.path.isdir(d): return
    os.makedirs(os.path.join(d, "lease"), exist_ok=True)
    fds = []
    try:
        for name in ("drive.lock", "test.lock"):
            fd = os.open(os.path.join(d, "lease", name), os.O_RDWR | os.O_CREAT, 0o644); fds.append(fd)
            try: fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except OSError: say("pair %d: kept: its %s is held (a build or a test runs)" % (p, name)); return
        fn(p, d)
    finally:
        for fd in fds: os.close(fd)
def under_floor():
    f = free_gib(); return f is not None and f < floor
def pair_gone(p, d):
    if os.path.exists(os.path.join(os.path.expanduser("~"), "Library", "LaunchAgents", "com.cmux.ios-live.pair-%d.plist" % p)): return
    try: age = now - os.stat(os.path.join(d, "state.json")).st_mtime
    except OSError: age = now - os.stat(d).st_mtime
    if age < PARKED_S: return
    for rel in ("mac-dd", "dd", "src/cmux-tui/target", "src/cmux-next-ios/rust/target", "rig-out"):
        if done(): return
        premove(p, os.path.join(d, rel), "%s (no pair agent, idle %.0f h)" % (rel, age / 3600))
def clone_dupes(p, d):
    a, b = os.path.join(d, "dd", "SourcePackages"), os.path.join(d, "mac-dd", "SourcePackages")
    if not (os.path.isdir(a) and os.path.isdir(b)): return
    stamp_file = os.path.join(d, "logs", "spm-clones.base")
    try: key = json.load(open(os.path.join(d, "state.json"))).get("base") or ""
    except Exception: key = ""
    try:
        if key and open(stamp_file).read().strip() == key: return
    except OSError: pass
    n_files = saved = failed = 0
    for top, dirs, files in os.walk(b):
        for f in files:
            dst = os.path.join(top, f); src = os.path.join(a, os.path.relpath(dst, b))
            try: sd, ss = os.lstat(dst), os.lstat(src)
            except OSError: continue
            if not (stat.S_ISREG(sd.st_mode) and stat.S_ISREG(ss.st_mode)) or sd.st_size != ss.st_size \
                    or sd.st_size < CLONE_MIN or (sd.st_dev, sd.st_ino) == (ss.st_dev, ss.st_ino):
                continue
            try:
                if not filecmp.cmp(src, dst, shallow=False): continue
            except OSError: continue
            tmp = dst + ".ios-live-clone"
            if subprocess.run(["cp", "-c", "-p", src, tmp], capture_output=True).returncode != 0:
                failed += 1
                try: os.remove(tmp)
                except OSError: pass
                if failed >= 3 and not n_files: say("pair %d: no APFS clone here (cp -c failed); SourcePackages kept as they are" % p); return
                continue
            os.replace(tmp, dst); n_files += 1; saved += sd.st_size
    say("pair %d: %d SourcePackages files of mac-dd are now APFS clones of dd (%d MB no longer stored twice)" % (p, n_files, saved >> 20))
    if key:
        os.makedirs(os.path.dirname(stamp_file), exist_ok=True)
        with open(stamp_file, "w") as fh: fh.write(key + "\n")
def pair_light(p, d):
    for dd in ("mac-dd", "dd"):
        if done(): return
        premove(p, os.path.join(d, dd, "Index.noindex"), dd + "/Index.noindex")
    if not done(): clone_dupes(p, d)
def pair_floor(p, d):
    for rel in ("dd/ModuleCache.noindex", "mac-dd/ModuleCache.noindex", "dd/Build/Intermediates.noindex",
                "mac-dd/Build/Intermediates.noindex"):
        if not under_floor(): return
        premove(p, os.path.join(d, rel), rel)
    try: age = now - os.stat(os.path.join(d, "state.json")).st_mtime  # every pair-up build writes it
    except OSError: return
    if age < PARKED_S: return
    for rel in PAIR_TARGETS:
        path = os.path.join(d, rel)
        if not under_floor(): return
        if not os.path.isdir(path): continue
        why = open_by(path)
        if why: say("pair %d: kept %s: %s" % (p, rel, why)); continue
        premove(p, path, "%s (under the floor, last built %.0f h ago)" % (rel, age / 3600))
f0 = free_gib()
say("start: Data %s GiB free, under the %d GiB mark (the %d GiB floor and one %d GiB cold slot)" % (f0, mark, floor, cold))
for phase in (old_runs, parked, leftovers, builds, warm_build):
    for i in sorted(slot_nums(), reverse=True):
        if done(): break
        in_slot(i, phase)
for phase in (pair_gone, pair_light, pair_floor):
    for i in pair_nums():
        if done(): break
        in_pair(i, phase)
say("end: Data %s GiB free (was %s)" % (free_gib(), f0))
' "$base_root" "$slot_count" "$min_free" "$cold_gib" "$cap_owner" "$repo_url" "$@"
}

# cap_refuse GROWING WHAT: the disk cap's refusal (no room for a cold slot over the floor), as floor_refuse.
cap_refuse() {
  local g="${1:-0}" more=""; [[ "$g" =~ ^[0-9]+$ ]] || g=0
  (( g == 0 )) || more=" and $cold_gib GiB for each of $g slots still building"
  echo "ios-live: $(hostname -s): Data $data_free GiB free, under the $((min_free + cold_gib * (1 + g))) GiB a cold slot needs (the $min_free GiB floor, $cold_gib GiB to build it$more); $2"
  exit 3
}

# detach LOG CMD...: CMD in its own session (setsid, then a second fork), stdout and stderr to LOG, so it outlives the
# supervisor's tick.
detach() {
  python3 -I -c 'import os, sys
if os.fork(): sys.exit(0)
os.setsid()
if os.fork(): sys.exit(0)
fd = os.open(sys.argv[1], os.O_WRONLY | os.O_CREAT | os.O_APPEND, 0o644)
os.dup2(os.open(os.devnull, os.O_RDONLY), 0); os.dup2(fd, 1); os.dup2(fd, 2)
os.execvp(sys.argv[2], sys.argv[2:])' "$@"
}

# root_security_session: this shell runs in the root Security session, as a Tailscale SSH login does (tailscaled starts
# /usr/bin/login; reach to cmux25 and cmux28 lands there, while cmux12s and cmux13s answer with macOS sshd). The Security
# framework then reads the system preference domain: its default keychain is /Library/Keychains/System.keychain, and the
# user search list a run sets (pair-e2e's RigKeychain, `security ... -d user`) never reaches the run's Mac app. Every
# Keychain write of that app goes to System.keychain and gets errSecWrPerm (-61): "paired phones not saved:
# keychainRefused", so the phone is never trusted past hostd's auth channel (cmux28/2, run 20261205T231944Z-13980).
# IOS_LIVE_TEST_SESSION=gui or here forces the answer.
root_security_session() {
  case "${IOS_LIVE_TEST_SESSION:-}" in gui) return 0 ;; here) return 1 ;; esac
  [[ "$(security default-keychain 2>/dev/null)" == *'"/Library/Keychains/System.keychain"'* ]]
}

# test_gui_job TDIR SELF: the test run (SELF _test-run TDIR) as a one-shot launchd job in the user's GUI domain, so it
# runs in the user's Security session (root_security_session) whatever session called it. It answers once the run has
# written TDIR/pid, as test-start's own fork does. The job gets the caller's environment (its plist, 0600, is deleted
# once launchd has it); it stays loaded after it ends, until test_reap_jobs boots it out.
test_gui_job() {
  python3 -I -c 'import os, plistlib, subprocess, sys, time
tdir, me = sys.argv[1], sys.argv[2]
domain = "gui/%d" % os.getuid()
label = "com.cmux.ios-live.test." + os.path.basename(tdir)
drop = ("TERM", "TERM_PROGRAM", "SHLVL", "_", "PWD", "OLDPWD", "SECURITYSESSIONID", "LaunchInstanceID", "TMUX")
env = {k: v for k, v in os.environ.items()
       if k not in drop and not k.startswith(("SSH_", "XPC_", "__CF"))}
script = "echo $$ >\"$1/pid\" || exit 1; exec bash \"$2\" _test-run \"$1\" </dev/null >>\"$1/run.log\" 2>&1"
job = {"Label": label, "ProgramArguments": ["/bin/bash", "-c", script, "ios-live-test", tdir, me],
       "EnvironmentVariables": env, "WorkingDirectory": os.path.expanduser("~"), "RunAtLoad": True,
       "ProcessType": "Standard"}
path = os.path.join(tdir, "launchd.plist")
with os.fdopen(os.open(path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600), "wb") as f:
    plistlib.dump(job, f)
with open(os.path.join(tdir, "launchd-label"), "w") as f:
    f.write(label + "\n")
r = subprocess.run(["launchctl", "bootstrap", domain, path], capture_output=True, text=True)
os.unlink(path)  # it held the caller environment; launchd keeps its own copy
if r.returncode != 0:
    sys.stderr.write("ios-live: launchctl bootstrap %s failed (%d): %s\n" % (domain, r.returncode, r.stderr.strip()))
    sys.exit(1)
end = time.time() + 30
while time.time() < end:
    try:
        if open(os.path.join(tdir, "pid")).read().strip().isdigit():
            sys.exit(0)
    except OSError:
        pass
    time.sleep(0.2)
subprocess.run(["launchctl", "bootout", domain + "/" + label], capture_output=True)
sys.stderr.write("ios-live: the test run did not start in %s in 30 s\n" % domain)
sys.exit(1)' "$@"
}

# test_reap_jobs: boots out the launchd jobs of this slot's test runs that have ended (test_gui_job): a one-shot job
# stays loaded after its run.
test_reap_jobs() {
  local f t pid label
  for f in "$root"/tests/*/launchd-label; do
    [[ -f "$f" ]] || continue
    t="${f%/launchd-label}"
    pid="$(tr -d '[:space:]' <"$t/pid" 2>/dev/null)" || pid=""
    if [[ ! -f "$t/rc" ]] && [[ "$pid" =~ ^[0-9]+$ ]] && kill -0 "$pid" 2>/dev/null; then continue; fi
    label="$(cat "$f")"
    launchctl bootout "gui/$(id -u)/$label" >/dev/null 2>&1 || true
    rm -f "$f"
  done
}

# disk_cap_tick: the holds, and a trim under the mark (floor + one cold slot), at most one start per 10 min.
disk_cap_tick() {
  [[ "${IOS_LIVE_SUPERVISE:-1}" != 0 && -d "$base_root/slots" && "$min_free" != 0 ]] || return 0
  disk_py cap || true
  below_floor || true
  [[ "$data_free" =~ ^[0-9]+$ ]] && (( data_free < min_free + cold_gib )) || return 0
  python3 -I -c 'import os, sys, time
sys.exit(0 if time.time() - os.stat(sys.argv[1]).st_mtime < 600 else 1)' "$base_root/logs/trim.stamp" 2>/dev/null && return 0
  lock_busy "$base_root/logs/trim.lock" && return 0
  touch "$base_root/logs/trim.stamp"
  echo "$(date -u +%FT%TZ) disk: Data $data_free GiB free, under $((min_free + cold_gib)) GiB; trimming (log $base_root/logs/disk.log)"
  detach "$base_root/logs/disk.log" nice -n 10 bash "$self" _disk-trim
}

# idle_tick: what a slot unused for 14 days still holds, once a day (disk_py idle), however much room there is.
idle_tick() {
  [[ "${IOS_LIVE_SUPERVISE:-1}" != 0 && -d "$base_root/slots" && "$min_free" != 0 ]] || return 0
  python3 -I -c 'import os, sys, time
sys.exit(0 if time.time() - os.stat(sys.argv[1]).st_mtime < 86400 else 1)' "$base_root/logs/idle.stamp" 2>/dev/null && return 0
  lock_busy "$base_root/logs/trim.lock" && return 0
  touch "$base_root/logs/idle.stamp"
  detach "$base_root/logs/disk.log" nice -n 10 bash "$self" _disk-trim idle
}

# warm_tick: keep the first IOS_LIVE_WARM_SLOTS (default 1) slots of this host built at the tip of feat-cmux-next, so
# the next `lease take` gets a slot that swaps in ~16 s instead of a cold FFI and app build (15+ min on a loaded
# host, 2026-11-29). A free slot that is not up, or whose base is behind the tip, is leased to ios-live-warm and
# rebuilt with `up` at nice 10, then `test build` warms its test DerivedData; the lease goes back when it ends.
# One warm build per host at a time, and at most one start per IOS_LIVE_WARM_EVERY seconds (default 1800). The disk cap
# (above) clamps both, whatever host.conf says, to at most warm_cap_slots slots and at least warm_cap_every seconds.
warm_tick() {
  local want="${IOS_LIVE_WARM_SLOTS:-$(host_conf warm_slots)}" every="${IOS_LIVE_WARM_EVERY:-$(host_conf warm_every)}" stamp="$base_root/logs/warm.stamp" n d tip base room
  want="${want:-1}"; every="${every:-1800}"
  [[ "$want" =~ ^[0-9]+$ && "$want" -gt 0 && "$every" =~ ^[0-9]+$ ]] || return 0
  ! member_host || return 0  # no build beside a controller member's secrets (member_host)
  # Only a host that serves slots (an agent took one here), never a person-only or test host.
  [[ "${IOS_LIVE_SUPERVISE:-1}" != 0 && -d "$base_root/slots" ]] || return 0
  local asked="warm_slots=$want warm_every=$every"
  (( want <= warm_cap_slots )) || want=$warm_cap_slots
  (( every >= warm_cap_every )) || every=$warm_cap_every
  # Said once per change of what was asked (logs/warm.clamp), not on every 15 s tick.
  if [[ "$asked" != "warm_slots=$want warm_every=$every" && "$(cat "$base_root/logs/warm.clamp" 2>/dev/null)" != "$asked" ]]; then
    echo "$(date -u +%FT%TZ) warm: host.conf asks $asked; the supervisor keeps $want slots warm, one start per $every s at most" >&2
    echo "$asked" >"$base_root/logs/warm.clamp"
  fi
  # The stamp's age by python, not BSD `stat -f %m`, so the tests read it on Linux too.
  python3 -I -c 'import os, sys, time
sys.exit(0 if time.time() - os.stat(sys.argv[1]).st_mtime < float(sys.argv[2]) else 1)' "$stamp" "$every" 2>/dev/null && return 0
  lock_busy "$base_root/logs/warm.lock" && return 0
  # Under the Data floor, or with no room for one cold slot over it (disk_py room), no warm build starts (each is a
  # checkout, a DerivedData and a test tree). Said at most once per IOS_LIVE_WARM_EVERY: the stamp is touched as for a start.
  local growing=0
  read -r room data_free growing < <(disk_py room) || true
  [[ "$room" =~ ^-?[0-9]+$ ]] || room=99
  if (( room < 1 )); then
    if (( room < 0 )); then
      echo "$(date -u +%FT%TZ) warm: Data $data_free GiB free, under the $min_free GiB floor; no warm build" >&2
    else
      echo "$(date -u +%FT%TZ) warm: $(cap_refuse "$growing" "no warm build" | sed 's/^ios-live: [^:]*: //')" >&2
    fi
    touch "$stamp"; return 0
  fi
  # The mirror's ref, else the remote's; a remote that does not answer is said, never read as no tip.
  tip="$(git -C "$mirror" rev-parse -q --verify "refs/heads/$branch" 2>/dev/null)" \
    || tip="$(set -o pipefail; git ls-remote "$repo_url" "refs/heads/$branch" | cut -f1)" \
    || { echo "$(date -u +%FT%TZ) warm: could not read $branch from $repo_url; no warm build this tick" >&2; return 0; }
  [[ "$tip" =~ ^[0-9a-f]{40}$ ]] || return 0
  for ((n = 1; n <= want && n <= slot_count; n++)); do
    d="$base_root/slots/$n"
    # Its own DerivedData at the tip (dd_base), not only its app: a slot the app cache brought up at the tip still swaps
    # from a cold DerivedData. A state.json older than dd_base reads its base.
    base="$(python3 -I -c 'import json,sys
try: s = json.load(open(sys.argv[1])); print(s.get("dd_base", s.get("base", "")))
except Exception: print("")' "$d/state.json")"
    [[ "$base" == "$tip" ]] && continue
    IOS_LIVE_SLOT="$n" IOS_LIVE_PERSON="" bash "$self" lease take ios-live-warm 120 >/dev/null 2>&1 || continue
    touch "$stamp"
    python3 -I -c 'import os, sys
if os.fork(): sys.exit(0)
os.setsid()
if os.fork(): sys.exit(0)
fd = os.open(sys.argv[1], os.O_WRONLY | os.O_CREAT | os.O_APPEND, 0o644)
os.dup2(os.open(os.devnull, os.O_RDONLY), 0); os.dup2(fd, 1); os.dup2(fd, 2)
os.execvp("bash", ["bash"] + sys.argv[2:])' "$base_root/logs/warm.log" "$self" _warm-one "$n" "$tip"
    return 0
  done
}

# warm_same N TIP: nothing slot N's warm build reads differs between the commit its DerivedData was built at (dd_base)
# and TIP, its test tree was built there too (logs/warm.tested), and the disk trim has removed neither build. Prints
# dd_base. The inputs: the paths the FFI cache
# recorded for the slot's own FFI build (logs/ffi-inputs.json: cmux-next-ios/rust and every path crate cargo names), the
# app, the package folders it takes its local packages from, and the scripts that build it. ffi_outside: the files those
# crates compile in from outside every crate (include_str!, a build script); tests/test_ios_live_warm_same_app.py finds
# them in the sources and fails on one missing here. Compared in the fleet's mirror, so there is no checkout and no
# network. Anything unknown (no mirror, no record, a commit the mirror lacks) is a no.
ffi_outside=(cmux-tui/crates/acpmux/data/protected-folders.json plans/cmux-next/spec-proposals/visuals/design-tokens.json)
warm_same() {
  local d="$base_root/slots/$1" tip="$2" from paths=() p
  [[ "$app_cache_mode" != 0 && -d "$mirror" ]] || return 1
  for p in src dd test-src test-dd; do [[ -d "$d/$p" ]] || return 1; done
  from="$(python3 -I -c 'import json, sys; print(json.load(open(sys.argv[1])).get("dd_base", ""))' "$d/state.json" 2>/dev/null)" || return 1
  [[ "$from" =~ ^[0-9a-f]{40}$ && "$(cat "$d/logs/warm.tested" 2>/dev/null)" == "$from" ]] || return 1
  while IFS= read -r p; do paths+=("$p"); done < <(python3 -I -c 'import json, sys
print("\n".join(json.load(open(sys.argv[1]))["trees"]))' "$d/logs/ffi-inputs.json" 2>/dev/null)
  (( ${#paths[@]} > 0 )) || return 1
  git -C "$mirror" diff --quiet "$from" "$tip" -- "${paths[@]}" "${ffi_outside[@]}" cmux-next-ios Packages/iOS Packages/Shared vendor AppIcon.icon \
    .xcode-version cmux-tui/Cargo.toml cmux-tui/rust-toolchain.toml scripts/ios-live scripts/live-code \
    'scripts/ci/cmux-next-ios*' 'scripts/ci/ios*' >/dev/null 2>&1 || return 1
  echo "$from"
}

# fill_tick (supervisor_version 8): every free slot's iPhone runs the tip, from the app cache. Once the cache holds the
# tip (a slot's `up` or the warm keeper built it), a slot that is free, or that the disk cap holds, and whose base is not
# the tip is brought up at the tip in the background (_fill-one, IOS_LIVE_APP_CACHE=only: no checkout and no build, a
# clone of the app, the device made and booted when it has none, the app installed and launched), one slot at a time
# (logs/fill.lock, log logs/fill.log). A free slot is leased to ios-live-warm meanwhile; a slot the disk cap holds is
# brought up under the cap's own hold (up, it is warm to the cap, which then lets it go). Only over the floor plus
# IOS_LIVE_FILL_GIB (default 3: a device and its installed app). The tip is read at most once a minute (GitHub, else the
# fleet mirror). A slot whose fill failed waits 10 min for the next try. IOS_LIVE_FILL=0 (or fill=0 in host.own.conf): off.
fill_tick() {
  [[ "${IOS_LIVE_SUPERVISE:-1}" != 0 && -d "$base_root/slots" && "$app_cache_mode" != 0 && "$(uname -s)" == Darwin ]] || return 0
  [[ "${IOS_LIVE_FILL:-$(host_own fill)}" != 0 ]] || return 0
  lock_busy "$base_root/logs/fill.lock" && return 0
  local fill_gib="${IOS_LIVE_FILL_GIB:-3}" tipf="$base_root/logs/fill.tip" tip="" n d base who
  [[ "$fill_gib" =~ ^[0-9]{1,4}$ ]] || fill_gib=3
  below_floor && return 0
  if [[ "$data_free" =~ ^[0-9]+$ ]] && (( data_free < min_free + 10#$fill_gib )); then return 0; fi
  if python3 -I -c 'import os, sys, time
sys.exit(0 if time.time() - os.stat(sys.argv[1]).st_mtime < 60 else 1)' "$tipf" 2>/dev/null; then
    tip="$(cat "$tipf" 2>/dev/null)"
  else
    tip="$(app_cache_sha "origin/$branch")"
    [[ -n "$tip" ]] || tip="$(git -C "$mirror" rev-parse -q --verify "refs/heads/$branch" 2>/dev/null)" || tip=""
    echo "$tip" >"$tipf"
  fi
  [[ "$tip" =~ ^[0-9a-f]{40}$ ]] || return 0
  app_cache_entry "$tip" >/dev/null || return 0
  # Only fill unleased slots up to warm_cap_slots; never boot slots held by ios-live-disk-cap
  # or excess slots beyond warm_cap_slots.
  for ((n = 1; n <= warm_cap_slots && n <= slot_count; n++)); do
    d="$base_root/slots/$n"
    base="$(python3 -I -c 'import json,sys
try: print(json.load(open(sys.argv[1])).get("base",""))
except Exception: print("")' "$d/state.json")"
    [[ "$base" == "$tip" ]] && continue
    python3 -I -c 'import os, sys, time
sys.exit(0 if time.time() - os.stat(sys.argv[1]).st_mtime < 600 else 1)' "$d/logs/fill.failed" 2>/dev/null && continue
    who="$(python3 -I -c 'import json, sys, time
try: o = json.load(open(sys.argv[1]))
except Exception: o = {}
print(o.get("owner", "") if o.get("until", 0) > time.time() else "")' "$d/lease/owner.json" 2>/dev/null)"
    [[ -z "$who" ]] || continue
    detach "$base_root/logs/fill.log" bash "$self" _fill-one "$n" "$tip" "ios-live-warm"
    return 0
  done
}

# The launchd agent runs a copy of this script that only supervise-install replaces, so an older
# checkout's host.sh (any call copies its own to bin/host.sh) never takes supervision away.
plist_label=com.cmux.ios-live.supervise
# Raise it with any change the running supervisor must pick up (slot-take installs a higher one; 1: warm keeper,
# 2: Homebrew rustup for its FFI builds, 3: host.conf slot and warm counts, 4: the Data floor stops warm builds,
# 5: warm builds take build slots and the FFI cache, 6: the disk cap: warm counts clamped to 2 and 1800 s whatever
# host.conf says, a warm build only with room for a cold slot over the floor, free slots held while there is none,
# finished runs and free slots' build products trimmed under the floor plus one cold slot, 7: cap holds last 2 h and
# are renewed before each slot's supervise-one, the trim says why it keeps a finished run, 8: the app cache: fill_tick
# brings free slots up at the tip from it, the warm keeper keeps its slots' own DerivedData at the tip, host.own.conf
# build_slots and cold_slot_gib).
# 9: pick_xcode matches CoreSimulator.framework so supervise never triggers Xcode_26.6 -runFirstLaunch,
# host-wide sim boot lock (sim_boot_and_wait) serializes simulator boots, and supervise shuts down idle
# simulators on disk-cap or unleased slots above warm_cap_slots (fill_tick skips disk-cap slots).
# 10: warm builds give way to real ones (_warm-one's legs run as IOS_LIVE_WARM=1 at nice 10; build_slot_py), and the
# disk trim removes pair-e2e's kept Mac DerivedData (test-dd/mac-dd) first.
# 11: app_running reads the app from the host's process list (by the device's UDID in its path), asks the device's
# launchctl only when that shows none, and a listing that times out skips the pass instead of relaunching a live app.
# 14: the pairs' keeper copy (bin/pair-host.sh, which only pair-install wrote) follows this one (pair_keeper_sync): a
# copy from before a fix never builds at the tip, so pair-install never ran again to replace it (a pair host's
# pair 1 ran its 2026-12-01 copy, without submodule_at_gitlink, and failed at every tip until 2026-12-14).
# 15: the supervisor follows the tip (supervisor_follow_tip): it reads this file at the fleet mirror's tip and installs
# itself when that copy's version is higher, so a host nobody takes no longer keeps an old supervisor (and its pairs'
# keeper copies) for days.
# 16: under the floor the disk trim also takes the cargo targets of a running pair last built over a day ago.
# 17: a warm build is skipped when nothing it reads changed since the slot's last one (warm_same).
# 18: a slot nobody used for 14 days gives its builds and checkouts back (idle_tick).
supervisor_version=18
supervise_install() {
  local agents="$HOME/Library/LaunchAgents" plist bin="$base_root/bin/supervise-host.sh" tmp changed=0
  plist="$agents/$plist_label.plist"
  mkdir -p "$agents" "$base_root/bin" "$base_root/logs"
  # A running copy with a higher supervisor_version stays (person-create and pair-install call this too, from any
  # checkout's host.sh): an older client never takes the disk cap away.
  local running_v
  running_v="$( { sed -n 's/^supervisor_version=\([0-9]*\).*/\1/p' "$bin" 2>/dev/null || true; } | head -n 1)"
  if (( ${running_v:-0} > supervisor_version )); then
    echo "supervisor: version $running_v runs, newer than this host.sh's $supervisor_version; kept"
    return 0
  fi
  if ! cmp -s "$self" "$bin"; then cp "$self" "$bin.tmp" && mv "$bin.tmp" "$bin"; changed=1; fi
  tmp="$(mktemp)"
  cat >"$tmp" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>$plist_label</string>
  <key>ProgramArguments</key>
  <array><string>/bin/bash</string><string>$bin</string><string>supervise</string></array>
  <key>EnvironmentVariables</key>
  <dict>
    <key>IOS_LIVE_ROOT</key><string>$base_root</string>
    <key>PATH</key><string>/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin</string>
  </dict>
  <key>StartInterval</key><integer>${IOS_LIVE_SUPERVISE_INTERVAL:-15}</integer>
  <key>RunAtLoad</key><true/>
  <key>ProcessType</key><string>Background</string>
  <key>StandardOutPath</key><string>$base_root/logs/supervise.log</string>
  <key>StandardErrorPath</key><string>$base_root/logs/supervise.log</string>
</dict>
</plist>
PLIST
  if ! cmp -s "$tmp" "$plist"; then mv "$tmp" "$plist"; changed=1; else rm -f "$tmp"; fi
  local domain="gui/$(id -u)"
  if [[ "$changed" == 1 ]] || ! launchctl print "$domain/$plist_label" >/dev/null 2>&1; then
    launchctl bootout "$domain/$plist_label" >/dev/null 2>&1 || true
    launchctl bootstrap "$domain" "$plist" 2>/dev/null || launchctl load -w "$plist" \
      || die "could not load $plist (is $(id -un) logged in to the GUI?)"
    echo "supervisor: loaded $plist ($bin supervise every ${IOS_LIVE_SUPERVISE_INTERVAL:-15} s; log $base_root/logs/supervise.log)"
  else
    echo "supervisor: already running ($plist)"
  fi
}

# status's last lines: the restarts, and what the device costs in memory.
status_extra() {
  python3 -I -c 'import json, sys
try: s = json.load(open(sys.argv[1]))
except Exception: s = {}
r = s.get("restarts") or []
print("restarts: %d recorded%s" % (len(r), ", the last %d:" % min(5, len(r)) if r else ""))
for x in r[-5:]: print("  %s  %s -> %s  %d ms  %s" % (x["at"], x["cause"], x["how"], x["ms"], x["result"]))' "$root/state.json"
  local u s; read -r u s < <(find_udid) || true
  if [[ -n "${u:-}" ]]; then udid="$u"; echo "device: $device_name $s, RSS $(device_rss_mb) MB"; else echo "device: none"; fi
}

cmd="${1:-status}"; shift || true

# The supervisor and what it starts (the warm keeper's builds and test runs, the disk cap's trim) keep a floor of at
# least 40 GiB whatever host.conf says: the last take's client may have sent a lower one, 0, or none (a client older
# than the floor drops min_free_gib from host.conf; cmux11s-mac-mini, 2026-12-04). Only their own env lowers it (tests).
case "$cmd" in
  supervise|_warm-one|_disk-trim)
    if [[ -z "${IOS_LIVE_MIN_FREE_GIB:-}" ]]; then
      (( min_free >= 40 )) || min_free=40
      export IOS_LIVE_MIN_FREE_GIB="$min_free"
    fi ;;
esac

# Commands that change the device or its app run one at a time per device, under its drive lock:
# a caller who is admitted waits for the one before it (a person slot has no timed lease to wait on).
case "$cmd" in
  erase|up|_carry|swap|swift|phone-build|phone-patch|undo|relaunch|tap|type|swipe)
    if [[ "${IOS_LIVE_LOCKED:-}" != "$drive_lock" ]]; then
      admit "${1:-}"
      with_lock wait "$drive_lock" bash "$self" "$cmd" "$@"
    fi ;;
esac

case "$cmd" in
  lease)
    if [[ -n "$person" ]]; then  # a person slot has no lease: who may drive it, and whether a command runs now
      busy=free; lock_busy "$drive_lock" && busy=busy
      printf '{"person": "%s", "admits": ["%s", "%s/*"], "drive_lock": "%s"}\n' "$person" "$person" "$person" "$busy"
      case "${1:-show}" in show) ;; release) echo "ios-live: $device_name is $person's: never released or reset" >&2 ;; *) admit "${2:-}" ;; esac
    else
      lease "$@"
    fi ;;

  slot-take)  # slot-take OWNER [MIN]: hold any free slot on this host (or renew yours); prints N, exit 3 when all are held
    # The supervisor (and its warm keeper) on every slot host, not only where a person slot was made. It is replaced
    # only by a copy with a higher supervisor_version, so an older checkout's host.sh never takes it back.
    # IOS_LIVE_SUPERVISE=0 (tests, a host someone watches by hand) leaves it alone.
    # No keeper yet (a fresh host) is version 0: sed on the missing file fails, and under pipefail that ended slot-take
    # with exit 2 before any slot was taken (tests/test_ios_live_lease_owner.py, cmux#66380).
    running_v="$( { sed -n 's/^supervisor_version=\([0-9]*\).*/\1/p' "$base_root/bin/supervise-host.sh" 2>/dev/null || true; } | head -n 1)"
    if [[ "${IOS_LIVE_SUPERVISE:-1}" != 0 && "$(uname -s)" == Darwin ]] && (( ${running_v:-0} < supervisor_version )); then
      (supervise_install) >&2 || true
    fi
    # The client's counts for this host, kept for the supervisor (host.conf). Written only when they change.
    conf="slots=$slot_count"
    [[ -z "${IOS_LIVE_WARM_SLOTS:-}" ]] || conf="$conf
warm_slots=$IOS_LIVE_WARM_SLOTS"
    [[ -z "${IOS_LIVE_WARM_EVERY:-}" ]] || conf="$conf
warm_every=$IOS_LIVE_WARM_EVERY"
    [[ -z "${IOS_LIVE_MIN_FREE_GIB:-}" ]] || conf="$conf
min_free_gib=$IOS_LIVE_MIN_FREE_GIB"
    if [[ "$(cat "$base_root/host.conf" 2>/dev/null)" != "$conf" ]]; then
      printf '%s\n' "$conf" >"$base_root/host.conf.tmp" && mv "$base_root/host.conf.tmp" "$base_root/host.conf"
    fi
    # A controller member's Mac (member_host) takes no slot at all, not even a renewal: nothing untrusted runs there.
    ! member_host || member_refuse "no slot here"
    # Under the Data floor only your own slot renews; a new holder is turned away (exit 3, as "every slot is held").
    if below_floor; then
      rc=0; slots_py take "${1:?slot-take OWNER [MIN] [built]}" "${2:-20}" own || rc=$?
      (( rc == 3 )) && floor_refuse "no new slot here"
      exit "$rc"  # 0: your slot renewed; anything else is slots_py's own failure, not the floor
    fi
    # Over the floor with no room for a cold build (disk_py room): yours or a built slot, never one that is not up. slots_py
    # answers 4 when it passed over such a slot (or one the disk cap holds), said here as the reason (exit 3).
    mode="${3:-}"; room=99; growing=0
    if [[ "$mode" != built ]]; then
      read -r room data_free growing < <(disk_py room) || true
      [[ "$room" =~ ^-?[0-9]+$ ]] || room=99  # no answer is no cap, as a df that says nothing is no floor
      (( room >= 1 )) || mode=nocold
    fi
    rc=0; slots_py take "${1:?slot-take OWNER [MIN] [built]}" "${2:-20}" "$mode" || rc=$?
    if (( rc == 4 )); then
      cap_refuse "$growing" "no new cold slot here"
    fi
    exit "$rc" ;;
  _disk-trim)  # the disk cap's trim (disk_py trim), one at a time per host (logs/trim.lock); disk_cap_tick starts it
    if [[ "${IOS_LIVE_LOCKED:-}" != "$base_root/logs/trim.lock" ]]; then with_lock try "$base_root/logs/trim.lock" bash "$self" _disk-trim "$@"; fi
    disk_py "${1:-trim}" ;;  # idle: idle_tick
  _warm-one)  # _warm-one N TIP: slot N rebuilt at TIP and its test tree warmed, under the ios-live-warm lease (warm_tick)
    n="${1:?}"; tip="${2:?}"
    if [[ "${IOS_LIVE_LOCKED:-}" != "$base_root/logs/warm.lock" ]]; then with_lock try "$base_root/logs/warm.lock" bash "$self" _warm-one "$@"; fi
    echo "$(date -u +%FT%TZ) warm slot $n at ${tip:0:12}: start"
    t0=$(now_ms); rc=0
    # Nothing the build reads changed since the slot's last one: that app is the tip's app. No build, no test build.
    if from="$(warm_same "$n" "$tip")" && IOS_LIVE_SLOT="$n" IOS_LIVE_PERSON="" bash "$self" _carry ios-live-warm "$from" "$tip" >/dev/null 2>&1; then
      echo "$tip" >"$base_root/slots/$n/logs/warm.tested"
      echo "$(date -u +%FT%TZ) warm slot $n: nothing its build reads changed since ${from:0:12}; kept that build in $(( ($(now_ms) - t0) / 1000 )) s"
      IOS_LIVE_SLOT="$n" IOS_LIVE_PERSON="" bash "$self" lease release ios-live-warm >/dev/null 2>&1 || true
      exit 0
    fi
    # Both legs at nice 10 and as warm builds (IOS_LIVE_WARM=1, build_slot_py): a real build waiting for a build slot
    # goes first, and stops a warm build that holds one; the leg then fails and the next tick builds again.
    # publish: built in the slot's own DerivedData (that is what keeps a swap there warm), and stored in the app cache.
    IOS_LIVE_WARM=1 IOS_LIVE_SLOT="$n" IOS_LIVE_PERSON="" IOS_LIVE_APP_CACHE=publish nice -n 10 bash "$self" up ios-live-warm "$tip" >/dev/null 2>&1 || rc=$?
    echo "$(date -u +%FT%TZ) warm slot $n: up exit $rc in $(( ($(now_ms) - t0) / 1000 )) s"
    if [[ "$rc" == 0 ]]; then
      t1=$(now_ms); rc2=0
      id="$(IOS_LIVE_WARM=1 IOS_LIVE_SLOT="$n" IOS_LIVE_PERSON="" nice -n 10 bash "$self" test-start ios-live-warm "$tip" build | tail -n 1)" || rc2=$?
      # Until the run is done or died (test-status): a run that died with no rc no longer holds the warm keeper for good.
      st="test-start exit $rc2"
      while [[ "$rc2" == 0 ]]; do
        st="$(IOS_LIVE_SLOT="$n" IOS_LIVE_PERSON="" bash "$self" test-status "$id" 2>&1 | tail -n 1)" || true
        [[ "$st" == running* ]] || break
        sleep 15
      done
      echo "$(date -u +%FT%TZ) warm slot $n: test tree build: $st (in $(( ($(now_ms) - t1) / 1000 )) s)"
      if [[ "$st" == "done 0"* ]]; then echo "$tip" >"$base_root/slots/$n/logs/warm.tested"; else rm -f "$base_root/slots/$n/logs/warm.tested"; fi
    fi
    IOS_LIVE_SLOT="$n" IOS_LIVE_PERSON="" bash "$self" lease release ios-live-warm >/dev/null 2>&1 || true ;;
  _fill-one)  # _fill-one N TIP OWNER: slot N up at TIP from the app cache, as OWNER: ios-live-warm (leased here) or the
    # disk cap's hold (fill_tick). One at a time per host (logs/fill.lock).
    n="${1:?}"; tip="${2:?}"; who="${3:?}"
    if [[ "${IOS_LIVE_LOCKED:-}" != "$base_root/logs/fill.lock" ]]; then with_lock try "$base_root/logs/fill.lock" bash "$self" _fill-one "$@"; fi
    if [[ "$who" == ios-live-warm ]]; then
      IOS_LIVE_SLOT="$n" IOS_LIVE_PERSON="" bash "$self" lease take ios-live-warm 30 >/dev/null 2>&1 || exit 0
    fi
    echo "$(date -u +%FT%TZ) fill slot $n at ${tip:0:12} from the app cache (as $who): start"
    t0=$(now_ms); rc=0
    mkdir -p "$base_root/slots/$n/logs"
    IOS_LIVE_SLOT="$n" IOS_LIVE_PERSON="" IOS_LIVE_APP_CACHE=only bash "$self" up "$who" "$tip" \
      >"$base_root/slots/$n/logs/fill.log" 2>&1 || rc=$?
    if [[ "$rc" == 0 ]]; then rm -f "$base_root/slots/$n/logs/fill.failed"; else touch "$base_root/slots/$n/logs/fill.failed"; fi
    echo "$(date -u +%FT%TZ) fill slot $n: up exit $rc in $(( ($(now_ms) - t0) / 1000 )) s$([[ "$rc" == 0 ]] || echo " (log $base_root/slots/$n/logs/fill.log)")"
    [[ "$who" != ios-live-warm ]] || IOS_LIVE_SLOT="$n" IOS_LIVE_PERSON="" bash "$self" lease release ios-live-warm >/dev/null 2>&1 || true ;;
  slots)  # one line per slot: N, base, holder
    slots_py list "" 20 ;;
  erase)  # erase OWNER: a slot's device back to new (slimmed again), then booted. Only on purpose: nothing calls it for a person.
    [[ -n "$pooled" ]] || die "erase is for a slot (IOS_LIVE_SLOT or IOS_LIVE_PERSON)"
    ensure_device; simctl shutdown "$udid" >/dev/null 2>&1 || true; simctl erase "$udid"; slim_device; ensure_device
    rm -f "$root/state.json"; rm -rf "$root/live-patches"; echo "erased $device_name" ;;

  person-create)  # person-create NAME (IOS_LIVE_PERSON=NAME): the person's own slot and device, supervised
    [[ -n "$person" ]] || die "person-create needs IOS_LIVE_PERSON"
    [[ -f "$root/person.json" ]] || printf '{"name": "%s", "created": "%s", "by": "%s"}\n' \
      "$person" "$(date -u +%FT%TZ)" "${1:-}" >"$root/person.json"
    ensure_device
    supervise_install
    echo "person slot $person: $device_name ($udid) on $(hostname -s); next: ios-live --person $person up" ;;
  people)  # one line per person slot: NAME, base, device, RSS, restarts
    for d in "$base_root"/people/*/; do
      [[ -f "$d/person.json" ]] || continue
      n="$(basename "$d")"
      IOS_LIVE_PERSON="$n" IOS_LIVE_SLOT="" bash "$self" _person-line || echo "$n	?"
    done ;;
  _person-line)
    u=""; s=""; read -r u s < <(find_udid) || true; udid="$u"
    rss=-; [[ -z "$u" ]] || rss="$(device_rss_mb) MB"
    printf '%s\t%s\t%s\t%s\t%s restarts\n' "$person" "$(state_get base | cut -c1-12)" "${s:-no device}" "$rss" \
      "$(python3 -I -c 'import json,sys
try: print(len(json.load(open(sys.argv[1])).get("restarts") or []))
except Exception: print(0)' "$root/state.json")" ;;
  person-where) echo "$(hostname -s)" ;;  # answers only on the host that has the person slot (else exit 4 above)
  load)  # booted devices on this host (all sets): how the client picks the least loaded host
    ps -A -o command= | grep -c '[l]aunchd_sim ' || true ;;

  supervise) supervise_all ;;
  _shutdown-idle)
    pick_xcode
    bounded 60 xcrun simctl --set "$sims" shutdown all >/dev/null 2>&1 || true ;;
  supervise-one) supervise_one ;;
  supervise-install) supervise_install ;;
  _launch)  # the app launched again from its last build, with the slot's launch env (supervise)
    ensure_device; app="$(state_get app)"; bundle_id="$(state_get bundle_id)"; build_kind="$(state_get build_kind)"
    install_and_launch ;;
  _reapply)  # the newest live patch into the relaunched app (supervise)
    top="$(live_patch_top)"; [[ -n "$top" ]] || exit 0
    has_live_code || die "no live code in the checkout"; read -r udid _ < <(find_udid); live_patch_apply "$top" ;;

  _carry)  # _carry OWNER FROM TIP: the slot's build at FROM is TIP's too (warm_same): the cached app of FROM stored as
    # TIP's, installed as any cached app is, and dd_base moved to TIP. Fails, building nothing, when the cache lacks FROM.
    owner="${1:?}"; from="${2:?}"; tip="${3:?}"; pick_xcode
    entry="$(app_cache_entry "$from")" || die "the app cache has no app of ${from:0:12}"
    app="$(ls -d "$entry"/*.app | head -n 1)"
    app_cache_store "$tip"
    app_cache_mode=only; rebuild "$owner" up "$tip"
    state_set dd_base="$tip" >/dev/null ;;

  up)  # up OWNER [REF]: rebuild the app at REF (default origin/feat-cmux-next) with no patch
    owner="${1:?up OWNER [REF]}"; rebuild "$owner" up "${2:-origin/$branch}" ;;

  swap)  # swap OWNER BASE PATCH: the app at BASE plus PATCH (git diff --binary), rebuilt warm
    owner="${1:?}"; base="${2:?}"; patch="$(abs "${3:?}")"; rebuild "$owner" swap "$base" "$patch" ;;

  swift)  # swift OWNER BASE PATCH: apply the patch's Swift files live (no build, no relaunch)
    owner="${1:?}"; ref="${2:?}"; patch="$(abs "${3:?}")"
    has_live_code && [[ "$(state_get build_kind)" == live-code ]] || die "the running app is not a live code build: use swap"
    live_base="$(state_get base)"
    want="$(commit_here "$src" "$ref" || true)"
    [[ "$want" == "$live_base" ]] || die "your base ${ref:0:12} is not the running app's ${live_base:0:12}: swap once (or rebase onto it), then swift"
    t0=$(now_ms)
    live_patch_apply "$patch"
    cp "$patch" "$root/current.patch"
    mkdir -p "$root/live-patches"; cp "$patch" "$root/live-patches/$(now_ms).patch"
    state_set patch="$(shasum -a 256 "$patch" | cut -c1-12)" owner="$owner" last_kind=swift swift_ms=$(( $(now_ms) - t0 )) >/dev/null ;;

  test-start)  # test-start OWNER REF MODE [ARG...] [PATCH]: scripts/ci/cmux-next-ios-sim.sh MODE ARGS at REF (+PATCH),
    # in this slot's own test tree with warm DerivedData, started in the background; prints the run's id.
    # The slot lease is the admission: no fleet queue. The slot's running app and checkout are not touched.
    owner="${1:?test-start OWNER REF MODE [ARG...]}"; ref="${2:?}"; shift 2
    admit "$owner"
    args=("$@"); patch=""
    if (( ${#args[@]} > 0 )) && [[ "${args[${#args[@]}-1]}" == ios-live/incoming/*.patch ]]; then
      patch="$(abs "${args[${#args[@]}-1]}")"; unset 'args[${#args[@]}-1]'
    fi
    case "${args[0]:-}" in
      test|shots|build) ;;
      pair-e2e) [[ -f "$signin_file" ]] || die "pair-e2e needs this host's agent session: ios-live signin $(hostname -s)" ;;
      *) die "test runs cmux-next-ios-sim.sh test, shots, build or pair-e2e (got ${args[0]:-nothing})" ;;
    esac
    # A run grows test-src and test-dd; under the Data floor it would fill the volume (cmux10s-mac-mini, 2026-12-04: a
    # UI test's app install found no space and xcodebuild retried it for 58 min, no test run).
    ! below_floor || floor_refuse "no test run here"
    ! member_host || member_refuse "no test run here"
    # The device (test_device unless the run names one), said before the id: the client prints it first.
    dev=""
    for a in ${args[@]+"${args[@]}"}; do case "$a" in device=*) dev="${a#device=}" ;; appstore=*) dev=appstore ;; esac; done
    dev_how=""; [[ -n "$dev" ]] || { dev="$test_device"; args+=("device=$dev"); dev_how=" (the default; device=NAME for another)"; }
    # The runtime: CMUX_CI_IOS_SIM_RUNTIME (`ios-live test --runtime BUILD` sends it), else the newest that has the
    # device. Kept in TDIR/runtime, which _test-run hands the step; a host without that build starts no run.
    runtime="${CMUX_CI_IOS_SIM_RUNTIME:-}"
    [[ -z "$runtime" || "$runtime" =~ ^[0-9]{2}[A-Z][0-9]{1,5}[a-z]?([ ,]+[0-9]{2}[A-Z][0-9]{1,5}[a-z]?)*$ ]] \
      || die "CMUX_CI_IOS_SIM_RUNTIME wants simulator runtime builds such as 23F77, got '$runtime'"
    [[ -z "$runtime" ]] || dev_how+=" (runtime $runtime, as asked)"
    rc=0; said="$(device_say "$dev")" || rc=$?
    [[ "$rc" != 3 ]] || die "no test run here: $said"
    echo "device: $said$dev_how"
    id="$(date -u +%Y%m%dT%H%M%SZ)-$$"; tdir="$root/tests/$id"; mkdir -p "$tdir"
    [[ -z "$runtime" ]] || echo "$runtime" >"$tdir/runtime"
    [[ -z "$patch" ]] || cp "$patch" "$tdir/patch"
    printf '%q ' "${args[@]}" >"$tdir/args"
    echo "$ref" >"$tdir/ref"; echo "$owner" >"$tdir/owner"; now_ms >"$tdir/queued_ms"
    # The run's end, written now while there is room (test_run_end rewrites it in place on a full disk).
    printf '%-15s\n' died >"$tdir/rc.pending"
    # Runs older than a day go (their evidence was fetched or is not wanted), after their launchd jobs.
    test_reap_jobs
    find "$root/tests" -mindepth 1 -maxdepth 1 -type d -mtime +1 -exec rm -rf {} + 2>/dev/null || true
    # In the root Security session (a Tailscale SSH login, root_security_session) the run starts in the user's GUI
    # session instead, so pair-e2e's Mac app saves its paired phones in the run's keychain.
    if root_security_session && launchctl print "gui/$(id -u)" >/dev/null 2>&1; then
      echo "ios-live: this login's Security session is the root one (its default keychain is System.keychain): the run starts in gui/$(id -u)" >>"$tdir/run.log"
      test_gui_job "$tdir" "$self" || die "the test run could not start in $(id -un)'s GUI session"
    else
    # Its own session (setsid, then a second fork), so the end of this reach session does not take it with it. The run
    # writes its pid (the same through with_lock's execs) to TDIR/pid before this answers, so test-status can tell a
    # run that is gone from one still running.
    python3 -I -c 'import os, sys
tdir = sys.argv[1]
r, w = os.pipe()
if os.fork():
    os.close(w)
    sys.exit(0 if os.read(r, 32).strip().isdigit() else 1)  # nothing: the run could not record its pid, so did not start
os.close(r)
os.setsid()
if os.fork(): os._exit(0)
try:
    with open(tdir + "/pid", "w") as f: f.write("%d\n" % os.getpid())
except OSError as e:
    sys.stderr.write("ios-live: the test run could not record its pid: %s\n" % e); os._exit(1)
os.write(w, b"%d" % os.getpid()); os.close(w)
fd = os.open(tdir + "/run.log", os.O_WRONLY | os.O_CREAT | os.O_APPEND, 0o644)
os.dup2(os.open(os.devnull, os.O_RDONLY), 0); os.dup2(fd, 1); os.dup2(fd, 2)
os.closerange(3, 1024)  # no descriptor of the caller (the reach session pipes) stays open for as long as the run
os.execvp("bash", ["bash"] + sys.argv[2:])' "$tdir" "$self" _test-run "$tdir"
    fi
    echo "$id" ;;
  _test-run)  # one test run at a time per slot (lease/test.lock), in $root/test-src with $root/test-dd
    # Its compiles take build slots through the shims first on its PATH (build_shims); its FFI uses the host's cache.
    tdir="${1:?}"
    if [[ "${IOS_LIVE_LOCKED:-}" != "$root/lease/test.lock" ]]; then with_lock wait "$root/lease/test.lock" bash "$self" _test-run "$@"; fi
    unset IOS_LIVE_BUILD_SLOT
    # The warm keeper's test tree build (_warm-one) runs at nice 10 or more whichever way it started: test-start's own
    # fork keeps its caller's nice, a run in the user's GUI session (test_gui_job) starts at launchd's 0.
    if [[ "${IOS_LIVE_WARM:-}" == 1 ]]; then
      python3 -I -c 'import os, sys
p = int(sys.argv[1]); os.setpriority(os.PRIO_PROCESS, p, max(10, os.getpriority(os.PRIO_PROCESS, p)))' "$$" 2>/dev/null || true
    fi
    # rc gets the step's exit code (step_rc), set only once the step has run: a run that ends before it (a checkout that
    # failed, a full disk) writes "died", never a test verdict (test_run_end, at the top).
    step_rc=""
    trap test_run_end EXIT
    t0=$(now_ms); echo "$t0" >"$tdir/start_ms"
    patch=""; [[ -f "$tdir/patch" ]] && patch="$tdir/patch"
    src="$root/test-src"  # checkout() works on $src: here the test tree, never the running app's
    base="$(checkout "$(cat "$tdir/ref")" "$patch")"; echo "$base" >"$tdir/base"
    eval "set -- $(cat "$tdir/args")"
    rc=0
    signin_env=()  # pair-e2e signs both apps in with the host's agent session (cmux-ci run --sign-in agent's file)
    # CMUX_CI_SIGNIN_SHARED: the session is the host's, not the run's, so pair-e2e's teardown must not sign it out.
    [[ "${1:-}" != pair-e2e || ! -f "$signin_file" ]] || signin_env=("CMUX_CI_SIGNIN_FILE=$signin_file" "CMUX_CI_SIGNIN_SHARED=1")
    [[ "${1:-}" != pair-e2e ]] || (cd "$src" && tui_client_env && echo "${CMUX_TUI_CLIENT_LOCAL:-}" >"$tdir/tui-client")
    [[ ! -s "$tdir/tui-client" ]] || signin_env+=("CMUX_TUI_CLIENT_LOCAL=$(cat "$tdir/tui-client")")
    [[ "${1:-}" != pair-e2e ]] || own_home "$tdir/home"
    # pair-e2e's terminal leg and its scanner shot drive the phone with AXe, and a host that has only the pinned copy
    # under tools_root failed the leg with "axe is not installed on this host" (cmux27, 2026-12-11).
    # And the step's phone lives in the step's own device set, which plain AXe never reads (axe_set above): its
    # describe-ui answered nothing, so the leg said "the phone shows no screen rows" beside a screenshot that showed
    # them (cmux27, run 20261211T125208Z-57512). TDIR/bin/axe finds the set that holds --udid and runs the device-set AXe.
    pair_axe=0; [[ "${1:-}" != pair-e2e ]] || { ensure_axe; ensure_axe_set; pair_axe=1; }
    # The runtime test-start took (TDIR/runtime), and no other: ios_sim_runtime.py picks only that build.
    if [[ -s "$tdir/runtime" ]]; then export CMUX_CI_IOS_SIM_RUNTIME="$(cat "$tdir/runtime")"; else unset CMUX_CI_IOS_SIM_RUNTIME; fi
    ffi_cache_env; build_shims "$tdir"
    [[ "$pair_axe" == 0 ]] || axe_shim "$tdir/bin/axe" "$(command -v axe)" "$src/.build/ios-sim/sims"
    rm -rf "$src/cmux-next-ios/rust/target"  # the FFI builds in the cache's warm cargo targets (ffi_cache_env)
    (cd "$src" && env PATH="$tdir/bin:$PATH" ${signin_env[@]+"${signin_env[@]}"} CMUX_DERIVED_DATA_SLOT="$root/test-dd" \
      CMUX_CI_STEP_KEY="ios-live-${slot:-$person}" bash scripts/ci/cmux-next-ios-sim.sh "$@") >"$tdir/step.log" 2>&1 || rc=$?
    for f in SUMMARY.md evidence.zip; do cp "$src/artifacts/ios-sim/$f" "$tdir/" 2>/dev/null || true; done
    # Exit 0 is a pass only with its proof (test_proof); else exit 1, and SUMMARY.md (test-summary) says why.
    if [[ "$rc" == 0 ]]; then
      why="$(test_proof "$tdir/SUMMARY.md")" || why="the proof check failed"
      if [[ -n "$why" ]]; then
        rc=1; printf -- '- ios-live: exit 1, no proof of a run: %s\n' "$why" | tee -a "$tdir/SUMMARY.md" >>"$tdir/step.log"
      fi
    fi
    # A full Data volume shows only deep in the step log, and SUMMARY.md said "exit status: 1" (cmux12s-mac-mini,
    # 2026-12-04, run 20261204T165817Z-70282): say it where test-summary reads first (the step log's tail with no SUMMARY).
    if grep -q "No space left on device" "$tdir/step.log" 2>/dev/null; then
      below_floor || true
      enospc="- ios-live: disk full (No space left on device) in this run's step log; Data ${data_free:-?} GiB free now on $(hostname -s)"
      if [[ -s "$tdir/SUMMARY.md" ]]; then printf '%s\n' "$enospc" | tee -a "$tdir/SUMMARY.md" >>"$tdir/step.log"
      else printf '%s\n' "$enospc" >>"$tdir/step.log"; fi
    fi
    step_rc="$rc"  # the step's verdict, its proof checked: what the EXIT trap writes to rc
    # wait_s: the wait for the slot's test lock and for build slots; run_s: the rest.
    python3 -I -c 'import json,sys; t=[int(open(sys.argv[1]+"/"+n).read()) for n in ("queued_ms","start_ms")]
b=int(sys.argv[4]); end=int(sys.argv[2])
json.dump({"wait_s": round((t[1]-t[0]+b)/1000,1), "run_s": round((end-t[1]-b)/1000,1), "build_wait_s": round(b/1000,1),
  "rc": int(sys.argv[3])}, open(sys.argv[1]+"/timing.json","w"))' \
      "$tdir" "$(now_ms)" "$rc" "$(build_wait_ms "$tdir/build-wait.ms")" || true ;;
  test-status)  # test-status ID: "running SECONDS[ waiting for a build slot]", "done RC WAIT_S RUN_S", or "died LINE":
    # the run ended with no exit code from its step (rc says died, or there is no rc and the run's process is gone;
    # LINE is run.log's last line)
    tdir="$root/tests/${1:?test-status ID}"; [[ -d "$tdir" ]] || die "no test run ${1}"
    [[ ! -f "$tdir/launchd-label" || ! -f "$tdir/rc" ]] || test_reap_jobs
    # rc is read again after the pid: a run that wrote it and exited between the two reads is done, not died.
    if [[ ! -f "$tdir/rc" ]] && ! test_run_alive "$tdir" && [[ ! -f "$tdir/rc" ]]; then
      echo "died $(test_run_last_line "$tdir")"
    elif [[ ! -f "$tdir/rc" ]]; then
      waiting=""; ! compgen -G "$tdir/build-wait.ms.waiting.*" >/dev/null || waiting=" waiting for a build slot"
      echo "running $(( ($(now_ms) - $(cat "$tdir/queued_ms")) / 1000 ))$waiting"
    elif ! [[ "$(tr -d '[:space:]' <"$tdir/rc")" =~ ^[0-9]+$ ]]; then
      echo "died $(test_run_last_line "$tdir")"
    else
      python3 -I -c 'import json,sys
try: t=json.load(open(sys.argv[1]+"/timing.json"))
except Exception: t={"wait_s":"?","run_s":"?"}
print("done", open(sys.argv[1]+"/rc").read().strip(), t["wait_s"], t["run_s"])' "$tdir"
    fi ;;
  test-summary)  # test-summary ID: the run's SUMMARY.md, else its step log's tail
    tdir="$root/tests/${1:?test-summary ID}"
    if [[ -s "$tdir/SUMMARY.md" ]]; then cat "$tdir/SUMMARY.md"; else tail -n 60 "$tdir/step.log" 2>/dev/null; tail -n 20 "$tdir/run.log" 2>/dev/null; fi ;;

  phone-build)  # phone-build OWNER: the running base's live code build for a real iPhone (iphoneos, unsigned), in phone/
    # The phone's own Mac pulls it, signs it for its phone and installs it (ios-live phone build): no build there.
    owner="${1:?phone-build OWNER}"
    has_live_code || die "this base has no live code (scripts/live-code/ios-sim.sh)"
    phone_base="$(state_get base)"; [[ -n "$phone_base" ]] || die "nothing is up yet: ios-live up first"
    checkout "$phone_base" >/dev/null; pick_xcode; ensure_xcodegen
    t0=$(now_ms); log="$root/logs/phone-build-$(date -u +%Y%m%dT%H%M%SZ).log"
    (cd "$src" && XCODEGEN="$xcodegen" JOBS="$jobs" LIVE_CODE_IOS_SDK=iphoneos \
      healing_build "$root/phone/dd" "the phone build" "$log" bash scripts/live-code/ios-sim.sh build "$root/phone" Demo) \
      || { tail -30 "$log"; die "phone live code build failed (log $log)"; }
    state_set phone_base="$phone_base" phone_build_ms=$(( $(now_ms) - t0 )) >/dev/null
    echo "phone-app $(cat "$root/phone/app-path")"
    echo "phone-base $phone_base" ;;

  phone-patch)  # phone-patch OWNER BASE PATCH: compile the patch's Swift files for the phone build, unsigned, into phone/stage
    owner="${1:?}"; ref="${2:?}"; patch="$(abs "${3:?}")"
    phone_base="$(state_get phone_base)"; [[ -n "$phone_base" && -f "$root/phone/xcodebuild.log" ]] || die "no phone build here: ios-live phone build"
    want="$(commit_here "$src" "$ref" || true)"
    [[ "$want" == "$phone_base" ]] || die "your base ${ref:0:12} is not the phone build's ${phone_base:0:12}: ios-live phone build again"
    checkout "$phone_base" "$patch" >/dev/null
    files=()
    while IFS= read -r f; do files+=("$src/$f"); done < <(git -C "$src" diff --name-only HEAD -- 'cmux-next-ios/*.swift')
    [[ ${#files[@]} -gt 0 ]] || die "the patch changes no Swift file of cmux-next-ios"
    for f in "${files[@]}"; do [[ -f "$f" ]] || die "$f is new or deleted: that needs a phone build"; done
    rm -rf "$root/phone/stage" && mkdir -p "$root/phone/stage"
    python3 "$src/scripts/live-code/patch.py" --log "$root/phone/xcodebuild.log" --live "$root/phone/stage" --unsigned "${files[@]}" ;;

  undo)  # undo OWNER [--all]: take back live code edits; only a live code build has any
    owner="${1:?}"
    has_live_code && [[ "$(state_get build_kind)" == live-code ]] || die "the running app is not a live code build: nothing to undo (use swap)"
    IOS_SIM_SET="$sims" bash "$src/scripts/live-code/ios-sim.sh" undo "$root/live" ${2:+"$2"}
    if [[ "${2:-}" == --all ]]; then rm -rf "$root/live-patches"; else top="$(live_patch_top)"; [[ -z "$top" ]] || rm -f "$top"; fi ;;

  relaunch)  # relaunch OWNER [ARG...]: the app again, with ARGs as its launch arguments (a plain build)
    owner="${1:?}"; shift; launch_args=("$@"); ensure_device
    app="$(state_get app)"; bundle_id="$(state_get bundle_id)"; build_kind="$(state_get build_kind)"
    install_and_launch
    if [[ -n "$(live_patch_top)" && "$build_kind" == live-code ]]; then live_patch_apply "$(live_patch_top)" >/dev/null && echo "live patch re-applied"; fi
    echo relaunched ;;

  shot)  # shot OUT.png (read-only)
    # A failed screenshot says why on stdout too: the lane-gh broker relay may drop stderr, and under set -e a bare
    # failure here was an exit with no word at all (c-7ad32b0e51: `ios-live shot` printed nothing, wrote no file).
    out="${1:-$root/shot.png}"; [[ "$out" == /* ]] || out="$HOME/$out"
    ensure_device; mkdir -p "$(dirname "$out")"; rm -f "$out"
    if ! err="$(simctl io "$udid" screenshot "$out" 2>&1)" || ! test -s "$out"; then
      msg="ios-live: simctl screenshot of $device_name ($udid) wrote no $out: $(tail -n 3 < <(printf '%s\n' "$err") | tr '\n' ' ')"
      echo "$msg"; echo "$msg" >&2; exit 1
    fi
    echo "$out" ;;

  pull-part)  # pull-part FILE OFFSET: up to 190000 bytes of FILE from OFFSET as one base64 line, then its size (read-only).
    # The lane-gh broker relay carries no stdin, so a lane VM's `rsync -e reach` pull of a shot or a test's evidence was
    # refused, and it keeps 262144 bytes of stdout: ios-live (pull_file) reads the file in parts of this size instead
    # (c-7ad32b0e51). Only those two kinds of file, under ~/ios-live.
    f="${1:?pull-part FILE OFFSET}"; off="${2:-0}"
    case "$f" in
      *..*|/*) die "pull-part: $f is not under ios-live/" ;;
      ios-live/shot.png|ios-live/*/shot.png|ios-live/*/evidence.zip|ios-live/pairs/*/mac-shot.png|ios-live/pairs/*/video.mp4) ;;
      *) die "pull-part reads only a shot, a pair's Mac shot or video, or a test's evidence.zip under ios-live/" ;;
    esac
    [[ "$off" =~ ^[0-9]+$ ]] || die "pull-part: OFFSET must be a number"
    f="$HOME/$f"; test -s "$f" || die "no file at $f"
    tail -c "+$((off + 1))" "$f" | head -c 190000 | base64 | tr -d '\n'; echo; wc -c <"$f" | tr -d ' ' ;;

  tree)  # the accessibility tree (read-only), from the phone in this slot's or pair's own set
    ensure_device; axe_set describe-ui --udid "$udid" ;;
  tap)  # tap OWNER X Y | tap OWNER --label TEXT | tap OWNER --id ID [AXE TAP ARGS...]: HID to the phone, no window, no focus
    owner="${1:?tap OWNER X Y | --label TEXT | --id ID}"; shift
    if [[ "${1:-}" =~ ^[0-9]+(\.[0-9]+)?$ ]]; then set -- -x "$1" -y "${2:?tap OWNER X Y}" "${@:3}"; fi
    [[ $# -gt 0 ]] || die "tap OWNER X Y | --label TEXT | --id ID"
    ensure_device; axe_set tap --udid "$udid" "$@" ;;
  type) ensure_device; axe_set type "${2:?}" --udid "$udid" ;;
  swipe)  # swipe OWNER X1 Y1 X2 Y2 [SECONDS [COUNT [PAUSE]]]: a drag on the phone, COUNT times PAUSE s apart (HID, no window, no focus)
    owner="${1:?swipe OWNER X1 Y1 X2 Y2 [SECONDS [COUNT [PAUSE]]]}"; shift
    for v in "${1:-}" "${2:-}" "${3:-}" "${4:-}" "${5:-0.3}" "${7:-0}"; do
      [[ "$v" =~ ^[0-9]+(\.[0-9]+)?$ ]] || die "swipe OWNER X1 Y1 X2 Y2 [SECONDS [COUNT [PAUSE]]]: numbers, in points"
    done
    count="${6:-1}"; [[ "$count" =~ ^[0-9]+$ ]] && (( count >= 1 && count <= 60 )) || die "swipe: COUNT is 1 to 60"
    ensure_device
    for ((i = 0; i < count; i++)); do
      axe_set swipe --start-x "$1" --start-y "$2" --end-x "$3" --end-y "$4" --duration "${5:-0.3}" --udid "$udid" >/dev/null
      (( i + 1 == count )) || sleep "${7:-0}"
    done
    echo "ios-live: $count swipe(s) ($1,$2) to ($3,$4) in ${5:-0.3} s" ;;

  window)  # open the Simulator app on this device, in the background (for a person at the host).
    # Xcode 27 ships no Simulator.app: its Device Hub (com.apple.dt.Devices) shows simulators instead.
    ensure_device
    if open -Ra Simulator 2>/dev/null; then
      open -g -a Simulator --args -DeviceSetPath "$sims" -CurrentDeviceUDID "$udid"; echo "Simulator: $device_name"
    else
      open -g -b com.apple.dt.Devices --args -DeviceSetPath "$sims" -CurrentDeviceUDID "$udid" \
        || die "neither Simulator.app nor Device Hub (com.apple.dt.Devices) is installed"
      echo "Device Hub: $device_name ($udid, set $sims)"
    fi ;;
  log) tail -n "${1:-40}" "$root/live/live/live-code.log" 2>/dev/null || echo "no live code log" ;;
  termlog)  # termlog [SECONDS]: the phone app's terminal log lines of the last SECONDS (default 120; read-only)
    secs="${1:-120}"; [[ "$secs" =~ ^[0-9]+$ ]] && (( secs >= 1 && secs <= 900 )) || die "termlog SECONDS (1-900)"
    ensure_device
    # The terminal's two categories only (attach, replay, resize, older rows): no other line of the app leaves the
    # host, and a link token in one (`t=`) is cut as the pair-e2e's log redaction cuts it.
    xcrun simctl --set "$sims" spawn "$udid" log show --last "${secs}s" --style compact --info --debug \
      --predicate 'subsystem == "dev.cmux.mobile" AND (category == "terminal" OR category == "terminal-sizing")' 2>/dev/null \
      | sed -E 's/([?&[:space:]]t=)[^&[:space:]]+/\1<redacted>/g' | tail -n 3000 ;;
  udid) ensure_device; echo "$udid"; echo "set: $sims" ;;
  status)
    echo "host: $(hostname -s)  root: $root"
    python3 -I -c 'import json, sys
try: s = json.load(open(sys.argv[1]))
except Exception: s = {"state": "not up"}
s.pop("restarts", None); print(json.dumps(s, indent=1))' "$root/state.json"
    if [[ -n "$person" ]]; then echo "drivers: $person, $person/* (no lease)"; else echo "lease: $(lease show)"; fi
    status_extra ;;
  signin-key)  # signin-key: this host's sign-in key (made once, 0600), its public half as one base64 line
    d="$base_root/signin"; mkdir -p "$d"; chmod 700 "$d"
    if [[ ! -s "$d/key.pem" ]]; then
      (umask 077; openssl genrsa -out "$d/key.pem.tmp" 3072 2>/dev/null) && mv "$d/key.pem.tmp" "$d/key.pem"
    fi
    openssl rsa -in "$d/key.pem" -pubout 2>/dev/null | base64 | tr -d '\n'; echo ;;
  signin-put)  # signin-put KEY_ENC_B64 SESSION_ENC_B64: open cloud-chat-proof.yml's sealed session with this host's key
    d="$base_root/signin"; [[ -s "$d/key.pem" ]] || die "no sign-in key here (signin-key first)"
    w="$(umask 077; mktemp -d "$d/put.XXXXXX")"
    # shellcheck disable=SC2064  # the scratch's path, fixed now
    trap "rm -rf '$w'" EXIT
    printf '%s' "${1:?signin-put KEY SESSION}" | base64 -d >"$w/key.enc"; printf '%s' "${2:?}" | base64 -d >"$w/session.enc"
    openssl pkeyutl -decrypt -pkeyopt rsa_padding_mode:oaep -inkey "$d/key.pem" -in "$w/key.enc" -out "$w/secret" 2>/dev/null \
      || openssl rsautl -decrypt -oaep -inkey "$d/key.pem" -in "$w/key.enc" -out "$w/secret" 2>/dev/null \
      || die "the sealed key does not open with this host's key (minted for another host?)"
    openssl enc -d -aes-256-cbc -md sha256 -pbkdf2 -iter 200000 -pass "file:$w/secret" -in "$w/session.enc" -out "$w/session.json" \
      || die "the sealed session does not decrypt"
    python3 -I - "$w/session.json" "$signin_file" <<'PY'
import json, os, sys, urllib.request
s = json.load(open(sys.argv[1]))
if not s.get("refreshToken") or not s.get("project"):
    sys.exit("ios-live: the session has no refresh token")
# The account's email (the rig's session file names it), from Stack with the session's own access token.
email = ""
try:
    req = urllib.request.Request("https://api.stack-auth.com/api/v1/users/me", headers={
        "x-stack-access-type": "client", "x-stack-project-id": s["project"],
        "x-stack-publishable-client-key": "pck_xb63160bwe9699vtxfzfj6emmxpafg5mkjrtp6ehzxv5g",
        "x-stack-access-token": s.get("accessToken", ""), "x-stack-refresh-token": s["refreshToken"]})
    email = json.load(urllib.request.urlopen(req, timeout=20)).get("primary_email") or ""
except Exception as error:
    print(f"ios-live: no email from Stack ({type(error).__name__}); the session is kept", file=sys.stderr)
doc = {"profile": "agent", "email": email or "agent@unknown.invalid", "project": s["project"],
       "refresh_token": s["refreshToken"], "issued_at": s.get("issuedAt")}
fd = os.open(sys.argv[2] + ".tmp", os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
with os.fdopen(fd, "w") as f:
    json.dump(doc, f)
os.replace(sys.argv[2] + ".tmp", sys.argv[2])
print(f"signed in: {email or '(email unknown)'} on project {s['project'][:8]}")
PY
    ;;
  signin-status)  # signin-status: whether this host holds the agent session, and since when (no value printed)
    python3 -I -c 'import json, os, sys, time
try: d = json.load(open(sys.argv[1]))
except Exception: print("signin: none"); sys.exit(3)
age = int(time.time() - os.stat(sys.argv[1]).st_mtime)
print("signin: %s, project %s, %d h old" % (d.get("email"), str(d.get("project"))[:8], age // 3600))' "$signin_file" ;;

  pair-up)  # pair-up OWNER [REF]: build the pair at REF (default the tip), its phone app and its tagged Mac app, warm
    # after the first; then (re)start its hold, which pairs them. Under the pair's drive lock.
    [[ -n "$pair" ]] || die "pair-up needs IOS_LIVE_PAIR"
    [[ -f "$signin_file" ]] || die "no agent session on $(hostname -s): ios-live signin $(hostname -s)"
    owner="${1:?pair-up OWNER [REF] [PATCH]}"; ref="${2:-origin/$branch}"; patch="${3:-}"; [[ -z "$patch" ]] || patch="$(abs "$patch")"
    # The holder rebuilds it; with no holder, anyone (the keeper puts it back at the tip that way).
    holder="$(lease show | python3 -I -c 'import json,sys; print(json.load(sys.stdin).get("owner",""))')"
    [[ -z "$holder" || "$holder" == "$owner" ]] || die "pair $pair is held by $holder"
    if [[ "${IOS_LIVE_LOCKED:-}" != "$drive_lock" ]]; then with_lock wait "$drive_lock" bash "$self" pair-up "$@"; fi
    t0=$(now_ms); tag="$(pair_tag "$pair")"
    base="$(checkout "$ref" "$patch")"; pick_xcode; ensure_xcodegen; keep_pair_runtimes || true
    build_ffi; gen_project; build_app; ensure_device; t1=$(now_ms)
    (ensure_axe_set) || echo "ios-live: the device-set AXe is missing; pair tap/tree/type build it at first use" >&2
    src_at "$base"  # the receipt names the commit src is at, as built
    state_set base="$base" patch="${patch:+$(shasum -a 256 "$patch" | cut -c1-12)}" owner="$owner" udid="$udid" \
      bundle_id="$bundle_id" app="$app" build_kind=plain last_kind=pair-up phone_build_ms=$((t1-t0)) >/dev/null
    # A warm mac-dd from another tip can fail on its own stale modules ("cannot find 'AccountsModel' in scope" on
    # cmux11s-mac-mini, 2026-12-01): one more build after clearing them, as cmux-next-ios-sim.sh does for dd-test.
    # A tip that does not compile (2026-12-01: three base compile reds in four hours, each fixed forward within the
    # hour) is built once more at the newer tip when there is one, phone app included; the base that failed is kept
    # (failed_base) so the hold's keeper builds again only once the tip moves past it.
    if ! IOS_LIVE_SILENCE_FILE="$root/logs/mac-build.log" build_slot_run "the Mac app build" - bash "$self" _pair-mac-build "$tag"; then
      mv "$root/logs/mac-build.log" "$root/logs/mac-build.first.log"
      if [[ "$ref" == "origin/$branch" && -z "$patch" && -z "${IOS_LIVE_PAIR_UP_AGAIN:-}" ]]; then
        git -C "$src" fetch --no-recurse-submodules -q origin "$branch" || true
        if [[ "$(git -C "$src" rev-parse -q --verify "origin/$branch^{commit}")" != "$base" ]]; then
          echo "ios-live: the Mac app did not build at ${base:0:12}; once more at the newer tip" >&2
          IOS_LIVE_PAIR_UP_AGAIN=1 exec bash "$self" pair-up "$@"
        fi
      fi
      # The clear's refusal or failure goes to the log: hidden, a refused mac-dd left the same stale module for
      # the second build (cmux10s-mac-mini pair 1, 2026-12-05).
      (cd "$src" && bash scripts/cmux-next/clear-stale-scheme-build-state.sh "$root/mac-dd") \
        >>"$root/logs/mac-build.first.log" 2>&1 || echo "ios-live: clearing $root/mac-dd failed (logs/mac-build.first.log)" >&2
      IOS_LIVE_SILENCE_FILE="$root/logs/mac-build.log" build_slot_run "the Mac app build" - bash "$self" _pair-mac-build "$tag" || { state_set failed_base="$base" failed_at="$(date +%s)" >/dev/null
        die "the Mac app did not build twice (logs $root/logs/mac-build{.first,}.log)"; }
    fi
    state_set mac_app="$root/mac-dd/Build/Products/Debug/cmux DEV $tag.app" tag="$tag" failed_base= heal_base= \
      mac_build_ms=$(( $(now_ms) - t1 )) total_ms=$(( $(now_ms) - t0 )) >/dev/null
    # The phone of another model or runtime is made again only here, as the hold restarts and pairs it. Made before
    # the Mac build, it left the running hold paired to a deleted phone, the new one without the app, and `pair list`
    # saying up, for the whole build (cmux25/1, 2026-12-07 01:44Z-02:3xZ).
    ensure_device --model; state_set udid="$udid" >/dev/null
    bash "$self" pair-install
    cat "$root/state.json" ;;
  _pair-mac-build)  # _pair-mac-build TAG: the tagged DEBUG Mac app into mac-dd/ (incremental after the first)
    tag="${1:?}"; cd "$src"
    {
      # Every build, not only when a submodule is missing: `checkout` moves the tree with `git checkout`, which
      # leaves a submodule where it was. cmux10s-mac-mini pair 1 kept ghostty-next at dc2b974 while the tip's
      # gitlink moved to eec9bac (2026-12-04 22:3xZ): cmux-tui failed on GHOSTTY_TERMINAL_SCREEN_DIGEST_VERSION
      # and reload.sh refused the dirty "M ghostty-next", so the pair stayed at 665b4149 and missed #73957.
      # At the gitlink already, this fetches nothing.
      for sub in ghostty ghostty-next; do
        submodule_at_gitlink "$sub" || exit 1
      done
      [[ -f GhosttyKit.xcframework/Info.plist ]] || ./scripts/download-prebuilt-ghosttykit.sh || exit 1
      ./scripts/ensure-metal-toolchain.sh || exit 1
      tui_client_env
      zig=/Users/Shared/cmux-build-fleet/tools/bin/zig; [[ -x "$zig" ]] || zig="${ZIG:-}"
      ZIG="$zig" CMUX_FLEET_BUILD_TAG="$tag" ./scripts/reload.sh --tag "$tag" --derived-data "$root/mac-dd" --no-global-cli-links
    } >"$root/logs/mac-build.log" 2>&1 ;;
  pair-install)  # pair-install: the pair's launchd agent (KeepAlive) in this user's GUI session, (re)started
    [[ -n "$pair" ]] || die "pair-install needs IOS_LIVE_PAIR"
    [[ -d "$(state_get mac_app)" ]] || die "pair $pair has no Mac app yet (pair-up)"
    label="com.cmux.ios-live.pair-$pair"; plist="$HOME/Library/LaunchAgents/$label.plist"
    mkdir -p "$HOME/Library/LaunchAgents" "$base_root/bin"
    cp "$self" "$base_root/bin/pair-host.sh.tmp" && mv "$base_root/bin/pair-host.sh.tmp" "$base_root/bin/pair-host.sh"
    cat >"$plist.tmp" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>$label</string>
  <key>ProgramArguments</key>
  <array><string>/bin/bash</string><string>$base_root/bin/pair-host.sh</string><string>_pair-hold</string></array>
  <key>EnvironmentVariables</key>
  <dict>
    <key>IOS_LIVE_ROOT</key><string>$base_root</string>
    <key>IOS_LIVE_PAIR</key><string>$pair</string>
    <key>PATH</key><string>/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin</string>
  </dict>
  <key>KeepAlive</key><true/>
  <key>RunAtLoad</key><true/>
  <key>ThrottleInterval</key><integer>30</integer>
  <key>ProcessType</key><string>Interactive</string>
  <key>StandardOutPath</key><string>$root/logs/hold.log</string>
  <key>StandardErrorPath</key><string>$root/logs/hold.log</string>
</dict>
</plist>
PLIST
    mv "$plist.tmp" "$plist"
    domain="gui/$(id -u)"
    launchctl bootout "$domain/$label" >/dev/null 2>&1 || true
    # bootout returns before the old job is gone; a bootstrap then fails with "5: Input/output error" (cmux10s-mac-mini
    # and cmux11s-mac-mini, 2026-12-01: the pair stayed down until a hand retry loaded it). Wait for it, then retry.
    for _ in 1 2 3 4 5 6 7 8 9 10; do launchctl print "$domain/$label" >/dev/null 2>&1 || break; sleep 1; done
    loaded=""
    for _ in 1 2 3 4 5; do
      launchctl bootstrap "$domain" "$plist" 2>/dev/null && { loaded=1; break; }
      sleep 2
    done
    [[ -n "$loaded" ]] || die "could not load $plist (is $(id -un) logged in to the GUI?)"
    (supervise_install) >&2 || true
    echo "pair $pair: $label loaded (log $root/logs/hold.log)" ;;
  _pair-hold)  # launchd's: one hold of the pair (cmux_next_pair_e2e.py --hold); it returns when the Mac app exits
    [[ -n "$pair" ]] || die "_pair-hold needs IOS_LIVE_PAIR"
    mac_app="$(state_get mac_app)"; bundle_id="$(state_get bundle_id)"; app="$(state_get app)"
    # Built means the bundle's Info.plist, not only its folder: a rebuild that stops mid-copy leaves the folder.
    if [[ ! -f "$mac_app/Contents/Info.plist" || ! -d "$app" ]]; then
      hold_heal  # with no holder and no build running, a pair-start at the tip (once per tip)
      echo "$(date -u +%FT%TZ) pair $pair: not built; waiting"; sleep 300; exit 1
    fi
    ensure_device
    echo "$(date -u +%FT%TZ) pair $pair: hold starts (Mac ${mac_app##*/}, phone $bundle_id)"
    for f in "$root/pair.json" "$root/rig-work" "$root/rig-out.prev"; do [[ ! -e "$f" ]] || mv "$f" "$root/.gone.$$.$(basename "$f")"; done
    [[ ! -d "$root/rig-out" ]] || mv "$root/rig-out" "$root/rig-out.prev"
    find "$root" -maxdepth 1 -name '.gone.*' -exec rm -rf {} + 2>/dev/null || true
    mkdir -p "$root/rig-work" "$root/rig-out"
    cd "$src"
    own_home "$root/home"
    exec env CMUX_CI_SIGNIN_FILE="$signin_file" CMUX_PAIR_E2E_DISCOVERY=0 python3 -I scripts/ci/cmux_next_pair_e2e.py \
      --hold "$root/pair.json" --mac-app "$mac_app" --ios-app "$app" --sims "$sims" --udid "$udid" --bundle-id "$bundle_id" \
      --work "$root/rig-work" --out "$root/rig-out" --summary "$root/rig-out/SUMMARY.md" ;;
  pair-take)  # pair-take OWNER [MIN]: the pair's lease (default 15 min), as `lease take`, but a reserved pair
    # (pair-reserve) takes only its person and their agents (NAME, NAME/*) until NAME has left it idle IDLE_H hours;
    # then anyone may, and NAME's next take still wins once that lease ends. Exit 3: held or reserved.
    [[ -n "$pair" ]] || die "pair-take needs IOS_LIVE_PAIR"
    owner="${1:?pair-take OWNER [MIN]}"
    # A pair that is not up (building, or its hold failing) is skipped like a held one, so `ios-live pair` goes on to
    # one that answers (2026-12-01: it took aws-m4pro-7/1 mid-build while two pairs were up); your own lease renews.
    if [[ "${IOS_LIVE_PAIR_TAKE_DOWN:-}" != 1 && "$(lease show | python3 -I -c 'import json,sys; print(json.load(sys.stdin).get("owner",""))' 2>/dev/null)" != "$owner" ]] \
      && ! bash "$self" pair-status 2>/dev/null | grep -q '"up": true'; then
      echo "ios-live: pair $pair is not up (building or restarting; ios-live pair list)" >&2; exit 3
    fi
    if [[ -f "$root/reserved.json" ]]; then
      python3 -I -c 'import json, os, sys, time
r = json.load(open(sys.argv[1])); name, idle_h = r["for"], float(r.get("idle_h", 4))
owner, log, label = sys.argv[2], sys.argv[3], sys.argv[4]
if owner == name or owner.startswith(name + "/"): sys.exit(0)
last = r.get("since", 0)
try:
    for line in open(log):
        e = json.loads(line)
        if e.get("slot") == label and str(e.get("owner", "")).split("/")[0] == name: last = max(last, e.get("ts", 0))
except OSError: pass
idle = (time.time() - last) / 3600
if idle >= idle_h: sys.exit(0)
print("ios-live: pair %s is reserved for %s (idle %.1f h of %.0f h before others may take it)" % (label, name, idle, idle_h), file=sys.stderr)
sys.exit(3)' "$root/reserved.json" "$owner" "$base_root/leases.jsonl" "pair/$pair" || exit 3
    fi
    lease take "$owner" "${2:-15}" || exit 3 ;;
  pair-reserve)  # pair-reserve NAME [IDLE_H] | pair-reserve --clear: keep the pair for NAME and NAME/* (default 4 h idle)
    [[ -n "$pair" ]] || die "pair-reserve needs IOS_LIVE_PAIR"
    if [[ "${1:-}" == --clear ]]; then [[ ! -f "$root/reserved.json" ]] || mv "$root/reserved.json" "$root/reserved.json.cleared"; echo "pair $pair: shared"; exit 0; fi
    [[ "${1:-}" =~ ^[a-z0-9][a-z0-9._-]{0,31}$ ]] || die "pair-reserve NAME [IDLE_H]"
    printf '{"for": "%s", "idle_h": %s, "since": %s}\n' "$1" "${2:-4}" "$(date +%s)" >"$root/reserved.json"
    echo "pair $pair: reserved for $1 (others after ${2:-4} h idle)" ;;
  pair-reset|pair-start)  # pair-reset: with no holder, the pair back at the tip with no patch; pair-start: build and
    # start it at the tip whatever it runs now (`ios-live pair setup`). Both detached (pair-up ios-live-pair-keeper): a
    # cold pair-up (both apps, the cmux-tui client) runs past reach's 1800 s command bound (2026-12-01, three hosts).
    [[ -n "$pair" ]] || die "$cmd needs IOS_LIVE_PAIR"
    [[ "$cmd" == pair-start ]] && { ensure_axe_set; keep_pair_runtimes || true; }  # setup leaves the host with every tool a pair's commands use
    [[ "$cmd" == pair-reset ]] && [[ "$(state_get patch)" == "" || "$(state_get patch)" == none ]] && [[ "$(state_get base)" == "$(git -C "$src" rev-parse -q --verify "origin/$branch" 2>/dev/null)" ]] \
      && { echo "pair $pair: already at the tip"; exit 0; }
    mkdir -p "$root/logs"
    python3 -I -c 'import os, sys
if os.fork(): sys.exit(0)
os.setsid()
if os.fork(): sys.exit(0)
fd = os.open(sys.argv[1], os.O_WRONLY | os.O_CREAT | os.O_APPEND, 0o644)
os.dup2(os.open(os.devnull, os.O_RDONLY), 0); os.dup2(fd, 1); os.dup2(fd, 2)
os.execvp("bash", ["bash"] + sys.argv[2:])' "$root/logs/reset.log" "$self" pair-up ios-live-pair-keeper
    echo "pair $pair: building and starting at the tip, detached (log $root/logs/reset.log; \`ios-live pair list\` says up)" ;;
  video)  # video SECONDS OUT.mp4: the device's screen for SECONDS (1-120), H.264 (read-only)
    secs="${1:-10}"; [[ "$secs" =~ ^[0-9]+$ ]] && (( secs >= 1 && secs <= 120 )) || die "video SECONDS (1-120)"
    # On a full Data volume simctl records nothing and says nothing (cmux12s-mac-mini, 2026-12-04 16:58Z: a 0 B video).
    # Under video_min_free GiB no recording starts, and an empty recording says when the disk is full.
    video_min_free=2
    below_floor || true
    if [[ "$data_free" =~ ^[0-9]+$ ]] && (( data_free < video_min_free )); then
      die "$(hostname -s): Data $data_free GiB free, under the $video_min_free GiB a recording needs; no video"
    fi
    out="$HOME/${2:?video SECONDS OUT}"; ensure_device
    xcrun simctl --set "$sims" io "$udid" recordVideo --codec h264 --force "$out" >/dev/null 2>&1 & vp=$!
    # A recording that already ended (it failed at once) leaves nothing to stop: that kill's failure must not end this
    # under set -e before the reason below.
    sleep "$secs"; kill -INT "$vp" 2>/dev/null || true; wait "$vp" 2>/dev/null || true
    if [[ ! -s "$out" ]]; then
      below_floor || true
      if [[ "$data_free" =~ ^[0-9]+$ ]] && (( data_free < video_min_free )); then
        die "no video was written: the disk is full ($(hostname -s): Data $data_free GiB free)"
      fi
      die "no video was written"
    fi
    echo "$out" ;;
  pair-grid)  # pair-grid: the Mac terminal's grid and the phone's, as text rows, and whether they match (read-only).
    # Uses the pair's own scripts/ci/ios_grid_parity.py (the grid probe, cmux#70827); a base without it says so.
    [[ -n "$pair" && -f "$root/pair.json" ]] || die "pair $pair is not up"
    grep -q -- '"--dump"' "$src/scripts/ci/ios_grid_parity.py" 2>/dev/null \
      || die "this pair's base ($(state_get base | cut -c1-12)) has no grid dump (scripts/ci/ios_grid_parity.py --dump, after cmux#70827)"
    # The phone may be relaunched on the Mac's terminal with its grid probe on: with the host's session, as launch does.
    signin_export
    cd "$src" && python3 -I scripts/ci/ios_grid_parity.py --dump "$root/pair.json" ;;
  pair-status)  # pair-status: one JSON line, up or not, since when, the Mac app's pid and the phone (read-only)
    [[ -n "$pair" ]] || die "pair-status needs IOS_LIVE_PAIR"
    python3 -I -c 'import json, os, sys, time
root = sys.argv[1]
def load(n):
    try: return json.load(open(os.path.join(root, n)))
    except Exception: return {}
p, s, lease = load("pair.json"), load("state.json"), load("lease/owner.json")
up = False
if p:
    try: os.kill(int(p["mac_pid"]), 0); up = True
    except Exception: up = False
held = lease if lease.get("until", 0) > time.time() else {}
print(json.dumps({"pair": int(sys.argv[2]), "host": sys.argv[3], "up": up, "tag": s.get("tag"),
    "base": (s.get("base") or "")[:12], "paired_at": p.get("paired_at"), "mac_pid": p.get("mac_pid"),
    "mac_id": (p.get("mac_id") or "")[:8], "phone_bundle": s.get("bundle_id"), "udid": s.get("udid"),
    "holder": held.get("owner"), "until": held.get("until"), "reserved_for": load("reserved.json").get("for"),
    "now": int(time.time())}))' "$root" "$pair" "$(hostname -s)" ;;
  pair-mac-shot)  # pair-mac-shot OUT.png: the pair's Mac app window (read-only)
    [[ -n "$pair" && -f "$root/pair.json" ]] || die "pair $pair is not up"
    out="${1:-$root/mac-shot.png}"; [[ "$out" == /* ]] || out="$PWD/$out"  # the app resolves --out from its own cwd
    # The app's own capture (`cmux window screenshot`, over its control socket): no Screen Recording grant, and it works
    # from a reach (ssh) session, where screencapture has no WindowServer ("could not create image from window",
    # cmux10s-mac-mini, 2026-12-01). Private areas come back masked grey, as for any agent.
    sock="$(python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1])).get("socket",""))' "$root/pair.json")"
    mac_app="$(state_get mac_app)"; rm -f "$out"
    env -i HOME="$HOME" PATH=/usr/bin:/bin:/usr/sbin:/sbin CMUX_NEXT_SOCKET_PATH="$sock" CMUX_QUIET=1 \
      TMPDIR="$(getconf DARWIN_USER_TEMP_DIR)" "$mac_app/Contents/Resources/bin/cmux" window screenshot --out "$out" >/dev/null 2>&1 || true
    if [[ ! -s "$out" ]]; then
      pid="$(python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1]))["mac_pid"])' "$root/pair.json")"
      # Else the app's largest normal window (CGWindowList), else the whole screen (a GUI session's own shell).
      wid="$(swift -e 'import CoreGraphics
let pid = Int(CommandLine.arguments[1])!
let all = CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as? [[String: Any]] ?? []
func width(_ w: [String: Any]) -> Double { (w[kCGWindowBounds as String] as? [String: Double])?["Width"] ?? 0 }
let mine = all.filter { ($0[kCGWindowOwnerPID as String] as? Int) == pid && ($0[kCGWindowLayer as String] as? Int) == 0 }
print(mine.max { width($0) < width($1) }?[kCGWindowNumber as String] as? Int ?? 0)' "$pid" 2>/dev/null || echo 0)"
      if [[ "$wid" =~ ^[1-9][0-9]*$ ]]; then screencapture -x -o -l "$wid" "$out"; else screencapture -x "$out"; fi
    fi
    [[ -s "$out" ]] || die "no Mac screenshot (the app's window screenshot and screencapture both failed)"
    echo "$out" ;;

  measure-start)  # measure-start [MAX_PHONES] [MAC_COPIES] [SAMPLE_S] [--keep]: start measure-slots.py in the background; prints ID
    # How many warm phones this host holds by memory pressure (scripts/ios-live/measure-slots.py, at host.sh's own
    # commit). It runs in its own simulator set, so no slot's device is touched; one reach call cannot last the run,
    # so the client polls measure-status ID.
    mdir="$(dirname "$self")"; mpy="$mdir/measure-slots.py"; sha="$(basename "$mdir")"
    if [[ ! -s "$mpy" ]]; then
      p="$sha:scripts/ios-live/measure-slots.py"
      { GIT_NO_LAZY_FETCH=1 git -C "$mirror" show "$p" 2>/dev/null || GIT_NO_LAZY_FETCH=1 git -C "$base_root/src" show "$p" 2>/dev/null \
          || git -C "$base_root/hostsh.git" fetch --no-recurse-submodules -q --depth 1 --filter=blob:none origin "$sha" 2>/dev/null \
          && git -C "$base_root/hostsh.git" show "$p" 2>/dev/null; } >"$mpy.tmp" && [[ -s "$mpy.tmp" ]] && mv "$mpy.tmp" "$mpy" \
        || { rm -f "$mpy.tmp"; die "no measure-slots.py at ${sha:0:12} (push it)"; }
    fi
    id="$(date -u +%Y%m%dT%H%M%SZ)"; mkdir -p "$base_root/logs"
    nohup python3 -I "$mpy" "$base_root" "$base_root/logs/measure-$id.json" "${1:-12}" "${2:-2}" "${3:-60}" ${4:+"$4"} \
      >"$base_root/logs/measure-$id.log" 2>&1 </dev/null &
    echo "$id" ;;
  measure-status)  # measure-status ID: the run's JSON so far ("state": running | done | failed), and its log's tail when failed
    f="$base_root/logs/measure-${1:?measure-status ID}.json"
    if [[ -s "$f" ]]; then cat "$f"; else echo '{"state": "starting"}'; tail -n 5 "${f%.json}.log" 2>/dev/null >&2 || true; fi ;;
  *) die "unknown command $cmd" ;;
esac
