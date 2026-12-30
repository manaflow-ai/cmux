#!/usr/bin/env bash
# The zstd level a chat move learns per link class (cmux#65737), read back from a published cmux NEXT NIGHTLY's
# own bundled acpmux. No sign-in and no app launch: scripts/measure/move-usable.py starts two acpmux daemons from
# the NIGHTLY's binary in their own tmp homes, with the fake harness, and moves a filled chat between them through a
# throttled socket proxy, several reps sharing one level store (--learn). Rep 0 starts at level 3, so it has nothing
# learned; every later rep's move line should read `zstd N (learned N on local)`.
#   cmux-ci run --class exclusive --script scripts/measure/move-levels-nightly-readback.sh --ref <sha> \
#     [--arg=build=VERSION] --artifact .build/move-levels-nightly-readback/report.tgz --timeout 1800
#   build=VERSION  a NIGHTLY's build number (CFBundleVersion); default: the newest in the NEXT feed
# Leo, 2026-11-25 (ask-76b95df172): "as fast as possible, as syncable as possible, all that. and hill climbing there."
# Prints MLV lines and the move lines; exit 0 when a warm move read a learned level, 1 when none did, 3 when the rig
# could not run it.
set -uo pipefail
# shellcheck source=scripts/measure/nightly-dmg-cache.sh
source "$(cd "$(dirname "$0")" && pwd)/nightly-dmg-cache.sh"
cd "$(dirname "$0")/../.." || exit 3
root="$PWD"
out="$root/.build/move-levels-nightly-readback"
rm -rf "$out" && mkdir -p "$out"
build=""
for arg in "$@"; do
  case "$arg" in
    build=*) build="${arg#build=}" ;;
    *) echo "unknown argument: $arg" >&2; exit 2 ;;
  esac
done
if [[ -n "$build" ]]; then
  [[ "$build" =~ ^[0-9]+$ ]] || { echo "build=VERSION takes a NIGHTLY build number" >&2; exit 2; }
  dmg="https://files-next.cmux.com/nightly-next/cmux-nightly-next-macos-arm64-$build.dmg"
else
  dmg="$(curl -fsSL --retry 3 --retry-all-errors https://files-next.cmux.com/nightly-next/appcast-arm64.xml \
    | grep -oE 'url="https://[^"]+-macos-arm64-[0-9]+\.dmg"' | head -1 | cut -d'"' -f2)"
fi
[[ "$dmg" == https://* ]] || { echo "MLV FAIL rig: no nightly DMG" ; exit 3; }
echo "MLV dmg $dmg"

work="$(mktemp -d "${TMPDIR:-/tmp}/move-levels-readback.XXXXXX")"
mnt=""
cleanup() {
  [[ -n "$mnt" ]] && measure_detach_dmg "$mnt"
  rm -rf "$work"
}
trap cleanup EXIT
measure_download_nightly_dmg "$dmg" "$work/nightly.dmg" "cmux-measure/1" "MLNR" || { echo "MLV FAIL rig: download failed"; exit 3; }
mnt="$work/mnt"; mkdir -p "$mnt"
hdiutil attach -nobrowse -readonly -mountpoint "$mnt" "$work/nightly.dmg" >/dev/null || { echo "MLV FAIL rig: attach failed"; exit 3; }
app="$(find "$mnt" -maxdepth 1 -name '*.app' | head -1)"
info="$app/Contents/Info.plist"
[[ -f "$info" ]] || { echo "MLV FAIL rig: no Info.plist in the DMG's app"; exit 3; }
echo "MLV app build $(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$info" 2>/dev/null) commit $(/usr/libexec/PlistBuddy -c 'Print :CMUXCommit' "$info" 2>/dev/null)"
# The app's own path for it (as chat-probe.sh reads it). It is a symlink to the multicall cmux binary,
# which `find -type f` skipped (step 0ddca165, 11-29: "no acpmux in the app"); cp -L copies the binary under the name
# acpmux, the name it dispatches on.
bin="$app/Contents/Resources/bin/acpmux"
[[ -x "$bin" ]] || { echo "MLV FAIL rig: no Contents/Resources/bin/acpmux in the app"; ls -la "$app/Contents/Resources/bin" 2>&1 | sed 's/^/MLV   /'; exit 3; }
cp -L "$bin" "$work/acpmux"
measure_detach_dmg "$mnt"; mnt=""
echo "MLV acpmux ${bin#"$app"/} $("$work/acpmux" --version 2>&1 | head -1)"

mkdir -p "$out/learn"
python3 -I scripts/measure/move-usable.py --bin "$work/acpmux" --size-mb 4 --reps 3 --rates 1MBps,96KBps \
  --modes before --learn "$out/learn" --out "$out/runs.jsonl" >"$out/move-usable.txt" 2>&1
status=$?
echo "MLV move-usable exit=$status"
python3 -I - "$out/runs.jsonl" "$out/learn" <<'PY'
import glob, json, os, sys
warm_learned = 0
for i, line in enumerate(open(sys.argv[1])):
    r = json.loads(line)
    moves = [l for l in r.get("stderr", []) if "zstd" in l]
    print(f"MLV run {r['rate']} exit={r.get('exit')} usable_ms={r.get('usable_ms')} levels={r.get('zstd_levels')}")
    for l in moves:
        print(f"MLV   {l.strip()}")
        if "learned" in l:
            warm_learned += 1
for path in sorted(glob.glob(os.path.join(sys.argv[2], "*.json"))):
    store = json.load(open(path))
    for cls, e in sorted((store.get("classes") or {}).items()):
        print(f"MLV learned zstd {e.get('level')} on {cls} in {os.path.basename(path)} "
              f"(link {e.get('linkBytesPerSec', 0) / 1e6:.2f} MB/s, cpu {e.get('cpu', 0):.2f}, {e.get('copies', 1)} copies)")
print(f"MLV RESULT {'PASS' if warm_learned else 'FAIL'}: {warm_learned} move lines read a learned level")
sys.exit(0 if warm_learned else 1)
PY
verdict=$?
tar -czf "$out/report.tgz" -C "$out" --exclude report.tgz . 2>/dev/null || true
[[ $status -eq 0 ]] || exit 1
exit "$verdict"
