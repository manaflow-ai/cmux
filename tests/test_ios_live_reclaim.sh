#!/usr/bin/env bash
# scripts/ios-live/host.sh `reclaim`: idle slots' build outputs and old test runs go, busy ones stay.
# Slot 1: lease lapsed, rust targets and test-dd idle 30 h, 5 finished runs + 1 unfinished run.
# Slot 2: same trees but the lease is held. Slot 3: lapsed and idle, but its test.lock is held by a test run.
# Slot 4: lapsed, trees touched now. A person slot (people/aziz) is never touched.
set -euo pipefail
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
HOST_SH="$ROOT_DIR/scripts/ios-live/host.sh"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
export HOME="$WORK/home" IOS_LIVE_ROOT="$WORK/home/ios-live" IOS_LIVE_SUPERVISE=0
unset IOS_LIVE_SLOT IOS_LIVE_PERSON IOS_LIVE_PAIR IOS_LIVE_LOCKED
fail() { echo "FAIL: $*" >&2; exit 1; }
old() { touch -t 202001010000 "$@"; }
mkslot() {  # mkslot DIR UNTIL
  local d="$1"
  mkdir -p "$d/lease" "$d/src/cmux-next-ios/rust/target/debug" "$d/test-src/cmux-next-ios/rust/target/debug" "$d/test-dd/Build" "$d/tests"
  : >"$d/lease/drive.lock"; : >"$d/lease/test.lock"
  echo "{\"owner\": \"x\", \"since\": 1, \"until\": $2}" >"$d/lease/owner.json"
  echo x >"$d/src/cmux-next-ios/rust/target/debug/f"; echo x >"$d/test-src/cmux-next-ios/rust/target/debug/f"; echo x >"$d/test-dd/Build/f"
}
age() { local d="$1"; find "$d/src" "$d/test-src" "$d/test-dd" -exec touch -t 202001010000 {} + ; }
mkdir -p "$HOME"
FUTURE=$(( $(date +%s) + 3600 ))
for n in 1 2 3 4; do mkslot "$IOS_LIVE_ROOT/slots/$n" 1; done
echo "{\"until\": $FUTURE}" >"$IOS_LIVE_ROOT/slots/2/lease/owner.json"
age "$IOS_LIVE_ROOT/slots/1"; age "$IOS_LIVE_ROOT/slots/2"; age "$IOS_LIVE_ROOT/slots/3"
mkslot "$IOS_LIVE_ROOT/people/aziz" 1; age "$IOS_LIVE_ROOT/people/aziz"
for i in 1 2 3 4 5; do mkdir -p "$IOS_LIVE_ROOT/slots/1/tests/2026120${i}T000000Z-1"; echo 0 >"$IOS_LIVE_ROOT/slots/1/tests/2026120${i}T000000Z-1/rc"; done
mkdir -p "$IOS_LIVE_ROOT/slots/1/tests/20261100T000000Z-9"   # the oldest, still running: no rc, kept
# Slot 3's test.lock is held by a "test run" for the whole pass.
python3 -I -c 'import fcntl, os, sys, time
fd = os.open(sys.argv[1], os.O_RDWR); fcntl.flock(fd, fcntl.LOCK_EX); print("held", flush=True); time.sleep(60)' "$IOS_LIVE_ROOT/slots/3/lease/test.lock" >"$WORK/held" &
HOLDER=$!
trap 'kill $HOLDER 2>/dev/null || true; rm -rf "$WORK"' EXIT
until grep -q held "$WORK/held" 2>/dev/null; do sleep 0.1; done

bash "$HOST_SH" reclaim dry | grep -q "would remove" || fail "dry run said nothing"
[[ -d "$IOS_LIVE_ROOT/slots/1/test-dd" ]] || fail "dry run removed something"
bash "$HOST_SH" reclaim run >"$WORK/out" || fail "reclaim failed"
S="$IOS_LIVE_ROOT/slots"
[[ ! -e "$S/1/src/cmux-next-ios/rust/target" && ! -e "$S/1/test-src/cmux-next-ios/rust/target" && ! -e "$S/1/test-dd" ]] || fail "slot 1 idle trees stayed"
[[ -d "$S/1/src/cmux-next-ios" && -d "$S/1/test-src" ]] || fail "slot 1 checkout went"
kept=$(ls "$S/1/tests" | tr '\n' ' ')
[[ "$kept" == "20261100T000000Z-9 20261203T000000Z-1 20261204T000000Z-1 20261205T000000Z-1 " ]] || fail "slot 1 runs: $kept"
[[ -d "$S/2/test-dd" && -d "$S/2/src/cmux-next-ios/rust/target" ]] || fail "leased slot 2 lost trees"
[[ ! -e "$S/3/src/cmux-next-ios/rust/target" ]] || fail "slot 3 src target (drive.lock free) stayed"
[[ -d "$S/3/test-dd" && -d "$S/3/test-src/cmux-next-ios/rust/target" ]] || fail "slot 3 trees went under a held test.lock"
[[ -d "$S/4/test-dd" ]] || fail "fresh slot 4 lost test-dd"
[[ -d "$IOS_LIVE_ROOT/people/aziz/test-dd" ]] || fail "person slot touched"
echo "ok: reclaim removes idle lapsed slots, keeps leased, locked, fresh, person slots and the newest 3 runs"
