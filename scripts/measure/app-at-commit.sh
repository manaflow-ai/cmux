#!/usr/bin/env bash
# Sourced by a measure script whose bench builds a tagged cmux-next app (chat-open.sh, cef-tab.sh): with
# --build-at=SHA the app is built at SHA, a pull request's head or a base, while the bench itself is this
# checkout's. The fleet controller runs an unlisted scripts/measure script only at a commit on feat-cmux-next or
# main, so before this a pull request's head could not be an arm of these benches (cmux#44487's first Chromium
# page, the CMUX-571 chat-open A/B, 2026-11-17). launch-ready.sh's head=SHA does the same for its DMG builds.
#
#   measure_app_at_commit SHA TAG DIR [reload.sh args...]
# checks SHA out whole into the scratch worktree DIR (under the caller's scratch folder, which its EXIT trap
# removes), runs that commit's own scripts/reload.sh --tag TAG there, and prints the app's path on stdout (the
# build's log goes to stderr and DIR.reload.log). The build's DerivedData is this checkout's
# .build/DerivedData/cmux-measure-at, which a fleet worker keeps between steps, so a second commit near the first
# builds incrementally. Returns non-zero when the commit cannot be fetched or its build prints no app.

#   measure_remove_scratch DIR
# removes a measure script's scratch folder DIR in its EXIT trap (`trap 'measure_remove_scratch "$out"' EXIT`). A build
# at a commit leaves Go's module cache under DIR, which Go writes read-only: a plain rm -rf failed on it, and as the
# trap's last command its status became the step's (every --build-at bench ended exit 1, 2026-11-18). Never changes the
# status of a step whose body failed.

# A progress line while a build runs. The controller stops a measurement that prints nothing for 45 minutes
# (CMUX_CI_MEASURE_SILENT_MAX), and callers send this function's stderr to a file (relaunch-restore.sh's
# 2>"$out/reload-base.log"), so the cold Release builds of a base=SHA head=SHA pair printed nothing past that limit
# and the step was stopped as hung before its first round (cmux#58024's bench, 2026-11-26). Sourcing saves the
# step's own stdout as fd 9; measure_app_at_commit writes "still building" there every MEASURE_BUILD_PROGRESS_S
# seconds (300 by default), whatever its caller redirected.
exec 9>&1

# measure_remove_scratch lives in remove-scratch.sh, which scripts that build no app at a commit source alone.
. "$(dirname "${BASH_SOURCE[0]}")/remove-scratch.sh"

# measure_sparse_excludes_only FILE: FILE's sparse patterns check out everything but some folders.
measure_sparse_excludes_only() {
  local line all=false
  [[ -f "$1" ]] || return 1
  while IFS= read -r line || [[ -n "$line" ]]; do
    case "$line" in
      '' | '#'*) ;;
      '/*') all=true ;;
      '!/'*/) ;;
      *) return 1 ;;
    esac
  done <"$1"
  [[ "$all" == true ]]
}

measure_app_at_commit() {
  local sha="$1" tag="$2" tree="$3" root full status=0 app
  shift 3
  root="$(git rev-parse --show-toplevel)"
  # A depth only in a checkout that is already shallow (a fleet step's): never turn a full clone shallow.
  local depth=()
  [[ "$(git -C "$root" rev-parse --is-shallow-repository)" == true ]] && depth=(--depth=1)
  git -C "$root" cat-file -e "$sha^{commit}" 2>/dev/null \
    || git -C "$root" fetch -q --no-tags --no-recurse-submodules ${depth[@]+"${depth[@]}"} origin "$sha" \
    || git -C "$root" fetch -q --no-tags --no-recurse-submodules ${depth[@]+"${depth[@]}"} "${CMUX_MEASURE_FETCH_URL:-https://github.com/manaflow-ai/cmux.git}" "$sha" \
    || { echo "app-at-commit: cannot fetch $sha" >&2; return 1; }
  full="$(git -C "$root" rev-parse "$sha^{commit}")" || return 1
  # A worktree an earlier step left registered (its folder gone with that step's scratch folder) is dropped first.
  git -C "$root" worktree prune
  git -C "$root" worktree add -q --detach "$tree" "$full" || return 1
  # git worktree add copies a sparse checkout's patterns into the new worktree, so a sparse harness checkout (an agent's
  # wt checkout) built a partial tree: no webviews/, and the build failed at its web bundles (air-blue, 2026-11-21).
  # Patterns that only leave folders out ("/*" then "!/DIR/" lines) stay: a fleet step's source (since 2026-11-27) and a
  # wt checkout leave out cmux-next-ios/verify/, design media no build reads, and their promisor remote cannot give
  # those blobs back (a step's is its bundle file, removed once the step is checked out). Disabling them made git
  # lazy-fetch an omitted blob from that gone bundle, so every build=SHA bench failed before building ("could not
  # fetch 68c62ae4 from promisor remote", cmux23, 2026-11-29).
  if [[ "$(git -C "$tree" config --bool core.sparseCheckout 2>/dev/null)" == true ]] \
    && ! measure_sparse_excludes_only "$(git -C "$tree" rev-parse --path-format=absolute --git-path info/sparse-checkout)"; then
    git -C "$tree" sparse-checkout disable >&2 || return 1
  fi
  echo "app-at-commit: building $full ($(git -C "$root" log -1 --format=%s "$full" | cut -c1-80))" >&2
  # As the callers do for their own checkout: a step has empty submodules, and the build needs Ghostty's headers,
  # the ghostty-next tree and GhosttyKit.xcframework (a prebuilt download).
  local sub
  for sub in ghostty ghostty-next; do
    grep -q "path = $sub\$" "$tree/.gitmodules" 2>/dev/null || continue
    # Use the harness's retry helper even when the requested revision predates it.
    python3 "$root/scripts/ci/git_fetch_retry.py" --repo "$tree" --timeout 600 --stop-on-refusal -- \
      git -C "$tree" submodule update --init --depth 1 -- "$sub" >&2 || return 1
  done
  if [[ ! -f "$tree/GhosttyKit.xcframework/Info.plist" && -x "$tree/scripts/download-prebuilt-ghosttykit.sh" ]]; then
    if [[ -z "${GHOSTTYKIT_ARCHIVE_CACHE_DIR:-}" && -n "${CI_SHARED_CACHE_DIR:-}" ]]; then
      export GHOSTTYKIT_ARCHIVE_CACHE_DIR="$CI_SHARED_CACHE_DIR/ghosttykit-archives"
    fi
    (cd "$tree" && ./scripts/download-prebuilt-ghosttykit.sh) >&2 || return 1
  fi
  mkdir -p "$root/.build/DerivedData"
  # The explicit precompiled modules of the kept DerivedData go stale when a C header a module map names changes
  # between two commits, and every bench at a commit then failed its build ("cmux_layout_reducer_ffi.h has been
  # modified since the module file", drag-lag A/B, 2026-11-30; glass-parity step b144aae4 before
  # it, which removed them in that one script). They rebuild in seconds; the compiled Swift stays.
  rm -rf "$root/.build/DerivedData/cmux-measure-at/Build/Intermediates.noindex/SwiftExplicitPrecompiledModules"
  : >"$tree.reload.log"
  # The progress loop's stdout and stderr are /dev/null and its sleep closes fd 9, so a sleep it leaves behind holds
  # no pipe: a caller that sourced this file inside a $(...) (fd 9 is then that pipe) would otherwise wait for it.
  local every="${MEASURE_BUILD_PROGRESS_S:-300}" started progress
  started="$(date +%s)"
  (
    while sleep "$every" 9>&-; do
      echo "app-at-commit: still building $tag at ${full:0:12}, $(( $(date +%s) - started ))s: $(tail -n 1 "$tree.reload.log" 2>/dev/null | cut -c1-120)" >&9
    done
  ) >/dev/null 2>&1 &
  progress=$!
  # CMUX_STRINGS_BEST_EFFORT=1: a bench measures speed, so a translation the commit lacks warns instead of failing
  # the strict gen-strings in its webviews build (a bench of #58024 died there on a branch-wide l10n red, 2026-11-27).
  # CMUX_RELOAD_NATIVE_ARCH=1: the asked commit's own reload.sh decides the architectures, and one older than #66819
  # (2026-11-29) builds universal in any step that is not class exclusive. A light step's launch-tti at 59044978 then
  # built x86_64 too and failed at the link, since the app FFI xcframework is arm64 only ("symbol(s) not found for
  # architecture x86_64", step b25248e9, 2.9 h in). A bench only runs this Mac's slice; a caller's own value wins.
  # Every arm shares the kept DerivedData, so its explicit precompiled modules go stale when the next arm's commit
  # changes a C header a module map names (drag step 306c44bc, cmux22, 2026-11-30: the head arm failed on
  # "cmux_layout_reducer_ffi.h has been modified since the module file"; glass-parity.sh cleared them for its own
  # step only). They rebuild in seconds; the compiled Swift stays.
  rm -rf "$root/.build/DerivedData/cmux-measure-at/Build/Intermediates.noindex/SwiftExplicitPrecompiledModules"
  (cd "$tree" && CMUX_DEV_BACKEND_MODE=local CMUX_STRINGS_BEST_EFFORT=1 CMUX_RELOAD_NATIVE_ARCH="${CMUX_RELOAD_NATIVE_ARCH:-1}" \
    ./scripts/reload.sh --tag "$tag" \
    --derived-data "$root/.build/DerivedData/cmux-measure-at" "$@") 2>&1 | tee "$tree.reload.log" >&2 \
    && status="${PIPESTATUS[0]}" || status="${PIPESTATUS[0]}" # reload.sh's status, not tee's (no pipefail here)
  # An older commit can fail to compile under the worker's newer Xcode: the Swift compiler there enforces checks the
  # commit predates (a titlebar proof's head at b65d60b0, 2026-11-27, built under Xcode 27.2 on 2026-11-30: "main
  # actor-isolated static property 'curatedThemes' can not be referenced from a nonisolated context", step 2b3100f7).
  # Retry once under each other installed Xcode, newest first, in its own DerivedData (modules do not cross
  # compilers). MEASURE_AT_XCODE_FALLBACK=0 turns this off.
  if [[ "$status" != 0 && "${MEASURE_AT_XCODE_FALLBACK:-1}" != 0 ]] \
    && grep -qE "error: |BUILD FAILED" "$tree.reload.log"; then
    local current alt
    current="$(cd "${DEVELOPER_DIR:-$(xcode-select -p 2>/dev/null)}/../.." 2>/dev/null && pwd -P)"
    while IFS= read -r alt; do
      [[ -n "$alt" && -d "$alt/Contents/Developer" ]] || continue
      [[ "$(cd "$alt" && pwd -P)" == "$current" ]] && continue
      echo "app-at-commit: the build at ${full:0:12} failed under ${current:-the selected Xcode}; retrying under $alt" >&2
      (cd "$tree" && DEVELOPER_DIR="$alt/Contents/Developer" CMUX_DEV_BACKEND_MODE=local CMUX_STRINGS_BEST_EFFORT=1 \
        CMUX_RELOAD_NATIVE_ARCH="${CMUX_RELOAD_NATIVE_ARCH:-1}" ./scripts/reload.sh --tag "$tag" \
        --derived-data "$root/.build/DerivedData/cmux-measure-at-$(basename "$alt" .app)" "$@") 2>&1 \
        | tee "$tree.reload.log" >&2 && status="${PIPESTATUS[0]}" || status="${PIPESTATUS[0]}"
      [[ "$status" == 0 ]] && break
    done < <(ls -d /Applications/Xcode*.app 2>/dev/null | sort -rV)
  fi
  kill "$progress" 2>/dev/null || true
  wait "$progress" 2>/dev/null || true
  app="$(sed -n '/^App path:/{n;s/^ *//;p;}' "$tree.reload.log" | tail -n 1)"
  if [[ "$status" != 0 || -z "$app" || ! -d "$app" ]]; then
    # Say why: the error lines, or the log's last lines when none says error (a step that exits non-zero quietly).
    if [[ "$status" != 0 ]]; then
      echo "app-at-commit: the tagged reload at $full failed (status $status)" >&2
    else
      echo "app-at-commit: the tagged reload at $full printed no app path" >&2
    fi
    grep -E "error:|BUILD FAILED" "$tree.reload.log" | head -n 60 >&2 \
      || { echo "app-at-commit: no error line; the reload log's last lines:" >&2; tail -n 30 "$tree.reload.log" >&2; }
    [[ "$status" != 0 ]] && return "$status"
    return 1
  fi
  echo "app-at-commit: app of $full: $app" >&2
  printf '%s\n' "$app"
}
