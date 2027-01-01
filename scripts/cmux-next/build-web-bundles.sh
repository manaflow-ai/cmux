#!/bin/sh
# tooling-steps runs: scripts/cmux-next/web-bundle-key.py scripts/cmux-next/sync-app-runtime.sh
# Builds every web bundle the cmux-next app ships, from the current sources:
# the agent pane, the React pages, Agent Activity, the
# webviews app (diff, markdown and editor pages) and the Chief memory inspector,
# and writes the App Store packages (sync-app-runtime.sh --store).
# Every app build path runs it
# before it compiles (scripts/reload.sh, scripts/cmux-next/check-release-compile.sh,
# the macOS jobs of cmux-next.yml, the nightly-next build, nx-remote Swift test
# jobs), so a build never depends on a committed copy of the output (cx-vn5).
#
#   scripts/cmux-next/build-web-bundles.sh               # build what is stale
#   scripts/cmux-next/build-web-bundles.sh --force       # rebuild everything
#   scripts/cmux-next/build-web-bundles.sh --verify      # exit 1 if not current
#   scripts/cmux-next/build-web-bundles.sh --out-root D  # build into D (same
#                                                        # relative paths), no stamp
#   scripts/cmux-next/build-web-bundles.sh --from D      # install bundles built into D
#                                                        # for this source key, and stamp
#
# A build records the source key (web-bundle-key.py: every input file, bun's
# version) and the output digest in .web-bundles.key at the repository root
# (gitignored). The next run skips the build when both still match, so a warm
# tree costs about a second. Release and nightly builds pass --force.
#
# Needs the bun that webviews/package.json pins, or a newer one of the same major
# (scripts/check-webviews-bun-version.sh),
# and node 22.18 or newer. The fleet recipe provides both; locally:
# curl -fsSL https://bun.sh/install | bash -s bun-v<pin>
set -eu

ROOT="$(CDPATH='' cd -- "$(dirname -- "$0")/../.." && pwd)"
# An inherited `BUN_OPTIONS=--preload PATH` would fail every bun install here; this joins it to --preload=PATH,
# and gives bun a writable temp dir (EACCES on Hetzner slots).
. "$ROOT/scripts/lib/bun-options.sh"
# bun exits "EACCES accessing temporary directory" when its temp dir is not
# writable (hetzner-2-21, run 46053948772). Use the first writable candidate.
if [ -z "${BUN_TMPDIR:-}" ]; then
  for candidate in "${RUNNER_TEMP:-}" "${TMPDIR:-}" /tmp "${HOME:-}/.cache"; do
    [ -n "$candidate" ] || continue
    if mkdir -p "$candidate/bun-tmp" 2>/dev/null && [ -w "$candidate/bun-tmp" ]; then
      BUN_TMPDIR="$candidate/bun-tmp"
      export BUN_TMPDIR
      break
    fi
  done
fi
MODE=build
OUT_ROOT=""
REPORT_DIR="${CMUX_BUNDLE_REPORT_DIR:-}"
while [ $# -gt 0 ]; do
  case "$1" in
    --force) MODE=force ;;
    --verify) MODE=verify ;;
    --out-root)
      [ $# -ge 2 ] || { echo "error: --out-root needs a directory" >&2; exit 2; }
      case "$2" in /*) OUT_ROOT="$2" ;; *) OUT_ROOT="$PWD/$2" ;; esac
      shift ;;
    --report-dir)
      [ $# -ge 2 ] || { echo "error: --report-dir needs a directory" >&2; exit 2; }
      case "$2" in /*) REPORT_DIR="$2" ;; *) REPORT_DIR="$PWD/$2" ;; esac
      shift ;;
    --from)
      [ $# -ge 2 ] || { echo "error: --from needs a directory" >&2; exit 2; }
      MODE=from
      case "$2" in /*) FROM_ROOT="$2" ;; *) FROM_ROOT="$PWD/$2" ;; esac
      shift ;;
    -h|--help) sed -n '2,25p' "$0"; exit 0 ;;
    *) echo "usage: $0 [--force | --verify] [--out-root DIR] [--report-dir DIR] [--from DIR]" >&2; exit 2 ;;
  esac
  shift
done

# The output paths, relative to the repository root, and the builder of each.
PANE="Packages/macOS/CmuxNext/Sources/CmuxNextAgentPane/Resources/agent-pane"
PAGES="Packages/macOS/CmuxNext/Sources/CmuxNextPages/Resources/pages"
ACTIVITY="Packages/macOS/CmuxNext/Sources/CmuxNextAgentActivity/Resources/agent-activity"
APP="Resources/markdown-viewer/webviews-app"
INSPECTOR="Native/OptChat/optchat-chief/inspector"
STAMP="$ROOT/.web-bundles.key"

# inspector_page_current GENERATED: whether GENERATED is the committed inspector page. A checkout that holds the page
# compares bytes; a sparse checkout that leaves it out (cmux-next-web-bundle-publish.yml's push checkout holds only the
# source key's dirs) compares GENERATED's blob id with HEAD's tree entry, which a blobless clone has without a fetch.
# Before, a missing page read as stale and every push build from 670be4c4940 on failed (job 148511249466).
inspector_page_current() {
  if [ -e "$ROOT/$INSPECTOR/index.html" ]; then
    cmp -s "$1" "$ROOT/$INSPECTOR/index.html"
    return
  fi
  committed="$(git -C "$ROOT" rev-parse -q --verify "HEAD:$INSPECTOR/index.html" 2>/dev/null)" || {
    echo "error: $INSPECTOR/index.html is in neither this checkout nor HEAD's tree" >&2
    return 1
  }
  [ "$(git -C "$ROOT" hash-object -- "$1")" = "$committed" ]
}
KEY="$ROOT/scripts/cmux-next/web-bundle-key.py"

# APFS copy-on-write clone when available (macOS); plain recursive copy elsewhere.
copy_tree() {
  cp -cR "$1" "$2" 2>/dev/null || cp -R "$1" "$2"
}

local_cache_dir() {
  if [ -n "${CMUX_WEB_BUNDLES_CACHE_DIR:-}" ]; then
    printf '%s' "$CMUX_WEB_BUNDLES_CACHE_DIR"
  elif [ -n "${CI_SHARED_CACHE_DIR:-}" ]; then
    printf '%s' "${CI_SHARED_CACHE_DIR%/}/cmux-web-bundles"
  elif [ -n "${CMUX_CI_CACHE_DIR:-}" ]; then
    printf '%s' "${CMUX_CI_CACHE_DIR%/}/cmux-web-bundles"
  elif [ "$(uname -s)" = "Darwin" ]; then
    printf '%s' "$HOME/Library/Caches/cmux-web-bundles"
  else
    printf '%s' "${XDG_CACHE_HOME:-$HOME/.cache}/cmux-web-bundles"
  fi
}

# Restore all four web bundles from a local content-addressed APFS cache entry for SOURCE_KEY + bun version.
# Warm dev slots and branch-switching developers bounce between tip and feature branches; restoring a
# previously-built key takes <0.5 s via APFS clone instead of rebuilding all four bundlers (35-230 s).
restore_local_cache() {
  [ "${CMUX_WEB_BUNDLES_LOCAL_CACHE:-1}" != 0 ] || return 1
  _lc_root="$(local_cache_dir)"
  _lc_bun="$(bun --version 2>/dev/null || echo none)"
  _lc_key="${1}-bun-${_lc_bun}"
  _lc_entry="$_lc_root/$_lc_key"
  [ -f "$_lc_entry/.complete" ] || return 1
  for _lc_path in "$PANE" "$PAGES" "$ACTIVITY" "$APP" "$INSPECTOR/index.html"; do
    [ -e "$_lc_entry/$_lc_path" ] || return 1
  done
  inspector_page_current "$_lc_entry/$INSPECTOR/index.html" || return 1
  rm -f "$STAMP"
  for _lc_path in "$PANE" "$PAGES" "$ACTIVITY" "$APP"; do
    mkdir -p "${ROOT:?}/$_lc_path"
    git -C "$ROOT" clean -fdqx -- "$_lc_path"
    copy_tree "$_lc_entry/$_lc_path/." "$ROOT/$_lc_path/"
  done
  _lc_out="$(python3 "$KEY" "$ROOT" --outputs)"
  printf '%s %s bun-%s\n' "$1" "$_lc_out" "$_lc_bun" > "$STAMP.tmp"
  mv "$STAMP.tmp" "$STAMP"
  touch "$_lc_entry" 2>/dev/null || true
  echo "web bundles restored from local cache ($(cut -c1-12 "$STAMP"))"
  return 0
}

save_local_cache() {
  [ "${CMUX_WEB_BUNDLES_LOCAL_CACHE:-1}" != 0 ] || return 0
  [ -f "$ROOT/$INSPECTOR/index.html" ] || return 0
  _lc_root="$(local_cache_dir)"
  _lc_bun="$(bun --version 2>/dev/null || echo none)"
  _lc_key="${1}-bun-${_lc_bun}"
  _lc_entry="$_lc_root/$_lc_key"
  _lc_tmp="$_lc_root/.tmp-${_lc_key}-$$"
  mkdir -p "$_lc_root" || return 0
  rm -rf "$_lc_tmp"
  mkdir -p "$_lc_tmp" || return 0
  for _lc_path in "$PANE" "$PAGES" "$ACTIVITY" "$APP"; do
    mkdir -p "$_lc_tmp/$(dirname "$_lc_path")"
    copy_tree "$ROOT/$_lc_path" "$_lc_tmp/$_lc_path" || { rm -rf "$_lc_tmp"; return 0; }
    rm -f "$_lc_tmp/$_lc_path/GENERATED.md"
  done
  mkdir -p "$_lc_tmp/$INSPECTOR"
  cp "$ROOT/$INSPECTOR/index.html" "$_lc_tmp/$INSPECTOR/index.html" || { rm -rf "$_lc_tmp"; return 0; }
  : > "$_lc_tmp/.complete"
  if [ -d "$_lc_entry" ]; then
    rm -rf "$_lc_tmp"
    touch "$_lc_entry" 2>/dev/null || true
  else
    mv "$_lc_tmp" "$_lc_entry" 2>/dev/null || rm -rf "$_lc_tmp"
  fi
  # Keep the newest CMUX_WEB_BUNDLES_CACHE_KEEP (default 8) entries by mtime (space-safe).
  python3 - "$_lc_root" "${CMUX_WEB_BUNDLES_CACHE_KEEP:-8}" <<'PYPRUNE' 2>/dev/null || true
import os, shutil, sys
root, keep = sys.argv[1], max(1, int(sys.argv[2]))
entries = []
for name in os.listdir(root):
    if "-bun-" not in name or name.startswith("."):
        continue
    full = os.path.join(root, name)
    if os.path.isdir(full):
        try:
            entries.append((os.stat(full).st_mtime, full))
        except OSError:
            pass
entries.sort(reverse=True)
for _, old in entries[keep:]:
    shutil.rmtree(old, ignore_errors=True)
PYPRUNE
}

restore_prism_cache() {
  [ "${CMUX_WEB_BUNDLES_PRISM_CACHE:-1}" != 0 ] || return 1
  [ "${CMUX_PRISMD_DISABLE:-0}" != 1 ] || return 1
  [ -f "$ROOT/scripts/dev/prism-hydrate-artifacts.py" ] || return 1
  _pc_bun="$(bun --version 2>/dev/null || echo none)"
  _pc_tmp="$(mktemp -d "${TMPDIR:-/tmp}/cmux-wb-prism.XXXXXX")" || return 1
  if ! python3 -I "$ROOT/scripts/dev/prism-hydrate-artifacts.py" hydrate \
      --artifact web-bundles --repo "$ROOT" --key "$1" --dest "$_pc_tmp/entry" --strict >/dev/null 2>&1; then
    rm -rf "$_pc_tmp"
    return 1
  fi
  for _pc_path in "$PANE" "$PAGES" "$ACTIVITY" "$APP" "$INSPECTOR/index.html"; do
    if [ ! -e "$_pc_tmp/entry/$_pc_path" ]; then
      rm -rf "$_pc_tmp"
      return 1
    fi
  done
  if ! inspector_page_current "$_pc_tmp/entry/$INSPECTOR/index.html"; then
    rm -rf "$_pc_tmp"
    return 1
  fi
  rm -f "$STAMP"
  for _pc_path in "$PANE" "$PAGES" "$ACTIVITY" "$APP"; do
    mkdir -p "${ROOT:?}/$_pc_path"
    git -C "$ROOT" clean -fdqx -- "$_pc_path"
    copy_tree "$_pc_tmp/entry/$_pc_path/." "$ROOT/$_pc_path/"
  done
  _pc_out="$(python3 "$KEY" "$ROOT" --outputs)"
  printf '%s %s bun-%s\n' "$1" "$_pc_out" "$_pc_bun" > "$STAMP.tmp"
  mv "$STAMP.tmp" "$STAMP"
  rm -rf "$_pc_tmp"
  echo "web bundles restored from Prism CAS ($(cut -c1-12 "$STAMP"))"
  return 0
}

save_prism_cache() {
  [ "${CMUX_WEB_BUNDLES_PRISM_CACHE:-1}" != 0 ] || return 0
  [ "${CMUX_PRISMD_DISABLE:-0}" != 1 ] || return 0
  [ -f "$ROOT/scripts/dev/prism-hydrate-artifacts.py" ] || return 0
  [ -f "$ROOT/$INSPECTOR/index.html" ] || return 0
  python3 -I "$ROOT/scripts/dev/prism-hydrate-artifacts.py" publish \
    --artifact web-bundles --repo "$ROOT" --key "$1" >/dev/null 2>&1 || true
}

# CMUX_WEB_BUNDLES_TOOLS_OPTIONAL=1 (scripts/reload.sh while the bundles are
# still committed): a missing or wrong bun or node is a warning and exit 0, so
# a build log does not show an "error:" line for a build that ships the
# committed bundles. Any other failure still fails.
missing_tool() {
  if [ "${CMUX_WEB_BUNDLES_TOOLS_OPTIONAL:-0}" = 1 ]; then
    echo "warning: $1 (this build ships the committed bundles)" >&2
    exit 0
  fi
  echo "error: $1" >&2
  exit 1
}

need_bun() {
  want="$(python3 -I "$ROOT/scripts/webviews_bun_version.py" "$ROOT/webviews/package.json" 2>/dev/null || true)"
  if ! command -v bun >/dev/null 2>&1; then
    missing_tool "the cmux-next web bundles need bun ${want:-(see webviews/package.json devEngines)} or newer; install it: curl -fsSL https://bun.sh/install | bash -s bun-v${want:-<version>}"
  fi
  if [ "${CMUX_WEB_BUNDLES_TOOLS_OPTIONAL:-0}" = 1 ] && ! "$ROOT/scripts/check-webviews-bun-version.sh" --quiet; then
    missing_tool "the cmux-next web bundles need bun ${want:-(see webviews/package.json devEngines)} or newer; $(command -v bun) is bun $(bun --version); install it: curl -fsSL https://bun.sh/install | bash -s bun-v${want:-<version>}"
  fi
  "$ROOT/scripts/check-webviews-bun-version.sh"
  # `vp build` (the webviews app) runs on node when node is on PATH and on bun
  # otherwise, and the two emit different bytes (Vite stringifies its preload
  # helper with the runtime's Function.prototype.toString). Require node so
  # every host builds the same app; Vite+ needs node 22.18 or newer.
  if ! command -v node >/dev/null 2>&1 \
    || ! node -e 'const [a, b] = process.versions.node.split(".").map(Number); process.exit(a > 22 || (a === 22 && b >= 18) ? 0 : 1)'; then
    missing_tool "the webviews app build needs node 22.18 or newer on PATH (found: $(command -v node >/dev/null 2>&1 && node --version || echo none))"
  fi
}

current() {
  [ -f "$STAMP" ] || return 1
  [ "$(python3 "$KEY" "$ROOT" --stamp)" = "$(cat "$STAMP")" ]
}

# --verify ignores the bun field: the Xcode phase's PATH may lack bun.
verified() {
  [ -f "$STAMP" ] || return 1
  [ "$(python3 "$KEY" "$ROOT" --verify-stamp)" = "$(cut -d' ' -f1-2 "$STAMP")" ]
}

# The App Store packages the app bundles (AppPlatform/store: samples/apps and first-party-apps with
# a STORE marker) are build output too (Leo, 2026-10-21: "don't commit generatable files"): plain
# copies of committed packages, no bun, so every in-tree run writes them, and --verify checks them.
# Every checkout has the script; a scratch tree holding only the bundle scripts (the tests of
# --from, ensure-web-bundles and the report run) has no app platform to write, so it is skipped there.
STORE_SYNC="$ROOT/scripts/cmux-next/sync-app-runtime.sh"
[ -f "$STORE_SYNC" ] || STORE_SYNC=""

if [ "$MODE" = verify ]; then
  if [ -n "$STORE_SYNC" ] && ! "$STORE_SYNC" --store --check; then
    echo "error: the App Store packages are missing or stale; run scripts/cmux-next/build-web-bundles.sh" >&2
    exit 1
  fi
  if verified; then
    echo "web bundles are current"
    exit 0
  fi
  echo "error: the cmux-next web bundles are missing or stale; run scripts/cmux-next/build-web-bundles.sh" >&2
  exit 1
fi

# In-tree runs only: an --out-root build hands over web bundles, and --from writes the packages here.
if [ -z "$OUT_ROOT" ] && [ -n "$STORE_SYNC" ]; then
  "$STORE_SYNC" --store
fi

# The Cloud v2 bridge (build-cloud-v2-bridge.sh) is built here too, in-tree only, so every app
# build path has it before the Xcode phase that bundles it (bundle-acpmux.sh), whose PATH may
# lack bun. It has its own key, so it is checked on every run, whether or not the web bundles
# are current or restored. No bun here: the web build below reports that; the phase then says
# the app has no Cloud.
BRIDGE_BUILD="$ROOT/scripts/cmux-next/build-cloud-v2-bridge.sh"
if [ "${CMUX_SKIP_CLOUD_V2_BRIDGE:-0}" != 1 ] && [ -z "$OUT_ROOT" ] && [ -x "$BRIDGE_BUILD" ] && [ -f "$ROOT/cloud-ts/apps/cmux-bridge/src/main.ts" ]; then
  if "$BRIDGE_BUILD" --verify >/dev/null 2>&1; then
    :
  elif command -v bun >/dev/null 2>&1; then
    if [ "$MODE" = force ]; then "$BRIDGE_BUILD" --force; else "$BRIDGE_BUILD"; fi
  else
    echo "warning: no bun on PATH: the Cloud v2 bridge is not built (scripts/cmux-next/build-cloud-v2-bridge.sh)" >&2
  fi
fi

# A tree built elsewhere for this source key (cmux-next.yml's Linux web-bundles job caches
# `--out-root` builds by `web-bundle-key.py --source`): check it is complete, install it
# and stamp it, so the build below and every later build path skip. The caller restores
# it under that key, so the stamp's source key is the key it was built from.
if [ "$MODE" = from ]; then
  # The inspector page stays committed (optchat-chief compiles it in with
  # include_str!, and the brain build runs no bundle step): never removed here.
  for path in "$PANE" "$PAGES" "$ACTIVITY" "$APP" "$INSPECTOR/index.html"; do
    [ -e "$FROM_ROOT/$path" ] || { echo "error: $FROM_ROOT has no $path; build the web bundles instead" >&2; exit 1; }
  done
  # The check an in-tree build runs (build-optchat-inspector-web.sh --check): the page the
  # prebuilt tree generated for this source key must be the committed one.
  # A pull request build that left optional pages out (scripts/ci/oops/isolate.py) is installed only where
  # such a build may run; a strict build (nightly, release, a push, a local build) builds every page itself.
  if [ -s "$FROM_ROOT/$PAGES/__oops-dropped" ] && ! python3 "$ROOT/scripts/ci/oops/isolate.py" allowed | grep -q '^allowed'; then
    echo "error: $FROM_ROOT left out optional pages ($(tr '\n' ' ' < "$FROM_ROOT/$PAGES/__oops-dropped")); this build compiles every page: build the web bundles instead" >&2
    exit 1
  fi
  if ! inspector_page_current "$FROM_ROOT/$INSPECTOR/index.html"; then
    echo "error: generated file is stale; run scripts/cmux-next/build-optchat-inspector-web.sh and commit: $INSPECTOR/index.html" >&2
    exit 1
  fi
  rm -f "$STAMP"
  # An --out-root tree holds only what the builders wrote. The files a commit keeps in these
  # directories (their GENERATED.md notes, which the app bundles) stay as the checkout has
  # them, as an in-tree build leaves them: only untracked and ignored files are cleared, so a
  # copy that fails part way never loses a tracked file (the fallback build rewrites the rest).
  for path in "$PANE" "$PAGES" "$ACTIVITY" "$APP"; do
    mkdir -p "${ROOT:?}/$path"
    git -C "$ROOT" clean -fdqx -- "$path"
    copy_tree "$FROM_ROOT/$path/." "$ROOT/$path/"
  done
  python3 "$KEY" "$ROOT" --stamp > "$STAMP.tmp"
  mv "$STAMP.tmp" "$STAMP"
  if [ ! -s "$FROM_ROOT/$PAGES/__oops-dropped" ] && command -v bun >/dev/null 2>&1; then
    save_local_cache "$(cut -d' ' -f1 "$STAMP")"
  fi
  echo "web bundles restored ($(cut -c1-12 "$STAMP"))"
  exit 0
fi

# The common case, a reload with no web change (including a fresh worktree whose
# bundles were restored via --from or the local cache without running bun install):
# the stamp verifies every source and output digest, so skip bun install, local-cache
# recopy, and the bundlers.
if [ -z "$OUT_ROOT" ] && [ -z "$REPORT_DIR" ] && [ "$MODE" = build ] && current; then
  echo "web bundles are current ($(cut -c1-12 "$STAMP"))"
  exit 0
fi

need_bun
LOCAL_SOURCE_KEY=""
if [ -z "$OUT_ROOT" ] && [ -z "$REPORT_DIR" ] && [ "$MODE" = build ] && [ "${CMUX_WEB_BUNDLES_LOCAL_CACHE:-1}" != 0 ]; then
  LOCAL_SOURCE_KEY="$(python3 "$KEY" "$ROOT" --source)"
  if restore_local_cache "$LOCAL_SOURCE_KEY"; then
    exit 0
  fi
  if restore_prism_cache "$LOCAL_SOURCE_KEY"; then
    exit 0
  fi
fi
cd "$ROOT/webviews"
# The lockfile may have changed since node_modules was installed (a merge, a
# branch switch); a bundle built with other dependencies differs, so a change
# forces a reinstall.
# webviews_install: a reinstall when the lockfile changed (lib/webviews-install.sh); a scratch tree
# holding only this script (the bundle tests) installs as before.
if [ -f "$ROOT/scripts/cmux-next/lib/webviews-install.sh" ]; then
  . "$ROOT/scripts/cmux-next/lib/webviews-install.sh"
else
  webviews_install() { bun install --frozen-lockfile; }
fi
webviews_install >/dev/null
# The strings tables (inputs of the pane and page bundles, made from the commit's
# xcstrings catalogs and settings schema; CMUX_STRINGS_BEST_EFFORT=1 skips strict
# checks) and githubRefsStore.ts's wasm (RFD 0048, from cmux-tui crate
# cmux-github-refs) are independent build outputs ignored by git; run them in parallel.
GEN_LOGS="$(mktemp -d)"
trap 'rm -rf "$GEN_LOGS"' EXIT
(
  status=0
  bun scripts/pages/gen-strings.mjs > "$GEN_LOGS/gen-strings.log" 2>&1 || status=$?
  printf '%s\n' "$status" > "$GEN_LOGS/gen-strings.rc"
) &
gen_strings_pid=$!
(
  status=0
  bun scripts/gen-github-refs-wasm.mjs > "$GEN_LOGS/gen-github-refs-wasm.log" 2>&1 || status=$?
  printf '%s\n' "$status" > "$GEN_LOGS/gen-github-refs-wasm.rc"
) &
gen_wasm_pid=$!
wait "$gen_strings_pid" || true
wait "$gen_wasm_pid" || true
gen_strings_rc=1
[ -s "$GEN_LOGS/gen-strings.rc" ] && read -r gen_strings_rc < "$GEN_LOGS/gen-strings.rc"
gen_wasm_rc=1
[ -s "$GEN_LOGS/gen-github-refs-wasm.rc" ] && read -r gen_wasm_rc < "$GEN_LOGS/gen-github-refs-wasm.rc"
[ ! -s "$GEN_LOGS/gen-strings.log" ] || cat "$GEN_LOGS/gen-strings.log"
[ ! -s "$GEN_LOGS/gen-github-refs-wasm.log" ] || cat "$GEN_LOGS/gen-github-refs-wasm.log"
rm -rf "$GEN_LOGS"
trap - EXIT
if [ "$gen_strings_rc" != 0 ] || [ "$gen_wasm_rc" != 0 ]; then
  exit 1
fi
cd "$ROOT"

if [ -z "$OUT_ROOT" ] && [ -z "$REPORT_DIR" ] && [ "$MODE" = build ] && current; then
  echo "web bundles are current ($(cut -c1-12 "$STAMP"))"
  exit 0
fi

# The memory inspector page is committed too (optchat-chief compiles it in with
# include_str!). An in-tree build checks it in parallel with the four bundle builders below;
# an --out-root build writes its own copy under the output root.

out() {
  if [ -n "$OUT_ROOT" ]; then printf '%s/%s' "$OUT_ROOT" "$1"; else printf '%s/%s' "$ROOT" "$1"; fi
}

rm -f "$STAMP"
# A report run hands every builder its metafile folder through the environment (bundle-metafile.mjs).
if [ -n "$REPORT_DIR" ]; then
  mkdir -p "$REPORT_DIR"
  export CMUX_BUNDLE_REPORT_DIR="$REPORT_DIR" CMUX_PAGES_METAFILE="$REPORT_DIR/pages.json"
fi
# The builders run at once (ci-runner-min-per-day-100k; Leo, 2026-11-29: "de facto, im asking for 99% fewer
# minutes of ci time, period."): each writes only its own --out and its own mktemp folder, and the shared
# inputs are ready above (node_modules from the install, every strings table from the full gen-strings).
# CMUX_WEB_BUNDLES_PREPARED tells them so: the pane and pages builders skip their own gen-strings rerun
# (a write of the same tables another builder is reading) and the webviews app its own `bun install`.
# A builder run alone still prepares its inputs. Each builder's output is held in a file and printed whole
# when it ends, with its wall time; any failure fails the build, after every builder has ended.
# Share one persistent content-addressed React Compiler transform cache across all parallel builders
# (agent-pane, pages, webviews-app) and warm rebuilds on the same host. Both webviews/reactCompiler.mjs
# and webviews/scripts/agent-pane/reactCompilerPlugin.mjs key entries by lockfile + relative path + source
# hash and write atomically via temp-file + rename. An explicit caller setting (including empty string to
# opt out) is preserved.
if [ "${CMUX_VITE_TRANSFORM_CACHE+set}" != set ]; then
  export CMUX_VITE_TRANSFORM_CACHE="${CMUX_CI_CACHE_DIR:-${CI_SHARED_CACHE_DIR:-${XDG_CACHE_HOME:-$HOME/.cache}/cmux}}/webviews-transform-cache"
fi
export CMUX_WEB_BUNDLES_PREPARED=1
LOGS="$(mktemp -d)"
trap 'rm -rf "$LOGS"' EXIT
now() { perl -MTime::HiRes=time -e 'printf "%.1f", time'; }
BUILDERS=""
# spawn NAME COMMAND...: starts one builder in the background.
spawn() {
  name="$1"; shift
  (
    started="$(now)"
    status=0
    "$@" > "$LOGS/$name.log" 2>&1 || status=$?
    printf '%s %s\n' "$status" "$(perl -e 'printf "%.1f", $ARGV[1] - $ARGV[0]' "$started" "$(now)")" > "$LOGS/$name.done"
  ) &
  BUILDERS="$BUILDERS $name:$!"
}
spawn agent-pane "$ROOT/scripts/cmux-next/build-agent-pane-web.sh" --out "$(out "$PANE")"
# The Pages build also bundles the artifact iframe runtime; a report run records that graph too.
# It goes to this builder alone: the webviews app names its own sidecar, so no two share a file.
if [ -n "$REPORT_DIR" ]; then
  spawn pages env CMUX_ARTIFACT_RUNTIME_METAFILE="$REPORT_DIR/pages-artifact-runtime.json" \
    "$ROOT/scripts/cmux-next/build-pages-web.sh" --out "$(out "$PAGES")"
else
  spawn pages "$ROOT/scripts/cmux-next/build-pages-web.sh" --out "$(out "$PAGES")"
fi
spawn agent-activity "$ROOT/scripts/cmux-next/build-agent-activity-web.sh" --out "$(out "$ACTIVITY")"
spawn webviews-app "$ROOT/scripts/build-webviews-app.sh" --skip-checks --out "$(out "$APP")"
if [ -n "$OUT_ROOT" ]; then
  spawn optchat-inspector "$ROOT/scripts/cmux-next/build-optchat-inspector-web.sh" --out "$(out "$INSPECTOR")"
else
  spawn optchat-inspector-check "$ROOT/scripts/cmux-next/build-optchat-inspector-web.sh" --check
fi
failed=""
for entry in $BUILDERS; do
  name="${entry%%:*}"
  wait "${entry#*:}" || true
  status=1; took="?"
  [ -s "$LOGS/$name.done" ] && read -r status took < "$LOGS/$name.done"
  echo "== $name (${took} s, exit $status)"
  cat "$LOGS/$name.log"
  [ "$status" = 0 ] || failed="$failed $name"
done
if [ -n "$failed" ]; then
  case " $failed " in
    *" optchat-inspector-check "*)
      echo "error: generated file is stale; run scripts/cmux-next/build-optchat-inspector-web.sh and commit: $INSPECTOR/index.html" >&2 ;;
  esac
  echo "error: web bundle builders failed:$failed" >&2
  exit 1
fi
# An --out-root build (the PR-time compile preflight) writes its own inspector page and
# skipped the in-tree --check above; compare that page with the committed one, so a
# change to its inputs (sources, styles, webviews/bun.lock's esbuild) cannot merge stale.
if [ -n "$OUT_ROOT" ] && ! inspector_page_current "$OUT_ROOT/$INSPECTOR/index.html"; then
  echo "error: generated file is stale; run scripts/cmux-next/build-optchat-inspector-web.sh and commit: $INSPECTOR/index.html" >&2
  exit 1
fi

if [ -z "$OUT_ROOT" ] && [ -s "$ROOT/$PAGES/__oops-dropped" ]; then
  echo "web bundles built without the optional pages $(tr '\n' ' ' < "$ROOT/$PAGES/__oops-dropped")(ci-oops; not stamped, so the next build rebuilds them)"
elif [ -z "$OUT_ROOT" ]; then
  python3 "$KEY" "$ROOT" --stamp > "$STAMP.tmp"
  mv "$STAMP.tmp" "$STAMP"
  _built_key="$(cut -d' ' -f1 "$STAMP")"
  save_local_cache "${LOCAL_SOURCE_KEY:-$_built_key}"
  save_prism_cache "${LOCAL_SOURCE_KEY:-$_built_key}"
  echo "web bundles built ($(cut -c1-12 "$STAMP"))"
fi
