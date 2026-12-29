#!/usr/bin/env bash
# RFD 0166 F4: a published cmux NEXT NIGHTLY takes its web update by cas/1, read back on a fleet Mac (read-back only).
# Leo, 2026-11-25: "Ok well we can't be letting important rfds like that take breaks unless I put in fleet wide
# pauses, esp when this is stuff that materially improves the app".
# The NIGHTLY DMG is copied into a side instance (its own bundle id com.cmuxterm.app.nightly.side-*, which still takes
# web updates, its own data, daemon and config folder; the Mac's own apps are untouched). Its cmux-next.json turns on
# `updates.webCas` (off by default) at the Every Merge web channel; then scripts/measure/web-cas-readback.py asks
# `updates.web.check` over the copy's control socket and reads `updates.web.status` until `last_fetch` names the
# update it took: `by: cas` with what it read (range and meta bytes against the archive's size), or `archive` with
# why cas missed.
#   cmux-ci run --class exclusive --measurement --label measure --display \
#     --script scripts/measure/web-cas-readback.sh --ref <sha> [--arg=build=VERSION | --arg=dmg=URL] \
#     [--arg=channel=every-merge|nightly] --artifact .build/web-cas-readback/report.tgz --timeout 1800
#   build=VERSION  a NIGHTLY's build number (CFBundleVersion): its DMG on files-next.cmux.com
#   dmg=URL        any NIGHTLY DMG (default: the newest in the NEXT feed)
#   channel=NAME   the web channel the copy follows (default every-merge, the app's default)
# Prints the receipt (WEB_CAS_READBACK {json}); exit 0 only on a cas hit. The copy is removed at the end.
set -uo pipefail
cd "$(dirname "$0")/../.." || exit 3
root="$PWD"
out="$root/.build/web-cas-readback"
rm -rf "$out" && mkdir -p "$out"
dmg="" build="" channel="every-merge"
for arg in "$@"; do
  case "$arg" in
    dmg=https://*) dmg="${arg#dmg=}" ;;
    build=*) build="${arg#build=}" ;;
    channel=every-merge | channel=nightly) channel="${arg#channel=}" ;;
    *) echo "unknown argument: $arg" >&2; exit 2 ;;
  esac
done
if [[ -n "$build" ]]; then
  [[ "$build" =~ ^[0-9]+$ ]] || { echo "build=VERSION takes a NIGHTLY build number" >&2; exit 2; }
  dmg="https://files-next.cmux.com/nightly-next/cmux-nightly-next-macos-arm64-$build.dmg"
fi
if [[ -z "$dmg" ]]; then
  dmg="$(curl -fsSL --retry 3 --retry-all-errors https://files-next.cmux.com/nightly-next/appcast-arm64.xml \
    | grep -oE 'url="https://[^"]+-macos-arm64-[0-9]+\.dmg"' | head -1 | cut -d'"' -f2)"
fi
[[ "$dmg" == https://* ]] || { echo "no nightly DMG in the feed" >&2; exit 3; }
echo "WCR host $(hostname -s) macOS $(sw_vers -productVersion) dmg $dmg channel $channel"

work="$(mktemp -d "${TMPDIR:-/tmp}/web-cas-readback.XXXXXX")"
mkdir -p "$work/side"; CMUX_SIDE_ROOT="$(cd "$work/side" && pwd -P)"; export CMUX_SIDE_ROOT
side="$root/scripts/cmux-next/side-instance.sh"
name="webcas"
detach_dmg() {
  local target="$1" attempt=1 delay=0.5
  while (( attempt <= 4 )); do
    if hdiutil detach "$target" >/dev/null 2>&1; then
      return 0
    fi
    sleep "$delay"
    delay=$(( attempt ))
    attempt=$(( attempt + 1 ))
  done
  hdiutil detach -force "$target" >/dev/null 2>&1
}
cleanup() {
  "$side" remove "$name" >/dev/null 2>&1 || true
  [[ -n "${mnt:-}" ]] && detach_dmg "$mnt" || true
  rm -rf "$work"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

curl -fsSL --proto '=https' --retry 3 --retry-all-errors -o "$work/nightly.dmg" "$dmg" || { echo "WCR download failed"; exit 3; }
mnt="$work/mnt"; mkdir -p "$mnt" "$work/app"
hdiutil attach -nobrowse -readonly -mountpoint "$mnt" "$work/nightly.dmg" >/dev/null || exit 3
ditto "$(find "$mnt" -maxdepth 1 -name '*.app' | head -1)" "$work/app/cmux NIGHTLY.app"
detach_dmg "$mnt"; mnt=""
"$side" make "$name" --from "$work/app/cmux NIGHTLY.app" --label "cmux web cas" >&2 || exit 3
config="$CMUX_SIDE_ROOT/$name/config"
python3 scripts/measure/web-cas-readback.py prepare --config "$config" --channel "$channel" || exit 3
app="$("$side" path "$name")"
eval "$("$side" cli-env "$name")"  # the copy's CLI at the copy, not the runner's acpmux
"$side" launch "$name" --parked -- --skip-onboarding >&2 || exit 3
python3 scripts/measure/web-cas-readback.py run --app "$app" --pid-file "$CMUX_SIDE_ROOT/$name/pid" \
  --control-socket "$("$side" socket "$name")" --dmg "$dmg" --channel "$channel" --out "$out" 2>&1 | tee "$out/run.log"
status=${PIPESTATUS[0]}
"$side" stop "$name" >&2 || true
tar -czf "$out/report.tgz" -C "$out" --exclude report.tgz . 2>/dev/null || true
echo "WCR exit=$status"
exit "$status"
