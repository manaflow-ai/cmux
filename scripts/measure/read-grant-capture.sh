#!/usr/bin/env bash
# The "<app> wants to read a folder on this Mac" prompt, pictured through Computer Use on a fleet Mac with a console
# session (measurement only). The newest NEXT NIGHTLY is copied into a side instance running this commit's Swift
# (swap-binary.sh make: its own bundle id, data and daemon; the Mac's own apps are untouched). A pending read ask is
# planted in the copy's own grant store, the copy launches, and each of its windows (the prompt, a floating glass
# panel) plus the whole screen is captured the way ext-rows-capture.py does. Leo, 2026-12-13: "i also want it to be
# screenshot/screen-recordable. right now i cant even take a picture of it". Nothing is clicked: the ask stays
# pending and is removed with the copy.
#   cmux-ci run --class exclusive --label measure --measurement \
#     --script scripts/measure/read-grant-capture.sh --ref <sha> --artifact .build/read-grant-capture/report.tgz
# An unattended Mac without the MDM capture-alert bypass captures nothing (unattended_capture.py): exit 4, refusal printed.
set -uo pipefail
cd "$(dirname "$0")/../.." || exit 3
root="$PWD"
out="$root/.build/read-grant-capture"
rm -rf "$out" && mkdir -p "$out/shots"
refused="$(python3 -c 'import importlib.util as u,sys
s=u.spec_from_file_location("g","scripts/measure/unattended_capture.py");m=u.module_from_spec(s);s.loader.exec_module(m)
print(m.capture_refusal() or "")')"
if [[ -n "$refused" ]]; then echo "RGC refused: $refused"; exit 4; fi
dmg="$(curl -fsSL --retry 3 --retry-all-errors https://files-next.cmux.com/nightly-next/appcast-arm64.xml \
  | grep -oE 'url="https://[^"]+-macos-arm64-[0-9]+\.dmg"' | head -1 | cut -d'"' -f2)"
[[ "$dmg" == https://* ]] || { echo "RGC no nightly DMG in the feed"; exit 3; }
echo "RGC host-class $(sw_vers -productVersion) ref $(git rev-parse HEAD) dmg $dmg"
work="$(mktemp -d "${TMPDIR:-/tmp}/read-grant-capture.XXXXXX")"
mkdir -p "$work/side"; CMUX_SIDE_ROOT="$(cd "$work/side" && pwd -P)"; export CMUX_SIDE_ROOT
side="$root/scripts/cmux-next/side-instance.sh"
name="rgcapture" mnt="" store=""
cleanup() {
  "$side" stop "$name" >/dev/null 2>&1 || true
  [[ -n "$store" ]] && rm -f "$store"
  "$side" remove "$name" >/dev/null 2>&1 || true
  [[ -n "$mnt" ]] && hdiutil detach "$mnt" >/dev/null 2>&1
  rm -rf "$work"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
curl -fsSL --proto '=https' --retry 3 --retry-all-errors -o "$work/nightly.dmg" "$dmg" || { echo "RGC download failed"; exit 3; }
mnt="$work/mnt"; mkdir -p "$mnt" "$work/app"
hdiutil attach -nobrowse -readonly -mountpoint "$mnt" "$work/nightly.dmg" >/dev/null || exit 3
ditto "$(find "$mnt" -maxdepth 1 -name '*.app' | head -1)" "$work/app/cmux NIGHTLY.app"
hdiutil detach "$mnt" >/dev/null; mnt=""
"$root/scripts/cmux-next/swap-binary.sh" make "$name" "$(git rev-parse HEAD)" --from "$work/app/cmux NIGHTLY.app" --force \
  --label "read grant capture" --customize --neutral-shell >&2 || { echo "RGC swap make failed"; exit 3; }
app="$("$side" path "$name")"
bundle_id="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$app/Contents/Info.plist")"
eval "$("$side" cli-env "$name")"  # the copy's CLI and acpmux home, never the runner's
[[ -n "${ACPMUX_HOME:-}" ]] || ACPMUX_HOME="$HOME/.acpmux/builds/$bundle_id"
mkdir -p "$ACPMUX_HOME/machine-consent"
store="$ACPMUX_HOME/machine-consent/read-grants.json"
[[ -e "$store" ]] && { echo "RGC the copy already has a grant store: $store"; store=""; exit 3; }
printf '{"grants":[],"asks":[{"id":"ask-capture","kind":"read","machine":"capture-demo","name":"Claude Code on build-laptop","action":"read_file","folder":"%s/Projects","at":%s}]}\n' \
  "$HOME" "$(date +%s)" > "$store"
"$side" launch "$name" -- --skip-onboarding >&2 || { echo "RGC launch failed"; exit 3; }
cli="$app/Contents/Resources/bin/cmux"
"$cli" mac grants --json > "$out/grants.json" 2>&1; echo "RGC ask listed: $(grep -c ask-capture "$out/grants.json")"
status=1
for attempt in 1 2 3 4 5; do
  sleep 4
  "$cli" --json computer-use call list_windows --args "{\"app_id\":\"$bundle_id\"}" > "$out/windows-$attempt.json" 2>&1 || continue
  ids="$(python3 -c 'import json,sys
b=json.load(open(sys.argv[1])); ws=b.get("windows") or []
print(" ".join(str(w["window_id"]) for w in ws if w.get("app_id")==sys.argv[2] and not w.get("denied") and str(w.get("window_id","")).isdecimal()))' \
    "$out/windows-$attempt.json" "$bundle_id" 2>/dev/null)"
  [[ -n "$ids" ]] || continue
  for wid in $ids; do
    "$cli" computer-use screenshot --window "$wid" --out "$out/shots/window-$wid.png" >>"$out/capture.log" 2>&1
  done
  "$cli" computer-use screenshot --out "$out/shots/screen.png" >>"$out/capture.log" 2>&1
  ls "$out/shots"/*.png >/dev/null 2>&1 && status=0
  break
done
echo "RGC windows: $(python3 -c 'import json,sys;print([(w.get("window_id"),w.get("title")) for w in (json.load(open(sys.argv[1])).get("windows") or [])])' "$(ls -t "$out"/windows-*.json | head -1)" 2>/dev/null)"
ls -l "$out/shots"
tar -czf "$out/report.tgz" -C "$out" --exclude report.tgz . 2>/dev/null || true
echo "RGC exit=$status"
exit "$status"
