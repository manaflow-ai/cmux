#!/usr/bin/env bash
# A read-back look at the published NIGHTLY itself, with no build and no change: for a pull request that merged
# before its cmux/ui-proof look ran (a stuck-check override; the fleet drops a merged PR's ui-proof look before it
# takes a Mac, "gate look: #N merged"), so what it draws is still seen on screen in the NIGHTLY that carries it.
# cmux#64286 merged that way on 2026-11-28 ("The pin icon on pinned rows has not been looked at on screen; the next
# NIGHTLY that carries it should be checked by eye") and its look was then refused as merged (step 39530b30).
#   cmux-ci run --class exclusive --label measure --display --script scripts/measure/nightly-look.sh \
#     --ref <feat-cmux-next sha> [--arg contains=SHA ...] [--arg state64=BASE64] [--arg video=0] [--arg nightly=URL] \
#     --artifact .build/nightly-look/report.tgz --timeout 1800
#   contains=SHA   a merged commit (40 hex) the NIGHTLY must carry: NLK-CONTAINS says yes or no for each, and a
#                  NIGHTLY that lacks one exits 4 before any shot (a look at an app without the change proves nothing)
#   state64=B64    a hot-verify steps file ({"steps": [...]}), base64, plain or gzipped, as ui-proof-look.sh takes it
#   video=0        no video.mp4
#   nightly=URL    a DMG other than the appcast's latest
# The look is hot-verify.py look with the NIGHTLY's own commit as the source: no layer, no build, so before/ and
# steps/ are NIGHTLY's own window. Prints NLK lines; report.tgz holds look/ (before/, after/, steps/, receipt.json).
set -uo pipefail
# shellcheck source=scripts/measure/nightly-dmg-cache.sh
source "$(cd "$(dirname "$0")" && pwd)/nightly-dmg-cache.sh"
cd "$(dirname "$0")/../.." || exit 3
root="$PWD"
out="$root/.build/nightly-look"
rm -rf "$out" && mkdir -p "$out"
contains=() state64="" video=1 nightly=""
for arg in "$@"; do
  case "$arg" in
    contains=*) contains+=("${arg#contains=}") ;;
    state64=*) state64="${arg#state64=}" ;;
    video=0|video=1) video="${arg#video=}" ;;
    nightly=https://*) nightly="${arg#nightly=}" ;;
    *) echo "unknown argument: $arg" >&2; exit 2 ;;
  esac
done
for sha in ${contains[@]+"${contains[@]}"}; do
  [[ "$sha" =~ ^[0-9a-f]{40}$ ]] || { echo "contains= takes a 40-hex commit" >&2; exit 2; }
done
hv="$root/scripts/cmux-next/hot-verify.py"
work="$(mktemp -d "${TMPDIR:-/tmp}/nightly-look.XXXXXX")"
mkdir -p "$work/side"; CMUX_SIDE_ROOT="$(cd "$work/side" && pwd -P)"; export CMUX_SIDE_ROOT
cleanup() {
  python3 "$hv" stop --side nlk-look --remove >/dev/null 2>&1 || true
  rm -rf "$work"
}
trap cleanup EXIT
echo "NLK host $(hostname -s) macOS $(sw_vers -productVersion)"

if [[ -z "$nightly" ]]; then
  nightly="$(curl -fsSL --proto '=https' --retry 3 --retry-all-errors -H "Cache-Control: no-cache" https://files-next.cmux.com/nightly-next/appcast-arm64.xml \
    | grep -oE 'url="https://[^"]+-macos-arm64-[0-9]+\.dmg"' | head -1 | cut -d'"' -f2)"
fi
measure_download_nightly_dmg "$nightly" "$work/nightly.dmg" "cmux-measure/1" "NLK" || { echo "NLK download failed"; exit 3; }
mkdir -p "$work/mnt" "$work/app"
hdiutil attach -nobrowse -readonly -mountpoint "$work/mnt" "$work/nightly.dmg" >/dev/null || exit 3
ditto "$(find "$work/mnt" -maxdepth 1 -name '*.app' | head -1)" "$work/app/cmux NIGHTLY.app"
measure_detach_dmg "$work/mnt"
app="$work/app/cmux NIGHTLY.app"
commit="$(plutil -extract CMUXCommit raw -o - "$app/Contents/Info.plist")"
# A nightly stamps CMUXCommit with 7 hex: resolve it as ui-proof-look.sh does.
if [[ ! "$commit" =~ ^[0-9a-f]{40}$ ]]; then
  short="$commit"
  commit="$(python3 -I "$root/scripts/cmux-next/hot-apply.py" app-commit "$app" --repo "$root" 2>/dev/null \
    | python3 -I -c 'import json, sys; d = json.load(sys.stdin); print(d["commit"] if d["resolved"] else "")' 2>/dev/null || true)"
  [[ "$commit" =~ ^[0-9a-f]{40}$ && "$commit" == "$short"* ]] || { echo "NLK cannot resolve the nightly's CMUXCommit $short"; exit 3; }
fi
echo "NLK nightly $nightly commit=$commit"

# shellcheck source=fetch-commit.sh
source "$root/scripts/measure/fetch-commit.sh"
missing=0
for sha in ${contains[@]+"${contains[@]}"}; do
  base="$(measure_merge_base "$root" "$sha" "$commit" 2>>"$out/fetch.err")" \
    || { echo "NLK cannot fetch $sha and $commit with a shared history:"; cat "$out/fetch.err"; exit 3; }
  if [[ "$base" == "$sha" ]]; then echo "NLK-CONTAINS $sha yes"; else echo "NLK-CONTAINS $sha no"; missing=1; fi
done
[[ "$missing" == 0 ]] || { echo "NLK the NIGHTLY lacks a contains= commit: no look"; exit 4; }

state_args=() video_args=()
if [[ -n "$state64" ]]; then
  printf '%s' "$state64" | base64 -D >"$work/steps.json" 2>/dev/null || printf '%s' "$state64" | base64 -d >"$work/steps.json" \
    || { echo "NLK state64= is not base64" >&2; exit 2; }
  if [[ "$(head -c2 "$work/steps.json" | od -An -tx1 | tr -d ' \n')" == 1f8b ]]; then
    gunzip -c <"$work/steps.json" >"$work/steps.json.plain" || { echo "NLK state64= gzip does not inflate" >&2; exit 2; }
    mv "$work/steps.json.plain" "$work/steps.json"
  fi
  state_args=(--state "$work/steps.json")
fi
[[ "$video" == 0 ]] && video_args=(--no-video)
python3 "$hv" look --source "sha:$commit" --app "$app" --side nlk-look --out "$out/look" --readback \
  ${state_args[@]+"${state_args[@]}"} ${video_args[@]+"${video_args[@]}"} 2>&1 | tee "$out/look.log"
code=${PIPESTATUS[0]}
echo "NLK-LOOK exit=$code shots=$(find "$out/look" -name '*.png' 2>/dev/null | wc -l | tr -d ' ')"
tar -czf "$out/report.tgz" -C "$out" --exclude report.tgz . 2>/dev/null || true
[[ "$code" == 0 ]]
