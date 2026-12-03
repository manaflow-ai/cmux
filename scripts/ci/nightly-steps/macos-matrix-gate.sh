#!/usr/bin/env bash
# nightly.yml macos-matrix-nightly: the exact DMG the nightly would put on the cmux NEXT feed, launched in a macOS VM
# of each supported major before any appcast names it.
#
# usage: macos-matrix-gate.sh DMG
#        macos-matrix-gate.sh --artifact KEY=NAME[,KEY=NAME] --producers JOB[,JOB]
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
# Where (Lawrence, 2026-12-03): "the gate runs on cmux-lawrence-2 as its own fleet job, and nightly publish waits
# on that job's verdict ... Run one version at a time. Fetch one image, run it, delete it, then the next. That
# keeps the Mac above its 100 GB floor without exempting it." So, one major at a time:
#   fetch   its pinned image (ref@digest) into a Tart home of its own, NIGHTLY_MATRIX_ROOT/cache/<major>, only
#           when the free disk stays at or above NIGHTLY_MATRIX_FLOOR_GB (100) with the image on it
#           (macos_matrix_gate.py need-gb); NIGHTLY_MATRIX_PULL_STREAMS (4) streams, so the host's uplink keeps
#           room for its runners' own connections (12 streams took them offline, 2026-12-03);
#   run     vm.sh on that major; a FAIL runs a second time on the same image (one flaky VM never holds a build);
#   delete  the clone and that Tart home, before the next major is fetched.
# The largest image is fetched first, while the job waits for the DMG. Tart comes from NIGHTLY_MATRIX_TART_BIN, or the
# images.json release unpacked to NIGHTLY_MATRIX_ROOT/tools/tart-<version>/ (downloaded and sha256-checked once).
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
# own and is stopped at its bound, and no clone or image outlives the step.
set -uo pipefail

ci="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
matrix_dir="$(cd "$ci/../fuzz/macos-matrix" 2>/dev/null && pwd)"
images="$matrix_dir/images.json"
vm_sh="${NIGHTLY_MATRIX_VM_SH:-$matrix_dir/vm.sh}"
dir="${RUNNER_TEMP:?}/macos-matrix"
root="${NIGHTLY_MATRIX_ROOT:-/Users/Shared/cmux-macos-matrix}"
cache="$root/cache"
floor="${NIGHTLY_MATRIX_FLOOR_GB:-100}"
streams="${NIGHTLY_MATRIX_PULL_STREAMS:-4}"
pull_s="${NIGHTLY_MATRIX_PULL_SECONDS:-1800}"
waiter="${NIGHTLY_MATRIX_WAITER_JOB:-}"
mkdir -p "$dir" "$cache"

artifact="" producers="" dmg=""
while [ $# -gt 0 ]; do
  case "$1" in
    --artifact) artifact="$2"; shift ;;
    --producers) producers="$2"; shift ;;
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
free_gb() { df -k "$root" 2>/dev/null | awk 'NR == 2 { print int($4 * 1024 / 1e9) }'; }  # GB, as nx-remote's floor
# Delete one major's clones (vm.sh names them fuzz-<major>-<its pid>) and its whole Tart home.
evict() {
  local home="$cache/$1" vm
  [ -d "$home" ] || return 0
  if [ -n "${tart:-}" ]; then
    for vm in $(TART_HOME="$home" bounded 30 "$tart" list --source local --quiet 2>/dev/null | grep -E '^fuzz-[0-9.]+-[0-9]+$'); do
      TART_HOME="$home" bounded 60 "$tart" stop "$vm" --timeout 20 >/dev/null 2>&1
      TART_HOME="$home" bounded 60 "$tart" delete "$vm" >/dev/null 2>&1
    done
  fi
  rm -rf "$home"
}
prefetch_pid=""
cleanup() {
  [ -n "$prefetch_pid" ] && kill -TERM -- "-$prefetch_pid" 2>/dev/null
  [ -n "$prefetch_pid" ] && wait "$prefetch_pid" 2>/dev/null
  prefetch_pid=""
  local home
  for home in "$cache"/*; do [ -e "$home" ] && evict "$(basename "$home")"; done
  rm -rf "${zip:-}" "$dir/dmg" "$dir/dmg.zip" "$dir"/attempt-*/work-*  # the evidence upload takes what is left
}
trap cleanup EXIT
trap 'exit 143' TERM INT
finish() {  # finish VERDICT EXIT-CODE
  output verdict "$1"
  exit "$2"
}
cannot_run() {
  echo "::error title=nightly-next macOS matrix::$1; the build is not published"
  summary "### macOS matrix: cannot-run" "" "$1"
  finish cannot-run 1
}

# Tart: the pinned release, unpacked once under the root.
tart="${NIGHTLY_MATRIX_TART_BIN:-}"
if [ -z "$tart" ]; then
  read -r tart_version tart_url tart_sha < <(python3 -I -c 'import json,sys; t=json.load(open(sys.argv[1]))["tart"]; print(t["version"], t["url"], t["sha256"])' "$images")
  tart="$root/tools/tart-$tart_version/tart.app/Contents/MacOS/tart"
  if [ ! -x "$tart" ]; then
    mkdir -p "$root/tools/dl"
    bounded 300 curl -fsSL --retry 3 -o "$root/tools/dl/tart.tgz" "$tart_url" \
      && [ "$(shasum -a 256 "$root/tools/dl/tart.tgz" | cut -d' ' -f1)" = "$tart_sha" ] \
      && mkdir -p "$root/tools/tart-$tart_version" && tar -xzf "$root/tools/dl/tart.tgz" -C "$root/tools/tart-$tart_version"
    rm -rf "$root/tools/dl"
  fi
fi
[ -x "$tart" ] || cannot_run "no Tart at $tart (images.json's release could not be fetched or its sha256 did not match)"
[ -x "$vm_sh" ] || cannot_run "the matrix tooling has no scripts/fuzz/macos-matrix/vm.sh"
# Bundle code runs only in the guests, but the DMG is opened on this host: no signing keychain may be left.
# shellcheck source=/dev/null
source "$ci/lib/signing-runtime-guard.sh"
cmux_signing_runtime_guard || cannot_run "a signing keychain is still present in this job"

# What an earlier job left (a cut runner): its clones and images go before anything is fetched.
for home in "$cache"/*; do [ -e "$home" ] && evict "$(basename "$home")"; done

read -r majors skipped < <(gate majors --images "$images" --host-os "$(sw_vers -productVersion)") \
  || cannot_run "images.json could not be read"
[ "$skipped" = - ] || cannot_run "this host cannot run a macOS $skipped guest (a guest needs a host of at least its major)"
# The largest image first: it comes down while the build is still compiled and signed.
read -r -a list < <(for m in ${majors//,/ }; do echo "$(gate need-gb --images "$images" --major "$m") $m"; done | sort -rn -s -k1,1 | awk '{ printf "%s ", $2 }')

# make_room GB: ask the host's own reclaimer (cmux-disk, the fleet's glaeda-disk) to free GB before an image comes
# down. It deletes only what its verdicts call reproducible and idle (job leftovers, build caches, old logs) and
# stops at the need. Why (2026-12-03, run 47187656696): cmux-lawrence-2 sat at 135 GB free, 8 GB short of the 43 GB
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
fetch() {
  local major="$1" bound="$2" need free ref home="$cache/$1"
  [ "$bound" -gt 0 ] || { echo "no time left to fetch macOS $major"; return 1; }
  need="$(gate need-gb --images "$images" --major "$major")" || { echo "images.json has no size for macOS $major"; return 1; }
  free="$(free_gb)"
  if [ -n "$free" ] && [ $(( free - need )) -lt "$floor" ]; then make_room $(( need + floor )); free="$(free_gb)"; fi
  if [ -z "$free" ] || [ $(( free - need )) -lt "$floor" ]; then
    echo "macOS $major's image needs about $need GB and $root has ${free:-an unknown number of} GB free: fetching it would take the host under its $floor GB floor"
    return 1
  fi
  ref="$(python3 -I -c 'import json,sys
print(next(i["ref"] + "@" + i["digest"] for i in json.load(open(sys.argv[1]))["images"] if i["major"] == sys.argv[2]))' "$images" "$major")"
  mkdir -p "$home"
  local started=$SECONDS
  if ! TART_HOME="$home" bounded "$bound" "$tart" pull --concurrency "$streams" "$ref" > "$dir/pull-$major.log" 2>&1; then
    evict "$major"
    echo "the pull of $ref failed or passed its $bound s bound (pull-$major.log)"
    return 1
  fi
  TART_HOME="$home" bounded 60 "$tart" list --source oci --quiet 2>/dev/null | grep -qF "${ref##*@}" \
    || { echo "the pull of $ref left no image with that digest"; return 1; }
  echo "fetched macOS $major ($ref) in $(( SECONDS - started )) s; $(free_gb) GB free"
}

# A matrix job that got the host only after its signing job stopped waiting (it queued behind another run's) checks
# nothing: nobody would read the verdict, and each image is a download of 20 to 35 GB.
nobody_waits() {
  [ -n "$waiter" ] && gh_gate job-done --job "$waiter" || return 1
  echo "::notice title=nightly-next macOS matrix::$waiter finished, so nobody waits for this verdict; stopped $1"
  summary "### macOS matrix: stopped" "" "$waiter finished, so nobody waits for this verdict; stopped $1."
  finish none 0
}
nobody_waits "before the first fetch"

# The largest image comes down while the DMG is still being built and signed.
set -m
fetch "${list[0]}" "$pull_s" > "$dir/fetch-${list[0]}.txt" 2>&1 &
prefetch_pid=$!
set +m

if [ -n "$artifact" ]; then
  names=()
  for pair in ${artifact//,/ }; do names+=(--name "${pair#*=}"); done
  answer="$(gh_gate await-artifact "${names[@]}" --producers "$producers" --wait-minutes "${NIGHTLY_MATRIX_DMG_WAIT_MINUTES:-240}")"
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

# The app is copied out of the DMG once.
zip="$dir/app.zip"
mnt="$(mktemp -d)"
if bounded 120 hdiutil attach -nobrowse -readonly -mountpoint "$mnt" "$dmg" >/dev/null; then
  app="$(ls -d "$mnt"/*.app 2>/dev/null | head -1)"
  [ -n "$app" ] && bounded 300 ditto -c -k --keepParent "$app" "$zip"
  bounded 60 hdiutil detach -quiet "$mnt" || bounded 60 hdiutil detach -force -quiet "$mnt"
fi
rmdir "$mnt" 2>/dev/null
[ -s "$zip" ] || cannot_run "the app could not be copied out of $dmg"

# check MAJOR ATTEMPT: one vm.sh run of one major on its fetched image, bounded by the deadline.
check() {
  local major="$1" out="$dir/attempt-$2" run
  mkdir -p "$out"
  TART_HOME="$cache/$major" TART_BIN="$tart" FUZZ_HOST_LOCK=none \
    bounded "$(( deadline - $(date +%s) ))" "$vm_sh" --majors "$major" --suite basics --work "$out/work-$major" "$zip" \
    > "$out/vm-$major.log" 2>&1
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

stopped=""
for i in "${!list[@]}"; do
  major="${list[$i]}"
  nobody_waits "before macOS $major" || true
  left=$(( deadline - $(date +%s) )); [ "$left" -lt "$pull_s" ] || left="$pull_s"
  if [ "$i" -eq 0 ]; then
    wait "$prefetch_pid"; fetched=$?; prefetch_pid=""
    cat "$dir/fetch-$major.txt"
    # A prefetch that failed (the disk was low then, or the network dropped) gets one more try now.
    if [ "$fetched" -ne 0 ]; then
      fetch "$major" "$left" > "$dir/fetch-$major.txt" 2>&1; fetched=$?
      cat "$dir/fetch-$major.txt"
    fi
  else
    fetch "$major" "$left" > "$dir/fetch-$major.txt" 2>&1; fetched=$?
    cat "$dir/fetch-$major.txt"
  fi
  if [ "$fetched" -ne 0 ]; then
    stopped="macOS $major: $(tail -1 "$dir/fetch-$major.txt")"
    mkdir -p "$dir/attempt-1"
    gate no-verdict --majors "$major" --reason "$(tail -1 "$dir/fetch-$major.txt")" > "$dir/attempt-1/matrix-$major.json"
    evict "$major"
    break
  fi
  check "$major" 1
  if [ "$(gate failed --matrix "$dir/attempt-1/matrix-$major.json")" != - ] && (( $(date +%s) < deadline )); then
    check "$major" 2
  fi
  evict "$major"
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
    echo "::error title=nightly-next macOS matrix::$(head -1 "$dir/summary.md"); the build is not published"
    finish fail 1 ;;
  *) cannot_run "no verdict on every major of macOS $majors${stopped:+ (stopped: $stopped)}" ;;
esac
