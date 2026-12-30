#!/usr/bin/env bash
# A notice's banner outcome read back on a published cmux NEXT NIGHTLY, on a fleet Mac with a console session
# (measurement only). cmux#65279 has the app report what it did with each notice's desktop banner (shown, or
# suppressed and why) to the daemon, and `list-notifications` carries it as `delivery`. This copies the
# NIGHTLY DMG from the feed into a side instance (its own bundle id, data, daemon and config; the Mac's own
# apps are untouched), launches it, posts one notice with the copy's bundled CLI, and reads that row's
# `delivery` back, bounded at 20 s.
#   cmux-ci run --class exclusive --label measure --display \
#     --script scripts/measure/notice-delivery-nightly.sh --ref <sha> [--arg=dmg=URL] --timeout 900
#   dmg=URL  the nightly DMG (default: the newest in the NEXT feed)
# Prints NOTICE_DELIVERY {json}: the DMG, the row and its delivery. Exit 0 when the row has a delivery,
# 1 when it has none after 20 s, 3 when the rig failed.
set -uo pipefail
# shellcheck source=scripts/measure/nightly-dmg-cache.sh
source "$(cd "$(dirname "$0")" && pwd)/nightly-dmg-cache.sh"
cd "$(dirname "$0")/../.." || exit 3
root="$PWD"
dmg=""
for arg in "$@"; do
  case "$arg" in
    dmg=https://*) dmg="${arg#dmg=}" ;;
    *) echo "unknown argument: $arg" >&2; exit 2 ;;
  esac
done
if [[ -z "$dmg" ]]; then
  dmg="$(curl -fsSL --retry 3 --retry-all-errors https://files-next.cmux.com/nightly-next/appcast-arm64.xml \
    | grep -oE 'url="https://[^"]+-macos-arm64-[0-9]+\.dmg"' | head -1 | cut -d'"' -f2)"
fi
[[ "$dmg" == https://* ]] || { echo "NDL no nightly DMG in the feed"; exit 3; }
echo "NDL host $(hostname -s) macOS $(sw_vers -productVersion) dmg $dmg"

work="$(mktemp -d "${TMPDIR:-/tmp}/notice-delivery.XXXXXX")"
mkdir -p "$work/side"; CMUX_SIDE_ROOT="$(cd "$work/side" && pwd -P)"; export CMUX_SIDE_ROOT
side="$root/scripts/cmux-next/side-instance.sh"
name="noticedl"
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

measure_download_nightly_dmg "$dmg" "$work/nightly.dmg" "cmux-measure/1" "NDL" || { echo "NDL download failed"; exit 3; }
mnt="$work/mnt"; mkdir -p "$mnt" "$work/app"
hdiutil attach -nobrowse -readonly -mountpoint "$mnt" "$work/nightly.dmg" >/dev/null || exit 3
ditto "$(find "$mnt" -maxdepth 1 -name '*.app' | head -1)" "$work/app/cmux NIGHTLY.app"
measure_detach_dmg "$mnt"; mnt=""
"$side" make "$name" --from "$work/app/cmux NIGHTLY.app" --label "cmux notice delivery" >&2 || exit 3
app="$("$side" path "$name")"
plist="$app/Contents/Info.plist"
[[ -f "$plist" ]] || { echo "NDL FAIL rig: the copy has no Info.plist"; exit 3; }
build="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$plist" 2>/dev/null || true)"
commit="$(/usr/libexec/PlistBuddy -c 'Print :CMUXCommit' "$plist" 2>/dev/null || true)"
echo "NDL app build $build commit $commit"
# The runner's acpmux names are not the copy's (run 46212427562: the CLI asked a daemon no one started).
unset ACPMUX_HOME ACPMUX_SOCKET ACPMUX_SESSION_ID CMUX_TUI_TERMINAL_ID
"$side" launch "$name" -- --skip-onboarding >&2 || exit 3
cli() { "$side" cli -- "$@"; }

title="notice-delivery-$$-$(date +%s)"
posted=""
for _ in $(seq 1 60); do
  if out="$(cli notify --title "$title" --body "fleet read-back of cmux#65279" 2>&1)"; then posted=1; break; fi
  sleep 1
done
[[ -n "$posted" ]] || { echo "NDL FAIL rig: notify never answered: $out"; exit 3; }
echo "NDL posted: $out"

rows=""
for _ in $(seq 1 40); do
  rows="$(cli list-notifications --json 2>&1)"
  if python3 -I - "$title" "$rows" <<'PY'
import json, sys
title, raw = sys.argv[1], sys.argv[2]
try:
    data = json.loads(raw)
except ValueError:
    sys.exit(1)
items = data if isinstance(data, list) else next((v for v in data.values() if isinstance(v, list)), []) if isinstance(data, dict) else []
row = next((r for r in items if isinstance(r, dict) and r.get("title") == title), None)
sys.exit(0 if row is not None and row.get("delivery") is not None else 1)
PY
  then break; fi
  sleep 0.5
done
python3 -I - "$title" "$rows" "$dmg" "$build" "$commit" <<'PY'
import json, sys
title, raw, dmg, build, commit = sys.argv[1:6]
try:
    data = json.loads(raw)
except ValueError:
    print("NOTICE_DELIVERY " + json.dumps({"dmg": dmg, "build": build, "commit": commit, "error": "list-notifications not JSON", "raw": raw[:2000]}))
    sys.exit(3)
items = data if isinstance(data, list) else next((v for v in data.values() if isinstance(v, list)), []) if isinstance(data, dict) else []
row = next((r for r in items if isinstance(r, dict) and r.get("title") == title), None)
print("NOTICE_DELIVERY " + json.dumps({"dmg": dmg, "build": build, "commit": commit, "row": row,
                                       "delivery": None if row is None else row.get("delivery"),
                                       "rows": len(items), "keys": sorted(data) if isinstance(data, dict) else None}))
sys.exit(0 if row is not None and row.get("delivery") is not None else 1)
PY
status=$?
echo "NDL exit=$status"
exit "$status"
