#!/usr/bin/env bash
# nightly.yml macos-matrix-nightly: the exact DMG the nightly would put on the cmux NEXT feed, launched in a macOS VM
# of each supported major before any appcast names it.
#
# usage: macos-matrix-gate.sh [--majors LIST] DMG
#        macos-matrix-gate.sh [--majors LIST] --artifact KEY=NAME[,KEY=NAME] --producers JOB[,JOB]
#   --majors checks only those images.json majors (a leg of the pool, nightly.yml macos-matrix-vm); every major
#   without it.
#   With --artifact it waits for this run's artifact NAME (the DMG a producer job hands over; the first KEY as soon
#   as it is there, a later one only once every producer finished, as publication prefers them), says which KEY it
#   checked (checked=own or recovered), and stops with no verdict when every producer finished without one (that
#   build is not published either).
#
# Why (Lawrence, 2026-12-02): NIGHTLY 4690968277401 stopped in dyld before main on every macOS 15 Mac (a strong
# import of os.Logger.isEnabled, 898dc173). The fresh-home launch smoke runs on the nightly Mac's own macOS (27),
# so it could not see it. This runs scripts/fuzz/macos-matrix/vm.sh --suite basics on the DMG in a Tart VM per
# images.json major (14.0, 14, 15, 26, 27): launch, Home and Chief, a terminal that runs a command, a browser tab
# that loads a page, Cmd+T and typing in the omnibar, a split, Settings, quit and relaunch restores the session,
# with a screenshot per check.
#
# Where (Lawrence, 2026-12-03): "the gate runs on [a fleet Mac] as its own fleet job, and nightly publish waits
# on that job's verdict ... Run one version at a time. Fetch one image, run it, delete it, then the next. That
# keeps the Mac above its 100 GB floor without exempting it." So, one major at a time:
#   fetch   its pinned image (ref@digest) into a Tart home of its own, NIGHTLY_MATRIX_ROOT/cache/<major>, only
#           when the free disk stays at or above NIGHTLY_MATRIX_FLOOR_GB (100) with the image on it
#           (macos_matrix_gate.py need-gb); NIGHTLY_MATRIX_PULL_STREAMS (4) streams, so the host's uplink keeps
#           room for its runners' own connections (12 streams took them offline, 2026-12-03);
#   run     vm.sh on that major; a FAIL runs a second time on the same image (one flaky VM never holds a build);
#   keep    the clone goes; the image stays cached for the next nightly (Leo, 2026-12-03: keep the pinned images on
#           the VM hosts and clone them per run, not a 34.7 GB, 13.5 min download per version per night). A cached
#           image is fetched again only when its pin changes; when a fetch would cross the floor, the least recently
#           used other images go first, then the host's reclaimer runs. The floor never moves.
# The largest image is fetched first, by the host preflight before the DMG wait. Tart comes from NIGHTLY_MATRIX_TART_BIN, or the
# images.json release unpacked to NIGHTLY_MATRIX_ROOT/tools/tart-<version>/ (downloaded and sha256-checked once).
#
# The pool (2026-12-04, docs/ci/nightly-workflow-notes/2026-12-04-macos-matrix-pool.md; Leo: "A host problem why dont
# we move them to more macs too?"): each major is a leg of its own on a host of .github/macos-vm-pool.json, so jobs
# may share a host. Each takes one of the host's VM slots (NIGHTLY_MATRIX_VM_SLOTS, the router's count of the
# label's online runners, else 2, the two macOS guests a Mac may run; $root/slots/N with the holder's pid, a dead holder's slot is taken over) around
# vm.sh, pulls one at a time ($root/slots/fetch), and marks the majors it uses ($root/inuse/MAJOR@PID): no job
# sweeps, evicts or deletes the clones of a major a live job uses. verdict=noroom (exit 0) when an image does not fit
# above the floor even after the LRU eviction and the reclaimer, no VM slot came free in time, or the image did not come
# down within its bound (the pull then goes on in the background, warm): the host's problem,
# so nightly.yml runs that major again on the route's fallback host instead of holding the build. leg.json in the
# evidence says {major, host, leg, verdict, reason, seconds, checked}.
#
# Exit 0 and verdict=pass only when every major passed. Anything else is exit 1 (the job fails and the signing
# job's wait holds the build): a FAIL on both attempts, a crash report, an image that could not be fetched or
# would cross the disk floor, a VM that did not boot, a harness fault, the time bound (NIGHTLY_MATRIX_SECONDS,
# 7200, from when the DMG arrived). A cannot-run stops the remaining majors; a FAIL does not, so one nightly names
# every macOS it breaks. verdict=none (exit 0) when there was nothing to check, or when NIGHTLY_MATRIX_WAITER_JOB
# (the signing job) finished and nobody waits for the verdict any more.
#
# Evidence goes to $RUNNER_TEMP/macos-matrix (attempt-N/<major>/shot-<check>.png, result.json, the vm.sh log,
# crash reports; nightly.yml uploads it) and the job summary. Every process of a run is in a process group of its
# own and is stopped at its bound, and no clone or image outlives the step, except a pull its bound cut, which goes on
# outside the job to warm the host's cache (warm, below).
set -uo pipefail

ci="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
matrix_dir="$(cd "$ci/../fuzz/macos-matrix" 2>/dev/null && pwd)"
images="$matrix_dir/images.json"
vm_sh="${NIGHTLY_MATRIX_VM_SH:-$matrix_dir/vm.sh}"
dir="${RUNNER_TEMP:?}/macos-matrix"
# The VM image cache's own APFS volume with a size quota (hq mini-ops/ops/vm-image-volume.sh; Leo, 2026-12-04: "ok then"
# to giving the VM image cache on fleet Macs its own volume with a quota, so a cache that grows cannot take the disk free
# CI jobs need). A Mac that has it keeps the cache there; the 100 GB floor guards the data volume, which a pull no longer
# writes to, so on the volume a fetch needs only the image's size free on the volume (df of a quota volume is the quota's
# remainder, capped by the container's free space) and the host's reclaimer, which frees the data volume, is not asked.
image_volume="${NIGHTLY_MATRIX_IMAGE_VOLUME:-/Volumes/cmux-vm-images}"
if [ -z "${NIGHTLY_MATRIX_ROOT:-}" ] && [ -d "$image_volume/cmux-macos-matrix" ] && [ -w "$image_volume/cmux-macos-matrix" ]; then
  root="$image_volume/cmux-macos-matrix"
else
  root="${NIGHTLY_MATRIX_ROOT:-/Users/Shared/cmux-macos-matrix}"
fi
cache="$root/cache"
floor="${NIGHTLY_MATRIX_FLOOR_GB:-100}"
on_volume=0
case "$root" in "$image_volume"/*) on_volume=1; floor=0 ;; esac
streams="${NIGHTLY_MATRIX_PULL_STREAMS:-4}"
pull_s="${NIGHTLY_MATRIX_PULL_SECONDS:-1800}"
waiter="${NIGHTLY_MATRIX_WAITER_JOB:-}"
host_label="${NIGHTLY_MATRIX_HOST_LABEL:-$(hostname -s 2>/dev/null)}"
leg="${NIGHTLY_MATRIX_LEG:-primary}"
slot_wait_s="${NIGHTLY_MATRIX_SLOT_WAIT_SECONDS:-1800}"
mkdir -p "$dir" "$cache" "$root/slots" "$root/inuse"

artifact="" producers="" dmg="" only=""
while [ $# -gt 0 ]; do
  case "$1" in
    --artifact) artifact="$2"; shift ;;
    --producers) producers="$2"; shift ;;
    --majors) only="$2"; shift ;;
    *) dmg="$1" ;;
  esac
  shift
done
[ -n "$dmg" ] || [ -n "$artifact" ] || { echo "usage: macos-matrix-gate.sh DMG | --artifact KEY=NAME,... --producers JOBS" >&2; exit 2; }
# The API token, kept out of the environment: the signing guard below unsets GH_TOKEN, and only the gate's own
# GitHub reads get it back (never vm.sh, Tart or the app).
api_token="${GH_TOKEN:-}"
unset GH_TOKEN

summary() { printf '%s\n' "$@" >> "${GITHUB_STEP_SUMMARY:-/dev/null}"; }
output() { echo "$1=$2" >> "${GITHUB_OUTPUT:-/dev/null}"; }
gate() { python3 -I "$ci/macos_matrix_gate.py" "$@"; }
gh_gate() { GH_TOKEN="$api_token" python3 -I "$ci/macos_matrix_gate.py" "$@"; }
# bounded SECONDS CMD...: CMD in a process group of its own; past SECONDS the group gets SIGTERM, then SIGKILL 60 s
# later (vm.sh stops and deletes its VM on TERM). Exit 124 when it was cut. A TERM or INT to bounded (the step
# cancelled or past its timeout) goes on to the group.
bounded() {
  /usr/bin/perl -e 'my $s = shift; my $pid = fork; if (!$pid) { setpgrp(0, 0); exec @ARGV; exit 127 }
    $SIG{TERM} = $SIG{INT} = sub { kill "TERM", -$pid; waitpid($pid, 0); exit 143 };
    my $ok = eval { local $SIG{ALRM} = sub { die "t\n" }; alarm($s > 0 ? $s : 1); waitpid($pid, 0); alarm 0; 1 };
    if (!$ok) { kill "TERM", -$pid; my $g = eval { local $SIG{ALRM} = sub { die "t\n" }; alarm 60; waitpid($pid, 0); alarm 0; 1 };
      if (!$g) { kill "KILL", -$pid; waitpid($pid, 0) } exit 124 }
    exit($? & 127 ? 128 + ($? & 127) : $? >> 8)' "$@"
}
# GB free as macOS counts it for a write that must happen (NSURLVolumeAvailableCapacityForImportantUsageKey): df's
# figure plus the purgeable space (local Time Machine snapshots, evictable caches) the system gives back as a pull
# writes. df alone undercounts a laptop host by tens of GB (2026-12-03: 258 GB by df, 413 GB for important use, on a
# MacBook Air). df's figure when the system call is not available. NIGHTLY_MATRIX_FREE_DF=1 measures df only.
free_gb() {
  local kb gb
  kb="$(df -k "$root" 2>/dev/null | awk 'NR == 2 { print $4 }')"
  [ -n "$kb" ] || return 0
  gb=$(( kb * 1024 / 1000000000 ))
  if [ "${NIGHTLY_MATRIX_FREE_DF:-0}" != 1 ] && [ "$on_volume" = 0 ] && [ -x /usr/bin/osascript ]; then
    local important
    important="$(bounded 20 /usr/bin/osascript -l JavaScript -e 'function run(a) { ObjC.import("Foundation");
      var r = $.NSURL.fileURLWithPath(a[0]).resourceValuesForKeysError(["NSURLVolumeAvailableCapacityForImportantUsageKey"], null);
      var v = r ? ObjC.unwrap(r.objectForKey("NSURLVolumeAvailableCapacityForImportantUsageKey")) : 0;
      return String(Math.floor((v || 0) / 1e9)); }' "$root" 2>/dev/null)"
    case "$important" in ''|*[!0-9]*) ;; *) [ "$important" -gt "$gb" ] && gb="$important" ;; esac
  fi
  echo "$gb"
}
# alive PID: a live process (another job's gate on this host).
alive() { [ -n "$1" ] && [ "$1" -gt 0 ] 2>/dev/null && kill -0 "$1" 2>/dev/null; }
# in_use_elsewhere MAJOR: a live gate other than this one uses MAJOR's image on this host (its marker
# $root/inuse/MAJOR@PID); a dead one's marker goes.
in_use_elsewhere() {
  local f pid busy=1
  for f in "$root/inuse/$1@"*; do
    [ -e "$f" ] || continue
    pid="${f##*@}"
    [ "$pid" = "$$" ] && continue
    if alive "$pid"; then busy=0; else rm -f "$f"; fi
  done
  return "$busy"
}
mark_in_use() { : > "$root/inuse/$1@$$"; }
# take_slot NAME_PREFIX COUNT SECONDS: the first free $root/slots/NAME_PREFIX<N> (mkdir is atomic) with this gate's pid
# in it; a slot whose holder is dead is taken over. Prints the slot; exit 1 when none came free within SECONDS.
take_slot() {
  local prefix="$1" count="$2" until=$(( SECONDS + $3 )) n slot pid
  [ "$count" -ge 1 ] 2>/dev/null || count=1
  while :; do
    for n in $(seq 1 "$count"); do
      slot="$root/slots/$prefix$n"
      if mkdir "$slot" 2>/dev/null; then echo "$$" > "$slot/pid"; echo "$slot"; return 0; fi
      pid="$(cat "$slot/pid" 2>/dev/null)"
      # A slot with no pid yet is being taken; one older than a minute with none is a holder that died in between.
      if { [ -n "$pid" ] && ! alive "$pid"; } || { [ -z "$pid" ] && [ -n "$(find "$slot" -maxdepth 0 -mmin +1 2>/dev/null)" ]; }; then
        [ "$(cat "$slot/pid" 2>/dev/null)" = "$pid" ] && rm -rf "$slot"
        # Take the freed slot in this pass: left to the next one, a deadline that SECONDS crossed meanwhile (a short
        # wait, a loaded host) returns 1, a noroom with the slot free (cmux-infra run 48358880840).
        if mkdir "$slot" 2>/dev/null; then echo "$$" > "$slot/pid"; echo "$slot"; return 0; fi
      fi
    done
    [ "$SECONDS" -lt "$until" ] || return 1
    sleep 5
  done
}
release_slot() { [ -n "${1:-}" ] && [ "$(cat "$1/pid" 2>/dev/null)" = "$$" ] && rm -rf "$1"; return 0; }
# The VM slots of this host: NIGHTLY_MATRIX_VM_SLOTS (the router's count of this label's online runners), else 2.
vm_slots="${NIGHTLY_MATRIX_VM_SLOTS:-2}"
case "$vm_slots" in ''|*[!0-9]*|0) vm_slots=2 ;; esac
# The pinned digest of a major (images.json).
pinned_digest() {
  python3 -I -c 'import json,sys
print(next((i["digest"] for i in json.load(open(sys.argv[1]))["images"] if i["major"] == sys.argv[2]), ""))' "$images" "$1"
}
# held MAJOR: its Tart home holds the pinned image (a finished pull: the OCI list names the digest).
held() {
  local home="$cache/$1" digest
  [ -d "$home" ] && [ -n "${tart:-}" ] || return 1
  digest="$(pinned_digest "$1")"
  [ -n "$digest" ] && TART_HOME="$home" bounded 60 "$tart" list --source oci --quiet 2>/dev/null | grep -qF "$digest"
}
# Delete one major's clones (vm.sh names them fuzz-<major>-<its pid>); its cached image stays.
drop_clones() {
  local home="$cache/$1" vm
  [ -d "$home" ] && [ -n "${tart:-}" ] || return 0
  in_use_elsewhere "$1" && return 0  # another live job's VM runs off this image
  for vm in $(TART_HOME="$home" bounded 30 "$tart" list --source local --quiet 2>/dev/null | grep -E '^fuzz-[0-9.]+-[0-9]+$'); do
    TART_HOME="$home" bounded 60 "$tart" stop "$vm" --timeout 20 >/dev/null 2>&1
    TART_HOME="$home" bounded 60 "$tart" delete "$vm" >/dev/null 2>&1
  done
}
# Delete one major's clones and its whole Tart home (its cached image too).
evict() {
  local home="$cache/$1"
  [ -d "$home" ] || return 0
  if in_use_elsewhere "$1"; then echo "macOS $1's image is in use by another job on this host: kept"; return 1; fi
  drop_clones "$1"
  rm -rf "$home"
}
# make_space_from_cache MAJOR NEED: evict other majors' cached images, least recently used first, until NEED GB more
# fits above the floor. The cache holds what fits; the floor never moves.
make_space_from_cache() {
  local keep="$1" need="$2" home m
  # shellcheck disable=SC2045  # oldest first by mtime; the cache holds only major names
  for home in $(ls -dtr "$cache"/*/ 2>/dev/null); do
    m="$(basename "$home")"
    [ "$m" = "$keep" ] && continue
    in_use_elsewhere "$m" && continue
    [ $(( $(free_gb) - need )) -lt "$floor" ] || return 0
    echo "evicting the cached macOS $m image (least recently used) to make room for macOS $keep"
    evict "$m"
  done
}
cleanup() {
  local slot
  # Every slot this gate holds.
  for slot in "$root/slots"/*; do release_slot "$slot"; done
  local home m
  # Cached images stay for the next run; clones and any home without a finished pull of its pin go, unless another
  # live job on this host uses that major.
  for home in "$cache"/*; do
    [ -e "$home" ] || continue
    m="$(basename "$home")"
    in_use_elsewhere "$m" && continue
    if held "$m"; then drop_clones "$m"; else evict "$m"; fi
  done
  rm -f "$root/inuse/"*"@$$"
  rm -rf "${zip:-}" "$dir/dmg" "$dir/dmg.zip" "$dir"/attempt-*/work-*  # the evidence upload takes what is left
}
trap cleanup EXIT
# Each phase is named; the step's timeout (or a cancel) ends the leg as cannot-run "hung at <phase>", so the leg's
# report says where it stood instead of a bare cancel (Leo, 2026-12-06: "HOW ARE YOU NOT GOING IN TO THESE JOBS AND
# LOOKING IN TO THE GRANULAR INDIVIDUAL FUCKING JOBS").
phase="start"
reason=""
# set_phase NAME: the phase this leg is in, also in $dir/phase for the step after a timeout (nightly.yml).
set_phase() { phase="$1"; mkdir -p "$dir" 2>/dev/null; printf '%s
' "$1" > "$dir/phase" 2>/dev/null; return 0; }
hung() {
  trap - TERM INT
  reason="hung at $phase"
  echo "::error title=nightly-next macOS matrix::hung at $phase on $host_label (the step's timeout or a cancel)"
  summary "### macOS matrix: hung at $phase on $host_label"
  finish cannot-run 143
}
trap hung TERM INT
finish() {  # finish VERDICT EXIT-CODE
  output verdict "$1"
  # leg.json: what nightly.yml's retry route and aggregator read (the evidence keeps it too).
  python3 -I -c 'import json,sys
a = sys.argv[1:]
print(json.dumps({"major": a[0], "host": a[1], "leg": a[2], "verdict": a[3], "reason": a[4], "seconds": int(a[5]),
                  "checked": a[6]}))' "${only:-${majors:-all}}" "$host_label" "$leg" "$1" "${reason:-}" "$SECONDS" \
    "$(sed -n 's/^checked=//p' "${GITHUB_OUTPUT:-/dev/null}" 2>/dev/null | tail -1)" > "$dir/leg.json" 2>/dev/null
  exit "$2"
}
# A primary leg that could not check on its host exits 0: the route's fallback host takes the major, and the
# aggregating job (macos-matrix-nightly) decides. Anywhere else it holds the build here.
cannot_run() {
  reason="$1"
  if [ -n "$only" ] && [ "$leg" = primary ]; then
    echo "::warning title=nightly-next macOS matrix::$1 on $host_label; the fallback host checks macOS $only"
    summary "### macOS matrix: cannot-run on $host_label" "" "$1"
    finish cannot-run 0
  fi
  echo "::error title=nightly-next macOS matrix::$1; the build is not published"
  summary "### macOS matrix: cannot-run" "" "$1"
  finish cannot-run 1
}
noroom() {
  reason="$1"
  echo "::warning title=nightly-next macOS matrix::$1 on $host_label${only:+; the fallback host checks macOS $only}"
  summary "### macOS matrix: noroom on $host_label" "" "$1"
  # Only a leg has a fallback host; the whole matrix on one host holds the build, as before.
  [ -n "$only" ] && finish noroom 0
  finish noroom 1
}

# Tart: the pinned release, unpacked once under the root.
tart="${NIGHTLY_MATRIX_TART_BIN:-}"
if [ -z "$tart" ]; then
  read -r tart_version tart_url tart_sha < <(python3 -I -c 'import json,sys; t=json.load(open(sys.argv[1]))["tart"]; print(t["version"], t["url"], t["sha256"])' "$images")
  tart="$root/tools/tart-$tart_version/tart.app/Contents/MacOS/tart"
  if [ ! -x "$tart" ]; then
    # Per job, then moved into place: two jobs on one host may unpack it at once.
    dl="$root/tools/dl-$$"
    mkdir -p "$dl/x"
    bounded 300 curl -fsSL --retry 3 -o "$dl/tart.tgz" "$tart_url" \
      && [ "$(shasum -a 256 "$dl/tart.tgz" | cut -d' ' -f1)" = "$tart_sha" ] \
      && tar -xzf "$dl/tart.tgz" -C "$dl/x" && { mv "$dl/x" "$root/tools/tart-$tart_version" 2>/dev/null || [ -x "$tart" ]; }
    rm -rf "$dl"
  fi
fi
[ -x "$tart" ] || cannot_run "no Tart at $tart (images.json's release could not be fetched or its sha256 did not match)"
[ -x "$vm_sh" ] || cannot_run "the matrix tooling has no scripts/fuzz/macos-matrix/vm.sh"
# Bundle code runs only in the guests, but the DMG is opened on this host: no signing keychain may be left.
# shellcheck source=/dev/null
source "$ci/lib/signing-runtime-guard.sh"
cmux_signing_runtime_guard || cannot_run "a signing keychain is still present in this job"

# What an earlier job left: its clones go; an image stays only while it is a finished pull of its major's current pin
# (a pin change or a cut pull is deleted, and a major images.json no longer names goes too).
# A major another live job on this host uses (its marker; set before its pull) is left alone.
for home in "$cache"/*; do
  [ -e "$home" ] || continue
  m="$(basename "$home")"
  in_use_elsewhere "$m" && continue
  if held "$m"; then drop_clones "$m"; else evict "$m"; fi
done

read -r majors skipped < <(gate majors --images "$images" --host-os "$(sw_vers -productVersion)") \
  || cannot_run "images.json could not be read"
if [ -n "$only" ]; then
  for m in ${only//,/ }; do
    case ",$majors,$skipped," in *",$m,"*) ;; *) cannot_run "images.json has no macOS $m" ;; esac
    case ",$skipped," in *",$m,"*) cannot_run "this host cannot run a macOS $m guest (a guest needs a host of at least its major)" ;; esac
  done
  majors="$only" skipped=-
fi
[ "$skipped" = - ] || cannot_run "this host cannot run a macOS $skipped guest (a guest needs a host of at least its major)"
for m in ${majors//,/ }; do mark_in_use "$m"; done
# The largest image first: it comes down while the build is still compiled and signed.
read -r -a list < <(for m in ${majors//,/ }; do echo "$(gate need-gb --images "$images" --major "$m") $m"; done | sort -rn -s -k1,1 | awk '{ printf "%s ", $2 }')

# make_room GB: ask the host's own reclaimer (cmux-disk, the fleet's glaeda-disk) to free GB before an image comes
# down. It deletes only what its verdicts call reproducible and idle (job leftovers, build caches, old logs) and
# stops at the need. Why (2026-12-03, run 47187656696): the gate's Mac sat at 135 GB free, 8 GB short of the 43 GB
# macOS 27 image plus the 100 GB floor, while its caches held more than that; the gate refused the fetch and the
# nightly went unpublished. The floor itself stays: a host still short after the pass is refused as before.
# NIGHTLY_MATRIX_RECLAIM_BIN names another reclaimer (tests); none on the host: nothing to do.
make_room() {
  local want="$1" bin="${NIGHTLY_MATRIX_RECLAIM_BIN-}" before
  if [ -z "${NIGHTLY_MATRIX_RECLAIM_BIN+x}" ]; then
    bin="$(command -v cmux-disk 2>/dev/null || true)"
    [ -n "$bin" ] || [ ! -x "/Users/$(id -un)/.local/bin/cmux-disk" ] || bin="/Users/$(id -un)/.local/bin/cmux-disk"
  fi
  [ -n "$bin" ] && [ -x "$bin" ] || { echo "no cmux-disk on this host to make room for $want GB"; return 0; }
  before="$(free_gb)"
  echo "$before GB free, under the $want GB this fetch needs with the floor: $bin --pressure --apply --need $want"
  bounded "${NIGHTLY_MATRIX_RECLAIM_SECONDS:-900}" "$bin" --pressure --apply --need "$want" > "$dir/make-room.log" 2>&1
  echo "make room: exit $?, $(free_gb) GB free (was $before; make-room.log)"
}

# fetch MAJOR SECONDS: its pinned image into its own Tart home, within SECONDS. Refused when the free disk would go
# under the floor.
# Exit 2 (noroom) when the image does not fit above the floor, or another job's pull holds this host past the bound.
fetch() {
  local major="$1" bound="$2" need free ref home="$cache/$1" started_wait=$SECONDS
  [ "$bound" -gt 0 ] || { echo "no time left to fetch macOS $major"; return 1; }
  # One pull at a time on a host: two jobs' free-space checks never both count the same GB, and the uplink keeps
  # room for the runners.
  fetch_slot="$(take_slot fetch 1 "$bound")" \
    || { echo "another job's pull held this host's fetch slot for $bound s"; return 2; }
  bound=$(( bound - (SECONDS - started_wait) )); [ "$bound" -gt 0 ] || bound=1
  fetch_locked "$major" "$bound"; local rc=$?
  release_slot "$fetch_slot"; fetch_slot=""
  return "$rc"
}
fetch_locked() {
  local major="$1" bound="$2" need free ref home="$cache/$1"
  if held "$major"; then
    touch "$home"
    echo "macOS $major: the pinned image is cached on this host; no fetch"
    return 0
  fi
  evict "$major" || { echo "macOS $major's cached image is another pin and another job on this host runs it"; return 2; }  # a stale pin or a cut pull
  need="$(gate need-gb --images "$images" --major "$major")" || { echo "images.json has no size for macOS $major"; return 1; }
  free="$(free_gb)"
  if [ -n "$free" ] && [ $(( free - need )) -lt "$floor" ]; then make_space_from_cache "$major" "$need"; free="$(free_gb)"; fi
  if [ "$on_volume" = 0 ] && [ -n "$free" ] && [ $(( free - need )) -lt "$floor" ]; then make_room $(( need + floor )); free="$(free_gb)"; fi
  if [ -z "$free" ] || [ $(( free - need )) -lt "$floor" ]; then
    if [ "$on_volume" = 1 ]; then
      echo "macOS $major's image needs about $need GB and the VM image volume $image_volume has ${free:-an unknown number of} GB left of its quota: fetching it would overfill the cache volume"
    else
      echo "macOS $major's image needs about $need GB and $root has ${free:-an unknown number of} GB free: fetching it would take the host under its $floor GB floor"
    fi
    [ -n "$free" ] && return 2
    return 1
  fi
  ref="$(python3 -I -c 'import json,sys
print(next(i["ref"] + "@" + i["digest"] for i in json.load(open(sys.argv[1]))["images"] if i["major"] == sys.argv[2]))' "$images" "$major")"
  mkdir -p "$home"
  local started=$SECONDS
  TART_HOME="$home" bounded "$bound" "$tart" pull --concurrency "$streams" "$ref" > "$dir/pull-$major.log" 2>&1
  local rc=$?
  if [ "$rc" -ne 0 ]; then
    # Cut at its bound: this host's link is too slow for a cold image in one leg. The pull goes on outside the job
    # (warm), so the next leg routed here finds it cached; this leg is the host's problem (noroom), not the build's.
    if [ "$rc" -eq 124 ] && warm "$major" "$ref"; then
      echo "macOS $major: its $need GB image did not come down within the $bound s bound on this host's link (pull-$major.log); it goes on in the background for the next run ($root/warm-$major.log)"
      return 2
    fi
    evict "$major"
    echo "the pull of $ref failed or passed its $bound s bound (pull-$major.log)"
    return 1
  fi
  TART_HOME="$home" bounded 60 "$tart" list --source oci --quiet 2>/dev/null | grep -qF "${ref##*@}" \
    || { echo "the pull of $ref left no image with that digest"; return 1; }
  echo "fetched macOS $major ($ref) in $(( SECONDS - started )) s; $(free_gb) GB free"
}

# warm MAJOR REF: a pull its leg's bound cut goes on outside the job, in a session of its own (no runner's job-end
# cleanup stops it), bounded by NIGHTLY_MATRIX_WARM_SECONDS (14400; 0 turns it off), with an in-use marker so no gate
# sweeps it. One warm per host at a time, so the runners keep the rest of the uplink; Tart does not resume a cut pull,
# so its partial pull goes first. A warm that fails leaves a home without the pin, which the next gate sweeps.
# Why (2026-12-16, nightly-next runs 49652413124, 49685353712): macOS 26's fallback host (cmux-macos-vm-5, an M5 Pro
# mini with 15 cores, 24 GB and a 500 GB disk) pulled at 1 to 4 MB/s under its CI load; a 26.9 GB image needs two
# hours there, each leg cut it at 1200 s and evicted it, so the next night began at 0% and the fallback leg failed
# 9 nights of 13. Hosts that already held the image never had the problem.
warm() {
  local major="$1" ref="$2" secs="${NIGHTLY_MATRIX_WARM_SECONDS:-14400}" f pid i
  case "$secs" in ''|*[!0-9]*|0) return 1 ;; esac
  mkdir -p "$root/warming"
  for f in "$root/warming"/*; do
    [ -e "$f" ] || continue
    pid="$(cat "$f" 2>/dev/null)"
    if alive "$pid"; then return 1; fi
    rm -f "$f"
  done
  evict "$major" || return 1
  mkdir -p "$cache/$major"
  TART_HOME="$cache/$major" /usr/bin/env -u RUNNER_TRACKING_ID /usr/bin/nohup /usr/bin/perl -MPOSIX -e '
    POSIX::setsid(); my ($root, $major, $secs, $log) = splice(@ARGV, 0, 4);
    open(my $m, ">", "$root/inuse/$major\@$$") && close $m;
    if (open(my $w, ">", "$root/warming/$major.tmp")) { print $w "$$\n"; close $w; rename("$root/warming/$major.tmp", "$root/warming/$major") }
    open(STDOUT, ">", $log); open(STDERR, ">&", \*STDOUT);
    my $pid = fork; if (!$pid) { setpgrp(0, 0); exec @ARGV; exit 127 }
    my $ok = eval { local $SIG{ALRM} = sub { die "t\n" }; alarm $secs; waitpid($pid, 0); alarm 0; 1 };
    if (!$ok) { kill "TERM", -$pid; sleep 30; kill "KILL", -$pid; waitpid($pid, 0) }
    print "warm of macOS $major: ", ($ok && $? == 0 ? "done" : "failed or passed its $secs s bound"), "\n";
    unlink "$root/inuse/$major\@$$", "$root/warming/$major"' \
    "$root" "$major" "$secs" "$root/warm-$major.log" "$tart" pull --concurrency "$streams" "$ref" \
    < /dev/null > /dev/null 2>&1 &
  for i in $(seq 1 50); do [ -s "$root/warming/$major" ] && return 0; sleep 0.1; done
  return 1
}

# A matrix job that got the host only after its signing job stopped waiting (it queued behind another run's) checks
# nothing: nobody would read the verdict, and each image is a download of 20 to 35 GB.
nobody_waits() {
  [ -n "$waiter" ] && gh_gate job-done --job "$waiter" || return 1
  echo "::notice title=nightly-next macOS matrix::$waiter finished, so nobody waits for this verdict; stopped $1"
  summary "### macOS matrix: stopped" "" "$waiter finished, so nobody waits for this verdict; stopped $1."
  finish none 0
}
set_phase preflight
nobody_waits "before the first fetch"

# Host preflight, before the DMG wait: Tart answers on this host, and the largest image is on it (cached, or fetched
# now while the DMG is still being built and signed). A host that cannot hold it says noroom here, about an hour before
# the DMG would arrive, so its verdict (and the fallback leg, or "gate skipped: infra") comes before the build is done,
# not after it. Why (2026-12-03, runs 47187656696..47231628853): the host's room was judged only after the DMG came, and
# every nightly waited out its build and its matrix to learn that the host was short of disk.
# Why: docs/ci/nightly-workflow-notes/2026-12-04-macos-matrix-host-preflight.md
TART_HOME="$cache/${list[0]}" bounded 60 "$tart" list --quiet > /dev/null 2>&1 \
  || cannot_run "host preflight: Tart at $tart did not answer \`tart list\` in 60 s"
set_phase "fetch macOS ${list[0]}"
fetch "${list[0]}" "$pull_s" > "$dir/fetch-${list[0]}.txt" 2>&1; prefetched=$?
cat "$dir/fetch-${list[0]}.txt"
[ "$prefetched" -ne 2 ] || noroom "host preflight: macOS ${list[0]}: $(tail -1 "$dir/fetch-${list[0]}.txt")"

if [ -n "$artifact" ]; then
  names=()
  for pair in ${artifact//,/ }; do names+=(--name "${pair#*=}"); done
  set_phase dmg-wait
  answer="$(gh_gate await-artifact "${names[@]}" --producers "$producers" --wait-minutes "${NIGHTLY_MATRIX_DMG_WAIT_MINUTES:-20}")"
  case $? in
    0) ;;
    3) echo "::notice title=nightly-next macOS matrix::${answer#gone }: nothing to check"
       summary "### macOS matrix: nothing to check" "" "${answer#gone }"
       finish none 0 ;;
    *) cannot_run "no DMG to check: ${answer#timeout }" ;;
  esac
  read -r _ artifact_name artifact_id artifact_digest < <(printf '%s\n' "$answer")
  for pair in ${artifact//,/ }; do [ "${pair#*=}" = "$artifact_name" ] && output checked "${pair%%=*}"; done
  echo "macOS matrix: checking the DMG of $artifact_name"
  set_phase dmg-download
  mkdir -p "$dir/dmg"
  for try in 1 2 3; do
    gh_gate download-artifact --id "$artifact_id" --digest "${artifact_digest:-}" --out "$dir/dmg.zip" && break
    rm -f "$dir/dmg.zip"
  done
  [ -s "$dir/dmg.zip" ] && /usr/bin/unzip -q -o "$dir/dmg.zip" -d "$dir/dmg" \
    || cannot_run "the DMG artifact $artifact_name could not be downloaded (3 tries)"
  rm -f "$dir/dmg.zip"
  dmg="$(ls "$dir"/dmg/*.dmg 2>/dev/null | head -1)"
fi
[ -n "$dmg" ] && [ -f "$dmg" ] || cannot_run "no DMG at ${dmg:-the handed-over artifact}"
echo "macOS matrix: checking $dmg (sha256 $(shasum -a 256 "$dmg" | cut -d' ' -f1)) on macOS $majors, one at a time"
deadline=$(( $(date +%s) + ${NIGHTLY_MATRIX_SECONDS:-7200} ))
set_phase vm-check

# The app is copied out of the DMG once.
zip="$dir/app.zip"
mnt="$(mktemp -d)"
if bounded 120 hdiutil attach -nobrowse -readonly -mountpoint "$mnt" "$dmg" >/dev/null; then
  app="$(ls -d "$mnt"/*.app 2>/dev/null | head -1)"
  [ -n "$app" ] && bounded 300 ditto -c -k --zlibCompressionLevel 1 --keepParent "$app" "$zip"
  bounded 60 hdiutil detach -quiet "$mnt" || bounded 60 hdiutil detach -force -quiet "$mnt"
fi
rmdir "$mnt" 2>/dev/null
[ -s "$zip" ] || cannot_run "the app could not be copied out of $dmg"

# check MAJOR ATTEMPT: one vm.sh run of one major on its fetched image, bounded by the deadline.
check() {
  local major="$1" out="$dir/attempt-$2" run
  mkdir -p "$out"
  local left=$(( deadline - $(date +%s) )) wait_s="$slot_wait_s"
  set_phase "slot-wait macOS $major"
  [ "$wait_s" -lt "$left" ] || wait_s="$left"
  if ! vm_slot="$(take_slot vm "$vm_slots" "$wait_s")"; then
    vm_slot=""
    echo "macOS matrix: no VM slot of $vm_slots on $host_label came free in $wait_s s"
    gate no-verdict --majors "$major" --reason "no VM slot came free" > "$out/matrix-$major.json"
    noslot=1
    return
  fi
  set_phase "vm-run macOS $major"
  TART_HOME="$cache/$major" TART_BIN="$tart" FUZZ_HOST_LOCK=none \
    bounded "$(( deadline - $(date +%s) ))" "$vm_sh" --majors "$major" --suite basics --work "$out/work-$major" "$zip" \
    > "$out/vm-$major.log" 2>&1
  release_slot "$vm_slot"; vm_slot=""
  run="$(sed -n 's/^artifacts: //p' "$out/vm-$major.log" 2>/dev/null | tail -1)"
  if [ -n "$run" ] && [ -f "$run/matrix.json" ]; then
    cp "$run/matrix.json" "$out/matrix-$major.json"
    [ -d "$run/$major" ] && { rm -rf "$run/$major/frames"; cp -R "$run/$major" "$out/$major"; }
    grep -E '^[0-9.]+ +' "$out/vm-$major.log" || true
  else
    echo "macOS matrix: macOS $major left no matrix.json; its end:"; tail -20 "$out/vm-$major.log" 2>/dev/null
    gate no-verdict --majors "$major" --reason "the run left no verdict" > "$out/matrix-$major.json"
  fi
  rm -rf "$out/work-$major"
}

stopped="" noroom_why="" noslot=0 vm_slot="" fetch_slot=""
for i in "${!list[@]}"; do
  major="${list[$i]}"
  nobody_waits "before macOS $major" || true
  left=$(( deadline - $(date +%s) )); [ "$left" -lt "$pull_s" ] || left="$pull_s"
  if [ "$i" -eq 0 ]; then
    fetched="$prefetched"
    # A preflight fetch that failed for another reason than room (the network dropped) gets one more try now.
    if [ "$fetched" -ne 0 ]; then
      set_phase "fetch macOS $major"
    fetch "$major" "$left" > "$dir/fetch-$major.txt" 2>&1; fetched=$?
      cat "$dir/fetch-$major.txt"
    fi
  else
    set_phase "fetch macOS $major"
    fetch "$major" "$left" > "$dir/fetch-$major.txt" 2>&1; fetched=$?
    cat "$dir/fetch-$major.txt"
  fi
  if [ "$fetched" -ne 0 ]; then
    stopped="macOS $major: $(tail -1 "$dir/fetch-$major.txt")"
    [ "$fetched" -eq 2 ] && noroom_why="$stopped"
    mkdir -p "$dir/attempt-1"
    gate no-verdict --majors "$major" --reason "$(tail -1 "$dir/fetch-$major.txt")" > "$dir/attempt-1/matrix-$major.json"
    evict "$major"
    break
  fi
  check "$major" 1
  if [ "$noslot" -eq 1 ]; then noroom_why="macOS $major: no VM slot of $vm_slots on $host_label came free"; stopped="$noroom_why"; break; fi
  if [ "$(gate failed --matrix "$dir/attempt-1/matrix-$major.json")" != - ] && (( $(date +%s) < deadline )); then
    check "$major" 2
  fi
  drop_clones "$major"  # the image stays cached for the next nightly
  touch "$cache/$major" 2>/dev/null
  last="$dir/attempt-1/matrix-$major.json"
  [ -f "$dir/attempt-2/matrix-$major.json" ] && last="$dir/attempt-2/matrix-$major.json"
  if grep -q '"NO-VERDICT"' "$last" || (( $(date +%s) >= deadline )); then
    stopped="macOS $major had no verdict or the $(( ${NIGHTLY_MATRIX_SECONDS:-7200} / 60 )) min bound ran out"
    break
  fi
done
rm -f "$zip"

for attempt in "$dir"/attempt-*; do
  gate merge --out "$attempt/matrix.json" "$attempt"/matrix-*.json || cannot_run "the verdicts could not be merged"
done
verdict="$(gate verdict --dir "$dir" --majors "$majors" --summary "$dir/summary.md")" || cannot_run "the verdict could not be read"
summary "### macOS matrix: $verdict" "" "$(cat "$dir/summary.md" 2>/dev/null)"
case "$verdict" in
  pass) echo "macOS matrix passed: macOS $majors"; finish pass 0 ;;
  fail)
    reason="$(head -1 "$dir/summary.md")"
    echo "::error title=nightly-next macOS matrix::$reason; the build is not published"
    finish fail 1 ;;
  *) [ -z "$noroom_why" ] || noroom "$noroom_why"
     cannot_run "no verdict on every major of macOS $majors${stopped:+ (stopped: $stopped)}" ;;
esac
