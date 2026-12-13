#!/usr/bin/env bash
# Temporary regression replay for #22648. Run only in the existing read-only PR canary.
set -euo pipefail
[[ "${GITHUB_EVENT_NAME:-}" == pull_request && "${GITHUB_JOB:-}" == smoke && "$(uname -m)" == arm64 ]]
source scripts/ci/lib/signing-runtime-guard.sh
cmux_signing_runtime_guard
root="$(mktemp -d /tmp/cmux-replay.XXXXXX)"
mounted=
cleanup() {
  if [[ -n "$mounted" ]]; then hdiutil detach "$mounted" || return 1; fi
  rm -rf "$root"
}
trap cleanup EXIT
stage() {
  local build="$1" sha="$2" source="$3" dir="$root/$1" app bundle version commit assessment
  echo "Verifying $build"
  mkdir -p "$dir/m"
  local file="cmux-nightly-next-macos-arm64-$build.dmg"
  # GitHub retained the same immutable candidate (asset 875628982). The
  # control is older than the retained window. Always check the pinned digest.
  if [[ "$build" != 4913430302601 ]] || ! curl -fsSL --max-time 75 --proto '=https' --proto-redir '=https' \
      -o "$dir/app.dmg" "https://github.com/manaflow-ai/cmux/releases/download/nightly-next/$file"; then
    curl -fsSL --retry 1 --retry-all-errors --max-time 100 --proto '=https' --proto-redir '=https' -o "$dir/app.dmg" \
      "https://files-next.cmux.com/nightly-next/$file"
  fi
  printf '%s  %s\n' "$sha" "$dir/app.dmg" | shasum -a 256 -c -
  xcrun stapler validate "$dir/app.dmg"
  hdiutil attach "$dir/app.dmg" -readonly -nobrowse -mountpoint "$dir/m"
  mounted="$dir/m"
  app="$dir/m/cmux NIGHTLY.app"
  bundle="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$app/Contents/Info.plist")"
  version="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$app/Contents/Info.plist")"
  commit="$(/usr/libexec/PlistBuddy -c 'Print :CMUXCommit' "$app/Contents/Info.plist")"
  [[ "$bundle" == com.cmuxterm.app.nightly && "$version" == "$build" && "$commit" =~ ^[a-f0-9]{7,40}$ && "$source" == "$commit"* ]]
  # Same notary policy as the scheduled canary at 275cae5. A single-round
  # build has a DMG ticket and requires Gatekeeper's explicit app verdict.
  assessment="$(spctl -a -vv --type execute "$app" 2>&1)" || { printf '%s\n' "$assessment"; exit 1; }
  printf '%s\n' "$assessment"
  if ! xcrun stapler validate "$app"; then
    grep -Fq 'source=Notarized Developer ID' <<<"$assessment" || exit 1
  fi
  ditto "$app" "$dir/cmux NIGHTLY.app"
  codesign --verify --deep --strict "$dir/cmux NIGHTLY.app"
  spctl -a -vv --type execute "$dir/cmux NIGHTLY.app"
  hdiutil detach "$mounted"
  mounted=
  echo "Verified build=$build source=$commit digest=$sha"
}
probe() {
  local dir="$root/$1"
  echo "Isolated New Tab build=$1"
  scripts/ci/frame-pacing/console-session.sh \
    scripts/smoke-signed-app-cli.sh "$dir/cmux NIGHTLY.app" --canary
}
stage 4905109571101 ac7a00d3aecfe94147d8cd900dd047adb48dc286a02d2e370b1339307f581f78 025d143314c13df5d83c64aee0437879396887a7
stage 4913430302601 0860e3bdeccc9a1fdacd605a0ba32b1ebd8735a10439caf52751a074cb36bf3f 50e343aaeebd8b9a45023732de95aa1dbcce7829
status=0
probe 4905109571101 || status=1
probe 4913430302601 || status=1
exit "$status"
