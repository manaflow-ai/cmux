#!/usr/bin/env bash
# `cmux chat --on cloud --name NAME --repo OWNER/NAME --prompt 'pwd; git log -1' -w --json` in a published cmux
# NEXT NIGHTLY, on a fleet Mac, signed in: the read back of cmux#67401 (--name) and cmux#67301 (--repo). The
# NIGHTLY DMG is copied into a side instance (its own bundle id, data, daemon and config folder; the Mac's own apps
# are untouched), signed in with the step's own agent session (cmux-ci run --sign-in agent;
# cloud-mvp-nightly-readback.py prepare puts its refresh token in the copy's own token store file), with
# the Settings > Machines enrollment and placement gates on, plus experiments.cloudToggle for the full journey, in
# the copy's own settings only. chat-repo-nightly-readback.py then runs the copy's bundled `cmux` once and checks the
# answer names the chat and its turn ran in the clone.
#   cmux-ci run --class light --display --sign-in agent \
#     --script scripts/measure/chat-repo-nightly-readback.sh --ref <sha> \
#     [--arg=build=VERSION | --arg=dmg=URL] [--arg=repo=OWNER/NAME[@REF]] [--arg=name=NAME] \
#     --artifact .build/chat-repo-nightly-readback/report.tgz --timeout 1800
#   build=VERSION  a NIGHTLY's build number (CFBundleVersion): its DMG on files-next.cmux.com
#   dmg=URL        any NIGHTLY DMG (default: the newest in the NEXT feed)
#   repo=OWNER/NAME[@REF]  the repo the chat starts in (default manaflow-ai/cmux)
#   name=NAME      the chat's name (default chat-repo-readback-<epoch>)
# Leo, 2026-11-29 (ask-f40b8e6da3): "autocloud needs to be able to be at least as good if not better than lane
# start. i think we prev had cloud cli commands, but now we need to have stuff better for autocloud."
# Prints CRR PASS/FAIL lines, then the receipt (CHAT_REPO_READBACK {json}); report.tgz holds result.json and the
# raw answer. Exit 0 pass, 1 product failure, 3 rig. The copy and its sign-in are removed at the end.
set -uo pipefail
if [[ -f "$(dirname "${BASH_SOURCE[0]}")/nightly-dmg-cache.sh" ]]; then
  # shellcheck source=scripts/measure/nightly-dmg-cache.sh
  . "$(dirname "${BASH_SOURCE[0]}")/nightly-dmg-cache.sh"
fi
cd "$(dirname "$0")/../.." || exit 3
root="$PWD"
out="$root/.build/chat-repo-nightly-readback"
rm -rf "$out" && mkdir -p "$out"
dmg="" build="" repo="manaflow-ai/cmux" cname="chat-repo-readback-$(date +%s)"
for arg in "$@"; do
  case "$arg" in
    dmg=https://*) dmg="${arg#dmg=}" ;;
    build=*) build="${arg#build=}" ;;
    repo=?*) repo="${arg#repo=}" ;;
    name=?*) cname="${arg#name=}" ;;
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
echo "CRR host macOS $(sw_vers -productVersion) dmg $dmg"
# A Cloud chat needs the account: signed out, the run is the rig's (exit 3), not the product's.
[[ -n "${CMUX_CI_SIGNIN_FILE:-}" ]] || { echo "CRR FAIL rig: no CMUX_CI_SIGNIN_FILE (send the step with --sign-in agent)"; exit 3; }

work="$(mktemp -d "${TMPDIR:-/tmp}/chat-repo-readback.XXXXXX")"
mkdir -p "$work/side"; CMUX_SIDE_ROOT="$(cd "$work/side" && pwd -P)"; export CMUX_SIDE_ROOT
# LaunchServices and the fleet shell can use different homes. Give the copy and its CLI the same state root.
CMUX_NEXT_STATE_ROOT="$CMUX_SIDE_ROOT/state"
mkdir -m 700 "$CMUX_NEXT_STATE_ROOT" || exit 3
export CMUX_NEXT_STATE_ROOT
side="$root/scripts/cmux-next/side-instance.sh"
name="chatrepo"
cleanup() {
  "$side" stop "$name" --force >/dev/null 2>&1 || true
  "$side" remove "$name" --force >/dev/null 2>&1 || true
  [[ -n "${mnt:-}" ]] && hdiutil detach "$mnt" >/dev/null 2>&1
  rm -rf "$work"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

if declare -F measure_download_nightly_dmg >/dev/null 2>&1; then
  measure_download_nightly_dmg "$dmg" "$work/nightly.dmg" cmux-chat-repo-nightly/1 "CRR" || { echo "CRR FAIL rig: download failed"; exit 3; }
else
  curl -fsSL --proto '=https' --retry 3 --retry-all-errors -o "$work/nightly.dmg" "$dmg" || { echo "CRR FAIL rig: download failed"; exit 3; }
fi
mnt="$work/mnt"; mkdir -p "$mnt" "$work/app"
hdiutil attach -nobrowse -readonly -mountpoint "$mnt" "$work/nightly.dmg" >/dev/null || exit 3
ditto "$(find "$mnt" -maxdepth 1 -name '*.app' | head -1)" "$work/app/cmux NIGHTLY.app"
hdiutil detach "$mnt" >/dev/null; mnt=""
"$side" make "$name" --from "$work/app/cmux NIGHTLY.app" --label "cmux chat repo" --neutral-shell \
  --bundle-env "CMUX_NEXT_STATE_ROOT=$CMUX_NEXT_STATE_ROOT" >&2 || exit 3
app="$("$side" path "$name")"
config="$CMUX_SIDE_ROOT/$name/config"

# Settings and sign-in before the first launch, in the copy's own config and token store only.
python3 scripts/measure/cloud-mvp-nightly-readback.py prepare --app "$app" --config "$config" --out "$out" \
  | sed 's/^CMR /CRR /'
[[ ${PIPESTATUS[0]} -eq 0 ]] || exit 3
[[ -s "$out/token-store-path" ]] || { echo "CRR FAIL rig: the copy was not signed in"; exit 3; }

eval "$("$side" env "$name")"
# The runner's acpmux names are not the copy's (run 46212427562: the CLI asked a daemon no one started).
unset ACPMUX_HOME ACPMUX_SOCKET ACPMUX_SESSION_ID
# LaunchServices may omit a bundle environment entry on a copied NIGHTLY. Pass the root on the launch itself too,
# so the app and its bundled CLI always resolve the same credential store.
"$side" launch "$name" --env "CMUX_NEXT_STATE_ROOT=$CMUX_NEXT_STATE_ROOT" -- --skip-onboarding >&2 || exit 3
python3 scripts/measure/chat-repo-nightly-readback.py --app "$app" --repo "$repo" --name "$cname" --dmg "$dmg" --out "$out" \
  --control-socket "$("$side" socket "$name")" 2>&1 | tee "$out/run.log"
status=${PIPESTATUS[0]}
tar -czf "$out/report.tgz" -C "$out" --exclude report.tgz --exclude token-store-path . 2>/dev/null || true
echo "CRR exit=$status"
exit "$status"
