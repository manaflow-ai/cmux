#!/usr/bin/env bash
# A one-file Swift edit reloaded into a running tagged DEV build, both ways, on one fleet Mac in one run.
# Leo (2026-12-08): "what even causes us to need to rebuild the whole app JUST for swift/its ui anyways."
#   first   reload.sh --tag rpp --launch: the live code build, launched and adopted (live mode on)
#   patch   a body edit of CmuxNextDesign/Text/LabelText.swift, then reload.sh --tag rpp --launch again:
#           the patch path (live-mode.py reload-patch), no build
#   full    another edit, then CMUX_RELOAD_PATCH=0 reload.sh --tag rpp --launch: the incremental rebuild
#           and relaunch every reload did before
# OUT/result.txt gets one line per arm (seconds, exit, whether the patch path took it); OUT has each log
# and the input snapshot and changed path names needed to explain a fallback.
#   cmux-ci run --class exclusive --display --measurement --script scripts/measure/reload-patch-path.sh \
#     --ref SHA --arg OUT --artifact OUT
set -uo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/out-dir.sh"  # measure_out_dir: never an empty OUT
out="$(measure_out_dir reload-patch-path.sh "${1:-}")" || exit 2
cd "$(dirname "${BASH_SOURCE[0]}")/../.."
for sub in ghostty ghostty-next; do
  [ -e "$sub/.git" ] || git submodule update --init --depth 1 "$sub"
done
if [ ! -f GhosttyKit.xcframework/Info.plist ]; then
  rm -rf GhosttyKit.xcframework
  if [ -z "${GHOSTTYKIT_ARCHIVE_CACHE_DIR:-}" ] && [ -n "${CI_SHARED_CACHE_DIR:-}" ]; then
    export GHOSTTYKIT_ARCHIVE_CACHE_DIR="$CI_SHARED_CACHE_DIR/ghosttykit-archives"
  fi
  ./scripts/download-prebuilt-ghosttykit.sh
fi
file=Packages/macOS/CmuxNext/Sources/CmuxNextDesign/Text/LabelText.swift
trap 'git checkout -- "$file" 2>/dev/null || true' EXIT
res="$out/result.txt"; : > "$res"
input_snapshot="$HOME/Library/Caches/cmux-next/live-mode/rpp/dev/inputs.json"
export CMUX_DEV_BACKEND_MODE=local CMUX_DEV_BUILD_SWEEP=0
# A tagged launch needs an identity (reload.sh refuses one without), and a fleet worker has no ~/.secrets.
# The reload timing does not sign in, so a placeholder agent identity, 0600 in OUT, lets the DEV build launch.
creds="$out/agent.env"
( umask 077; printf "CMUX_UITEST_STACK_EMAIL=reload-patch-path@measure.invalid\nCMUX_UITEST_STACK_PASSWORD=unused\n" > "$creds" )
[ -f "$HOME/.secrets/cmux.env" ] && creds="$HOME/.secrets/cmux.env"
arm() { # NAME [ENV=VALUE...]: one reload of the tag, timed
  local name="$1"; shift
  local t=$SECONDS rc
  env "$@" ./scripts/reload.sh --tag rpp --launch --auth-profile agent --credentials-file "$creds" > "$out/$name.log" 2>&1; rc=$?
  local took=$((SECONDS - t)) path=build
  grep -q "^live patch: .* patched into the running" "$out/$name.log" && path=patch
  echo "${name}_s $took rc=$rc path=$path" | tee -a "$res"
  grep -h "^live patch:\|^==> reload succeeded" "$out/$name.log" | sed "s/^/  $name: /" | tee -a "$res"
}
edit() { # a comment line at the end of the file: the file changes, its types do not
  printf '\n// reload-patch-path %s\n' "$1" >> "$file"
}
record_inputs() {
  {
    printf '%s\n' '--- commit ---'
    git rev-parse HEAD
    if [[ -f "$input_snapshot" ]]; then
      printf '%s\n' '--- build input snapshot ---'
      cat "$input_snapshot"
    else
      printf '%s\n' '--- build input snapshot is absent ---'
    fi
    printf '%s\n' '--- changed tracked paths ---'
    git diff --ignore-submodules=none --name-only HEAD --
    printf '%s\n' '--- untracked paths ---'
    git ls-files --others --exclude-standard
  } > "$out/$1-inputs.txt" 2>&1
}
record_inputs before-first
arm first
record_inputs after-first
grep -q "^first_s .* rc=0" "$res" || { cat "$out/first.log" | tail -40; exit 1; }
sleep 5  # the watcher starts after the launch: let it read the build's compile commands
edit 1
record_inputs before-patch
arm patch
edit 2; arm full CMUX_RELOAD_PATCH=0
echo "--- live mode"; python3 scripts/live-code/live-mode.py status --tag rpp 2>&1 | tee -a "$res"
cat "$res"
grep -q "^patch_s .* rc=0 path=patch" "$res" &&
  grep -q "^full_s .* rc=0 path=build" "$res"
