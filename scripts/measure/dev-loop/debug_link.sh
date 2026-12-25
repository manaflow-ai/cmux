#!/usr/bin/env bash
# goal dev-loop-ceiling, loop debug_link: what a one-file Swift edit costs in the Debug build developers run
# (scripts/reload.sh --tag --build-only), split by xcodebuild's own task categories (-showBuildTimingSummary): Swift
# compile, the CmuxNextApp.framework link (Ld), the copy into the app, codesign and script phases. Leo, 2026-12-08:
# "what even causes us to need to rebuild the whole app JUST for swift/its ui".
#
#   scripts/measure/dev-loop/debug_link.sh OUT [N]          (from the repo root on a fleet Mac)
#   cmux-ci run --class exclusive --measurement --script scripts/measure/dev-loop-ceiling.sh --ref <sha> \
#     --arg=.build/dlc --arg=5 --arg=debug_link --artifact .build/dlc
#
# Arms: DLC_LINK_ARMS, `;`-separated; each arm is `name=SETTING=VALUE,SETTING=VALUE` (no settings: the checkout's
# own Debug settings), handed to reload.sh as CMUX_RELOAD_XCODEBUILD_SETTINGS. Default: below. Every
# arm builds in one DerivedData, one after another on one Mac: a cold build first, then one switch build per arm
# (its settings in place, not timed as a round), then N rounds appending a private file-scope declaration.
# dev-loop-ceiling.sh OUT N debug_link compare-edits compares that edit with changing a literal inside
# the existing private blur() body, both with the checkout's settings. Each arm starts from the original file.
# Writes OUT/debug_link.json (schema dev-loop-ceiling/loop/v1) and OUT/debug_link-<arm>-<round>.log.
set -uo pipefail

out="${1:-.build/dlc-debug_link}"
n="${2:-5}"
mkdir -p "$out"
out="$(cd "$out" && pwd)"
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
edited="Packages/macOS/CmuxNext/Sources/CmuxNextDesign/Text/TitleRoll.swift"
backup="$out/TitleRoll.swift.orig"
# 2026-12-08 step e07450a3 (29003fe5bf): DEAD_CODE_STRIPPING=NO, LD_DONT_RUN_DEDUPLICATION=YES and
# COMPILER_INDEX_STORE_ENABLE=NO each left a one-line edit at ~280 s (no-op ~96 s): the link is not the cost. These
# arms test the compile side: testability (internal decls in every swiftmodule, so a private edit may still change
# what dependents import) and explicit module builds (a dependency scan on every build, the no-op's suspect).
# 2026-12-13: Xcode's own planning (SWBBuildService 39 s and xcodebuild 14 s of CPU a startup_loop round) is the
# top cost now; these arms test it. An item that starts with '-' is an xcodebuild option
# (CMUX_RELOAD_XCODEBUILD_FLAGS), any other a build setting.
# 2026-12-15: reload.sh's Debug builds already turn explicit modules off (base below); a one-line private edit in
# CmuxNextDesign still cost ~200 s. Arms: testability off (Debug's ENABLE_TESTABILITY=YES puts internal decls in
# every swiftmodule, so a private edit may change what each importer of CmuxNextDesign sees and recompile them), and
# explicit modules back on, the setting before reload.sh dropped it. Each build prints which targets re-ran
# SwiftCompile (cascade.py tasks) and seconds per module from its activity log (cascade.py times).
# 2026-12-15 step 4342a8a2 (bb16edd, M4 Pro): base, ENABLE_TESTABILITY=NO and explicit modules each rebuilt the same
# 83 Swift targets, ~8,510 SwiftCompile tasks, for one private line in CmuxNextDesign: every file of every
# importer. These arms test the swift-driver's view of an upstream module: content hashes instead of mtimes
# (-enable-incremental-file-hashing), and cross-module incremental builds, which put each module's dependency
# graph in its swiftmodule so an importer recompiles only the files that use what changed. An item that starts
# with "swift:" is a Swift compiler flag (CMUX_RELOAD_SWIFT_FLAGS). Each edit round also prints whether
# CmuxNextDesign's swiftmodule, swiftdoc, abi.json and swiftsourceinfo bytes changed (cascade.py hashes).
default_arms="base=;hash=swift:-enable-incremental-file-hashing;hashxmod=swift:-enable-incremental-file-hashing,swift:-enable-experimental-cross-module-incremental-build;hashxmodnotest=swift:-enable-incremental-file-hashing,swift:-enable-experimental-cross-module-incremental-build,ENABLE_TESTABILITY=NO"
arms="${DLC_LINK_ARMS:-$default_arms}"
if [[ "${DLC_LINK_COMPARE_EDITS:-0}" == 1 ]]; then
  arms="base=;body="
fi
# Beside OUT, not in it: `cmux-ci run --artifact OUT` tars OUT's regular files, and a DerivedData is tens of GB.
dd="$(dirname "$out")/$(basename "$out")-DerivedData"

restore() {
  if [[ -f "$backup" ]]; then cp "$backup" "$edited" && rm -f "$backup"; fi
}
trap restore EXIT
trap 'restore; exit 130' INT TERM
cp "$edited" "$backup" || { echo "debug_link: no $edited" >&2; exit 1; }

export CMUX_DEV_BACKEND_MODE=local
# -showBuildTimingSummary on every build (reload.sh), the per-category seconds each round reports.
export CMUX_SWIFT_INCREMENTAL_DIAGNOSTICS=1
rows="$out/debug_link.rows"
: >"$rows"

build() { # ARM SETTINGS LABEL -> appends one row: arm label rc wall_s log
  local arm="$1" settings="" flags="" swiftflags="" label="$3" log="$out/debug_link-$1-$3.log" t0 t1 rc word
  for word in $2; do
    if [[ "$word" == swift:* ]]; then swiftflags+="${swiftflags:+ }${word#swift:}"
    elif [[ "$word" == -* ]]; then flags+="${flags:+ }$word"; else settings+="${settings:+ }$word"; fi
  done
  : >"$log.start"
  /usr/bin/python3 -I "$here/debug_link/cascade.py" hashes "$dd" CmuxNextDesign >"$log.hashes" 2>/dev/null || true
  t0=$(/usr/bin/python3 -c 'import time; print(time.time())')
  CMUX_RELOAD_XCODEBUILD_SETTINGS="$settings" CMUX_RELOAD_XCODEBUILD_FLAGS="$flags" CMUX_RELOAD_SWIFT_FLAGS="$swiftflags" \
    scripts/reload.sh --tag dlc-link --build-only --no-global-cli-links --derived-data "$dd" >"$log" 2>&1
  rc=$?
  t1=$(/usr/bin/python3 -c 'import time; print(time.time())')
  # reload.sh keeps xcodebuild's own output (the timing summary) in the log it names; the next build reuses it.
  local xlog
  xlog="$(sed -n 's/^==> log: //p' "$log" | tail -1)"
  if [[ -n "$xlog" && -f "$xlog" ]]; then cp "$xlog" "$out/debug_link-$arm-$label.xcodebuild.log"; fi
  printf '%s\t%s\t%s\t%s\t%s\n' "$arm" "$label" "$rc" \
    "$(/usr/bin/python3 -c "print(round($t1 - $t0, 2))")" "$log" >>"$rows"
  echo "debug_link: $arm $label rc=$rc $(/usr/bin/python3 -c "print(round($t1 - $t0, 1))") s"
  # The split on stdout too: run as the step's own script, it reaches the step log even when no artifact comes back.
  /usr/bin/python3 -I "$here/debug_link/report.py" --categories "$out/debug_link-$arm-$label.xcodebuild.log" || true
  /usr/bin/python3 -I "$here/debug_link/cascade.py" tasks "$out/debug_link-$arm-$label.xcodebuild.log" || true
  local alog
  alog="$(ls -t "$dd"/Logs/Build/*.xcactivitylog 2>/dev/null | head -1)"
  if [[ -n "$alog" && "$alog" -nt "$log.start" ]]; then
    cp "$alog" "$out/debug_link-$arm-$label.xcactivitylog"
    /usr/bin/python3 -I "$here/debug_link/cascade.py" times "$alog" 12 || true
  fi
  rm -f "$log.start"
  /usr/bin/python3 -I "$here/debug_link/cascade.py" hashes "$dd" CmuxNextDesign "$log.hashes" || true
  rm -f "$log.hashes"
  return "$rc"
}

rc=0
first=1
IFS=';' read -ra arm_list < <(printf '%s\n' "$arms")
for spec in "${arm_list[@]}"; do
  arm="${spec%%=*}"
  settings="${spec#*=}"
  settings="${settings//,/ }"
  cp "$backup" "$edited"
  if [[ $first -eq 1 ]]; then
    build "$arm" "$settings" cold || rc=1
    first=0
  fi
  build "$arm" "$settings" switch || rc=1
  build "$arm" "$settings" noop || rc=1
  for ((i = 1; i <= n; i++)); do
    if [[ "${DLC_LINK_COMPARE_EDITS:-0}" == 1 && "$arm" == body ]]; then
      # Always start from the backup. Refuse a stale edit site instead of timing a no-op.
      /usr/bin/python3 -I - "$backup" "$edited" "$i" <<'PY' || exit 1
from pathlib import Path
import sys

data = Path(sys.argv[1]).read_bytes()
needle = b"kCIInputRadiusKey: 0]"
if data.count(needle) != 1:
    sys.exit("debug_link: expected one blur radius in TitleRoll.swift")
Path(sys.argv[2]).write_bytes(data.replace(needle, b"kCIInputRadiusKey: " + sys.argv[3].encode() + b"]"))
PY
    else
      printf '\nprivate let dlcDebugLinkEdit%s = %s\n' "$i" "$RANDOM" >>"$edited"
    fi
    build "$arm" "$settings" "edit$i" || rc=1
  done
done
restore

/usr/bin/python3 -I "$here/debug_link/report.py" "$rows" "$out/debug_link.json" "$n" || rc=1
exit "$rc"
