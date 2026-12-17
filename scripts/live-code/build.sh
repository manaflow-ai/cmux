#!/usr/bin/env bash
# A live code build (docs/cmux-next/live-code.md): the app built with CMUX_LIVE_CODE_BUILD=1, then
# linked again with only the CmuxNext symbols it exports made interposable. One pass is not
# enough: CMUX_LIVE_CODE_BUILD alone builds an app no patch can repoint, and a blanket
# -interposable stops it at launch (a private type's symbol dyld cannot bind).
#   scripts/live-code/build.sh OUT [TAG [CONFIG]] [ENV=VALUE...]
# OUT gets xcodebuild.log (the full build's log, which scripts/live-code/patch.py compiles patches
# from), interposable.txt and app-path; the last line printed is the app's path. TAG defaults to
# live-code, CONFIG to Debug (bench for the fleet's measurement); ENV=VALUE pairs go to reload.sh.
# CMUX_LIVE_CODE_KEEP_APP=PATH (live mode, scripts/live-code/live-mode.py) builds with
# `--build-only --keep-app PATH`: the running app of TAG keeps running and the live code build waits
# at PATH for the swap. CMUX_LIVE_CODE_DERIVED_DATA=DIR builds in its own derived data, so the
# normal build's stays as it is and the patches' intermediates stay the live build's. A DerivedData with no
# build starts from the commit's seed (seed.sh), CMUX_LIVE_CODE_SEED=0 skips it.
set -euo pipefail
out="$(mkdir -p "${1:?usage: build.sh OUT [TAG [CONFIG]] [ENV=VALUE...]}" && cd "$1" && pwd)"; shift
tag="live-code"; config="debug"
if [[ $# -gt 0 && "$1" != *=* ]]; then tag="$1"; shift; fi
if [[ $# -gt 0 && "$1" != *=* ]]; then config="$1"; shift; fi
cd "$(dirname "${BASH_SOURCE[0]}")/../.."
build_start=$SECONDS
reload() { # LOG [ENV=VALUE...]: one live code build; prints the app path
  local log="$1"; shift
  # A failed build is reported below, from its log, so the pipeline's status is not the step's.
  local keep=()
  [[ -n "${CMUX_LIVE_CODE_KEEP_APP:-}" ]] && keep=(--build-only --keep-app "$CMUX_LIVE_CODE_KEEP_APP")
  [[ -n "${CMUX_LIVE_CODE_DERIVED_DATA:-}" ]] && keep+=(--derived-data "$CMUX_LIVE_CODE_DERIVED_DATA")
  env "$@" CMUX_LIVE_CODE_BUILD=1 ./scripts/reload.sh --tag "$tag" --config "$config" ${keep[@]+"${keep[@]}"} 2>&1 | tee "$log" >&2 || true
  sed -n '/^App path:/{n;s/^ *//;p;}' "$log" | tail -n 1
}
fail_build() {
  echo "live-code build: the reload printed no app path" >&2
  local build_log; build_log="$(sed -n 's/^==> log: //p' "$1" | tail -n 1)"
  [[ -n "$build_log" && -f "$build_log" ]] && grep -E "\.swift:[0-9]+:[0-9]+: error|error: " "$build_log" | head -n 40 >&2
  exit 1
}
# 0. A DerivedData with no build yet starts from the seed of this commit (scripts/live-code/seed.sh): the
# build a fleet Mac made of it, so the first build compiles what differs, not the whole app.
# CMUX_LIVE_CODE_SEED=0 builds cold; a miss leaves everything as it was.
if [[ "${CMUX_LIVE_CODE_SEED:-1}" != 0 ]]; then
  seed_dd="${CMUX_LIVE_CODE_DERIVED_DATA:-}"
  if [[ -n "$seed_dd" && ! -d "$seed_dd/Build" ]]; then
    bash scripts/live-code/seed.sh restore "$seed_dd" "${CMUX_LIVE_CODE_SEED_REVISION:-HEAD}" "$tag" "$config" >&2 || true
  fi
fi
# The last interposable list of this tag and DerivedData, so the next build's first pass links with it and the second
# pass runs only when the CmuxNext symbols changed: a warm one-file edit then links once, not twice
# (swift-rebuild-delta 2026-12-09: 185 s + 106 s for one edit). A new list takes the other of two fixed names (a/b),
# so its link flag still changes and Xcode relinks, but the flag has two values, not one per symbol set: the path
# is in OTHER_LDFLAGS, which every target's configured hash covers, and a name per content gave each target a new
# key set in XCBuildData/build.db per symbol change. A warm slot Mac, 2026-12-12: build.db at 5.7 GB (191,327 keys,
# 387 configured hashes for one target) and 31 list files of 32 MB, none ever deleted.
list_dir="${CMUX_LIVE_CODE_DERIVED_DATA:-${XDG_CACHE_HOME:-$HOME/Library/Caches}/cmux-live-code/$tag-$config}"
prev_list="$(cat "$list_dir/live-code-interposable.path" 2>/dev/null || true)"
first_env=()
[[ -n "$prev_list" && -s "$prev_list" ]] && first_env=(CMUX_LIVE_CODE_INTERPOSABLE_LIST="$prev_list") || prev_list=""
# 1. Build and link, with the last list when there is one, else nothing interposable yet.
app="$(reload "$out/reload.log" "$@" ${first_env[@]+"${first_env[@]}"})"
[[ -n "$app" && -d "$app" ]] || fail_build "$out/reload.log"
# Where a build's seconds go, printed with "built in" (swift-rebuild-delta reads it): a warm one-file edit took
# 136 s of which xcodebuild's tasks were 8 s.
t=$SECONDS; t_reload=$((t - build_start)); t_relink=0
# The full build's xcodebuild log holds the frontend commands a patch compiles with; the relink
# below writes a new one.
log="$out/xcodebuild.log"
cp "$(sed -n 's/^==> log: //p' "$out/reload.log" | tail -n 1)" "$log"
bin="$app/Contents/MacOS/cmux"
[[ -f "$bin" ]] || bin="$(find "$app/Contents/MacOS" -maxdepth 1 -type f ! -name '*.dylib' | head -n 1)"
# 2. Interposable: what the app exports of the CmuxNext modules (lib/two-pass.sh). Then link again
# with that list: only the link step reruns.
# shellcheck source=scripts/live-code/lib/two-pass.sh
source scripts/live-code/lib/two-pass.sh
# shellcheck source=scripts/live-code/lib/xcodebuild-args.sh
source scripts/live-code/lib/xcodebuild-args.sh
# Every module's commands, not only this pass's: an incremental build logs the modules it compiled and no
# other, so a patch of a module it skipped found no command (live-probe.py's CmuxNextControl after a
# CmuxNextDesign edit: "no frontend compile"). The DerivedData keeps each module's last commands
# (live-code-commands.log, kept by the seed's prune); the modules this pass did not compile get theirs appended.
dd="$(cd "$(dirname "$app")/../../.." && pwd)"
if [[ -d "$dd/Build" ]]; then
  python3 -I scripts/live-code/lib/carry_commands.py "$log" "$dd/live-code-commands.log" \
    "-module-name (CmuxNext[A-Za-z0-9_]*|$(live_code_shared_modules | paste -sd '|' -)) " >&2 || true
fi
t_carry=$((SECONDS - t)); t=$SECONDS
live_code_list "$bin" "$out"
t_list=$((SECONDS - t)); t=$SECONDS
list="$list_dir/live-code-interposable-a.txt"
[[ "$prev_list" == "$list" ]] && list="$list_dir/live-code-interposable-b.txt"
if [[ -n "$prev_list" ]] && cmp -s "$out/interposable.txt" "$prev_list"; then
  list="$prev_list"
  echo "live-code build: the CmuxNext symbols are unchanged; the first pass linked with their list, no second link" >&2
else
  mkdir -p "$list_dir" && cp "$out/interposable.txt" "$list"
  # The first pass's logged link alone, with the new list, then the app signed again as reload.sh signs it:
  # about a minute. A second reload re-ran every target's script phases, signing and post-build steps, four
  # to six minutes on a warm slot. No link in the log, or one that fails, still takes the second reload.
  if python3 -I scripts/live-code/lib/relink.py "$log" "$bin" "$list" >&2 \
    && /usr/bin/codesign --force --sign "${CMUX_DEV_SIGN_IDENTITY:--}" --timestamp=none --generate-entitlement-der "$app" >&2; then
    echo "live-code build: linked again in place with the new list" >&2
  else
    app="$(reload "$out/reload-2.log" "$@" CMUX_LIVE_CODE_INTERPOSABLE_LIST="$list")"
    [[ -n "$app" && -d "$app" ]] || fail_build "$out/reload-2.log"
  fi
  printf '%s\n' "$list" > "$list_dir/live-code-interposable.path"
  t_relink=$((SECONDS - t)); t=$SECONDS
fi
# Only the list in use stays: the other name, and the per-content names earlier builds wrote, are superseded.
for old in "$list_dir"/live-code-interposable-*.txt; do
  if [[ -f "$old" && "$old" != "$list" ]]; then rm -f "$old"; fi
done
# Whether the CmuxNext modules compiled a file at a time, unoptimized and testable, as the live build
# asks; printed before the check, which a whole-module module can fail.
# One line for CmuxNextApp, and the other modules named only when one is not as asked.
# One read of the log for every module: a grep of it per module, and four more of its command lines, took
# 49 s of a 134 s warm one-file build (swift-rebuild-delta step 766025cb, "flags 49 s").
# The engine's `#if DEBUG || CMUX_BENCH_HOOKS || CMUX_LIVE_CODE`: without one, it compiles to nothing.
awk -v mods="$(live_code_targets | paste -sd ' ' -)" '
  BEGIN { n = split(mods, m, " ") }
  {
    for (i = 1; i <= n; i++) {
      if (!index($0, "-module-name " m[i] " ")) continue
      total[i]++
      if (index($0, "-whole-module-optimization")) wmo[i]++
      if (index($0, "-Onone")) onone[i]++
      if (index($0, "-enable-testing")) testing[i]++
      if ($0 ~ /-D ?(DEBUG|CMUX_BENCH_HOOKS|CMUX_LIVE_CODE)( |$)/) defined[i]++
    }
  }
  END {
    for (i = 1; i <= n; i++) {
      if (!total[i]) continue
      if (m[i] == "CmuxNextApp" || m[i] == "CmuxNextLiveCode" || wmo[i] + 0 != 0 || onone[i] + 0 != total[i] || testing[i] + 0 != total[i])
        printf "live-code build: %s frontend commands: %d, whole-module: %d, -Onone: %d, -enable-testing: %d, live code defined: %d\n", m[i], total[i], wmo[i], onone[i], testing[i], defined[i]
    }
  }' "$log" >&2
t_flags=$((SECONDS - t)); t=$SECONDS
live_code_check "$bin" "$out" || exit 1
echo "live-code build: built in $((SECONDS - build_start)) s (reload $t_reload s, carry $t_carry s, list $t_list s, relink $t_relink s, flags $t_flags s, check $((SECONDS - t)) s)"
grep -E -- "-module-name (CmuxNext[A-Za-z0-9_]*|$(live_code_shared_modules | paste -sd '|' -)) " "$log" > "$out/cmuxnext-commands.log" || true
printf '%s\n' "$app" > "$out/app-path"
echo "$app"
