#!/usr/bin/env bash
# cmux#66083 (PartitionAlloc out-of-memory trap after the Screen Sharing flows): one side instance takes the
# feature-flows walk's screen-sharing-palette then screen-sharing-open (the shortcut) entry points, then is
# sampled every 60 s for MINUTES: `vmmap --summary` (tag 254 is PartitionAlloc, which CEF's shim makes the
# process's default malloc zone, so any in-process malloc lands there), the physical footprint, and a 3 s
# `sample` of every thread (the allocating stack and whether main is wedged). Stops early past STOP_GB of
# footprint, after one last sample. Prints `SSOOM t=S footprint_mb=N tag254_mb=N main_top="..."` per minute.
#   cmux-ci run --class exclusive --label measure --display --script scripts/measure/screen-share-oom-sample.sh \
#     --ref <sha> [--arg=build=JOB|dmg=URL] [--arg=minutes=15] [--arg=stop_gb=12] \
#     --artifact .build/screen-share-oom-sample/report.tgz --timeout 2400
set -uo pipefail
# shellcheck source=scripts/measure/nightly-dmg-cache.sh
source "$(cd "$(dirname "$0")" && pwd)/nightly-dmg-cache.sh"
cd "$(dirname "$0")/../.." || exit 3
root="$PWD"
out="$root/.build/screen-share-oom-sample"
rm -rf "$out" && mkdir -p "$out"
dmg="" build_job="" minutes=15 stop_gb=12
for arg in "$@"; do
  case "$arg" in
    dmg=https://*) dmg="${arg#dmg=}" ;;
    build=*) build_job="${arg#build=}" ;;
    minutes=*) minutes="${arg#minutes=}" ;;
    stop_gb=*) stop_gb="${arg#stop_gb=}" ;;
    *) echo "unknown argument: $arg" >&2; exit 2 ;;
  esac
done
[[ "$minutes" =~ ^[0-9]+$ && "$stop_gb" =~ ^[0-9]+$ ]] || { echo "minutes and stop_gb are whole numbers" >&2; exit 2; }
if [[ -z "$build_job$dmg" ]]; then
  dmg="$(curl -fsSL --retry 3 --retry-all-errors https://files-next.cmux.com/nightly-next/appcast-arm64.xml \
    | grep -oE 'url="https://[^"]+-macos-arm64-[0-9]+\.dmg"' | head -1 | cut -d'"' -f2)"
  [[ "$dmg" == https://* ]] || { echo "no nightly DMG in the feed" >&2; exit 3; }
fi
echo "SSOOM host $(hostname -s) macOS $(sw_vers -productVersion) source ${build_job:+build=$build_job}${dmg:+dmg=$dmg}"

work="$(mktemp -d "${TMPDIR:-/tmp}/screen-share-oom.XXXXXX")"
mkdir -p "$work/side"; CMUX_SIDE_ROOT="$(cd "$work/side" && pwd -P)"; export CMUX_SIDE_ROOT
side="$root/scripts/cmux-next/side-instance.sh"
name="ssoom"
mnt=""
# shellcheck disable=SC2317  # run by the EXIT trap
cleanup() {
  "$side" stop "$name" >/dev/null 2>&1 || true
  "$side" remove "$name" >/dev/null 2>&1 || true
  [[ -n "$mnt" ]] && measure_detach_dmg "$mnt"
  rm -rf "$work"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

mkdir -p "$work/app"
if [[ -n "$build_job" ]]; then
  ci="$(command -v cmux-ci || true)"; ci="${ci:-$HOME/.local/bin/cmux-ci}"
  "$ci" artifact "$build_job" "$work/app.zip" || exit 3
  ditto -x -k "$work/app.zip" "$work/app" || exit 3
  app="$(find "$work/app" -maxdepth 3 -name '*.app' -prune -print | head -1)"
else
  measure_download_nightly_dmg "$dmg" "$work/nightly.dmg" "cmux-measure/1" "SSOS" || { echo "SSOOM download failed"; exit 3; }
  mnt="$work/mnt"; mkdir -p "$mnt"
  hdiutil attach -nobrowse -readonly -mountpoint "$mnt" "$work/nightly.dmg" >/dev/null || exit 3
  app="$work/app/cmux NIGHTLY.app"
  ditto "$(find "$mnt" -maxdepth 1 -name '*.app' | head -1)" "$app" || exit 3
  measure_detach_dmg "$mnt" || exit 3
  mnt=""
fi
[[ -n "$app" && -f "$app/Contents/Info.plist" ]] || { echo "SSOOM no app in the supplied artifact" >&2; exit 3; }
pb() { [[ -f "$1/Contents/Info.plist" ]] || return 0; /usr/libexec/PlistBuddy -c "Print :$2" "$1/Contents/Info.plist" 2>/dev/null || true; }
echo "SSOOM app version $(pb "$app" CFBundleShortVersionString) build $(pb "$app" CFBundleVersion) commit $(pb "$app" CMUXCommit)"

drv="$work/ssax"
xcrun swiftc -O -o "$drv" scripts/measure/screen-share-ax-walk.swift 2>"$out/swiftc.log" || { cat "$out/swiftc.log" >&2; exit 3; }
log="$out/app.log"
"$side" make "$name" --from "$app" --label "cmux ssoom" >"$log" 2>&1 || { echo "SSOOM setup failed (make)"; exit 3; }
copy="$("$side" path "$name")"
bid="$(pb "$copy" CFBundleIdentifier)"
eval "$("$side" cli-env "$name")"
start_epoch=$(date +%s)
"$side" launch "$name" --front -- --skip-onboarding >>"$log" 2>&1 || { echo "SSOOM setup failed (launch)"; exit 3; }
pid="$(cat "$CMUX_SIDE_ROOT/$name/pid" 2>/dev/null)"
[[ "$pid" =~ ^[0-9]+$ ]] || { echo "SSOOM no pid"; exit 3; }
echo "SSOOM pid $pid"
sock="$("$side" socket "$name")"
for _ in $(seq 1 90); do [[ -S "$sock" ]] && break; sleep 1; done
ax=1; "$drv" "$bid" trusted >>"$log" 2>&1 || ax=0
echo "SSOOM accessibility=$ax"
"$drv" "$bid" wait cmux.tabs.newTab 60 >>"$log" 2>&1 || true
"$drv" "$bid" activate >>"$log" 2>&1 || true

measure() {  # $1: label
  local t=$(( $(date +%s) - start_epoch )) f="$out/t$1"
  kill -0 "$pid" 2>/dev/null || { echo "SSOOM t=$t label=$1 exited"; return 1; }
  vmmap --summary "$pid" >"$f.vmmap" 2>&1 || true
  sample "$pid" 3 -file "$f.sample" >/dev/null 2>&1 || true
  local fp tag
  fp="$(awk '/^Physical footprint:/ {print $3; exit}' "$f.vmmap")"
  tag="$(grep -E '^(Memory Tag 254|PartitionAlloc|MALLOC_[A-Z]+|VM_ALLOCATE)' "$f.vmmap" | awk '{printf "%s=%s ", $1 $2 $3, $(NF-6)}' | head -c 400)"
  local main_top
  main_top="$(awk '/Thread_[0-9]+.*(DispatchQueue_1|main-thread|com.apple.main-thread)/ {on=1; n=0; next} on && n<14 {gsub(/^[ +!:|]+/, ""); printf "%s | ", substr($0,1,90); n++} n>=14 {on=0}' "$f.sample" | head -c 1500)"
  echo "SSOOM t=$t label=$1 footprint=$fp regions: $tag"
  echo "SSOOM t=$t main: $main_top"
  # The heaviest stacks across threads that allocate (malloc / partition_alloc frames).
  grep -nE 'partition_alloc|malloc_zone_malloc|PartitionAlloc|swift_allocObject|_swift_stdlib|Data\.|Array' "$f.sample" | head -5 | sed "s/^/SSOOM t=$t alloc: /" | cut -c1-240
  local mb="${fp%G}"; [[ "$fp" == *G ]] && [[ "${mb%.*}" -ge "$stop_gb" ]] && { echo "SSOOM t=$t past $stop_gb G: stopping"; return 1; }
  return 0
}
measure 0-before || true
cli="$copy/Contents/Resources/bin/cmux"
if [[ $ax == 1 ]]; then
  "$drv" "$bid" key cmd+shift+p >>"$log" 2>&1; "$drv" "$bid" wait palette.search 5 >>"$log" 2>&1
  "$drv" "$bid" type "Screen Sharing" >>"$log" 2>&1; sleep 1; "$drv" "$bid" key return >>"$log" 2>&1
else
  # macOS has no timeout(1): perl's alarm bounds the CLI. A tab that did not open measures an idle app, so stop.
  CMUX_SOCKET_PATH="$sock" CMUX_NEXT_SOCKET_PATH="$sock" perl -e '$t=shift; defined($p=fork) or die qq(fork $!); if(!$p){setpgrp; exec @ARGV or die qq(exec $ARGV[0]: $!)} $SIG{$_}=sub{kill KILL=>-$p,$p; exit 142} for qw(ALRM INT TERM HUP); alarm $t; waitpid $p,0; exit($?&127 ? 128+($?&127) : $?>>8)' 30 \
    "$cli" --app-socket "$sock" tab new-mac-screen >>"$log" 2>&1
  rc=$?; echo "SSOOM cli new-mac-screen exit=$rc"
  [[ $rc == 0 ]] || { echo "SSOOM setup failed (Screen Sharing tab did not open)"; tail -5 "$log"; exit 3; }
fi
echo "SSOOM palette $("$drv" "$bid" wait macScreen.home 10 2>>"$log")"
measure 1-palette || true
[[ $ax == 1 ]] && "$drv" "$bid" key cmd+shift+s >>"$log" 2>&1
echo "SSOOM open $("$drv" "$bid" wait macScreen.home 10 2>>"$log")"
for i in $(seq 1 "$minutes"); do
  sleep 60
  measure "m$i" || break
done
screencapture -x "$out/end.png" 2>/dev/null || true
find "$HOME/Library/Logs/DiagnosticReports" -newermt "@$start_epoch" -name '*.ips' -exec cp {} "$out/" \; 2>/dev/null
ls "$out"/*.ips 2>/dev/null | sed 's/^/SSOOM crash: /'
"$side" logs "$name" >"$out/side-logs.txt" 2>&1 || true
tar -czf "$out/report.tgz" -C "$out" --exclude report.tgz . || exit 3
echo "SSOOM done"
