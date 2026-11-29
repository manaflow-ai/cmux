#!/usr/bin/env bash
# The palette's first frame under duress (Lawrence, 2026-11-26: "on cmd p, the workspace pill takes an additional
# frame to come in. prob similar with other things like cmd shift A"; cmux#57845). PaletteScopeChipFirstFrameTests
# opens Cmd-P, Cmd-Shift-A and a page switch and asks whether the scope pill is in the panel before the run loop
# turns once. This runs that suite REPS times with every core but one kept busy (one `yes` each), once with the
# fix (the tree as checked out) and once with only PaletteController.swift put back at BEFORE, so both arms come
# from one build harness on one Mac.
#
#   cmux-ci run --repo manaflow-ai/cmux --class exclusive --script scripts/measure/palette-first-frame-duress.sh \
#     --ref SHA [--arg reps=10] [--arg before=8fa7dcbaaf8421f1450af3047933f42c1b88e586]
#
# Prints `PFF-DURESS {"arm":…,"pass":…,"runs":…,"busy":…,"cores":…,"load1":…}` per arm.
set -uo pipefail
root="$(cd "$(dirname "$0")/../.." && pwd)"
cd "$root" || exit 2
reps=10 before=8fa7dcbaaf8421f1450af3047933f42c1b88e586
for arg in "$@"; do
  case "$arg" in
    reps=*) reps="${arg#reps=}" ;;
    before=*) before="${arg#before=}" ;;
    *) echo "palette-first-frame-duress.sh: unknown argument $arg" >&2; exit 2 ;;
  esac
done
[[ "$reps" =~ ^[0-9]+$ && "$before" =~ ^[0-9a-f]{40}$ ]] || { echo "usage: reps=N before=SHA" >&2; exit 2; }
pkg=Packages/macOS/CmuxNext
file="$pkg/Sources/CmuxNextPalette/PaletteController.swift"
suite=PaletteScopeChipFirstFrameTests
cores="$(sysctl -n hw.ncpu 2>/dev/null || nproc)"
busy=$((cores > 1 ? cores - 1 : 1))
loaders=()
stop_load() { [[ ${#loaders[@]} -gt 0 ]] && kill ${loaders[@]+"${loaders[@]}"} 2>/dev/null; loaders=(); }
cleanup() { stop_load; git -C "$root" checkout -q HEAD -- "$file" 2>/dev/null; }
trap cleanup EXIT
load1() { sysctl -n vm.loadavg 2>/dev/null | awk '{print $2}' || cut -d' ' -f1 /proc/loadavg; }

arm() { # NAME: build once unloaded, then REPS runs under load
  local name="$1" pass=0 i
  echo "::group::$name: build and one unloaded run"
  bash scripts/ci/package-test-lane.sh suite "$pkg" "$suite"; local warm=$?
  echo "::endgroup::"
  for _ in $(seq "$busy"); do yes >/dev/null & loaders+=($!); done
  sleep 3
  local l1; l1="$(load1)"
  for i in $(seq "$reps"); do
    if bash scripts/ci/package-test-lane.sh suite "$pkg" "$suite" >"/tmp/pff-$name-$i.log" 2>&1; then
      pass=$((pass + 1))
    else
      grep -E "pill|chip|✘|failed" "/tmp/pff-$name-$i.log" | head -5
    fi
  done
  stop_load
  echo "PFF-DURESS {\"arm\":\"$name\",\"unloaded_pass\":$([[ $warm == 0 ]] && echo true || echo false),\"pass\":$pass,\"runs\":$reps,\"busy\":$busy,\"cores\":$cores,\"load1\":\"$l1\"}"
}

arm after
git -C "$root" cat-file -e "$before^{commit}" 2>/dev/null \
  || git -C "$root" fetch -q --no-tags --depth=1 https://github.com/manaflow-ai/cmux.git "$before" \
  || { echo "cannot fetch $before"; exit 3; }
git -C "$root" show "$before:$file" >"$file" || exit 3
arm before
exit 0
