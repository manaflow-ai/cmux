#!/usr/bin/env bash
# Point a running cmux at live web code, without an app build or relaunch (docs/cmux-next/hot-reload.md,
# plans/cmux-next/web-live-reload.md). It edits web-dev.json next to cmux-next.json, which every
# build watches while Settings > General > cmux Live (updates.liveWebReload) is on, the
# default (WebDevOverride.swift); every open page and agent pane, WebKit or Chromium, reloads on a change.
#
#   web-overlay.sh server --local [--worktree DIR] [--port N]
#                        # the default: run the webviews Vite server from a checkout on this Mac
#                        # (this one unless --worktree) and point the app at it; edits hot reload
#   web-overlay.sh server --slot
#                        # a remote slot declared in web-dev.json ("slot": {"host": H, "port": N}):
#                        # tunnel to it; when it does not answer, fall back to --local
#   web-overlay.sh server URL | off   # any loopback server; off also stops what `server` started
#   web-overlay.sh follow PR [--port N] [--fork]
#                        # serve that pull request's head: fetch it with git into a checkout this
#                        # script keeps, run the dev server there; again moves to the newest push.
#                        # A head on no branch of the repo (a fork) runs only with --fork
#   web-overlay.sh fleet [--ref SHA | --working-tree] [--tag T] [--workspace ID] [--submitter LOGIN]
#                        # build the app on the fleet (cmux-ci; the Linux pool for cmux-next; tag
#                        # web-overlay, workspace web-overlay:$USER) and install its web bundles
#   web-overlay.sh build              # build the web bundles in this checkout and install them
#   web-overlay.sh install DIR [--commit SHA]
#                        # install a build-web-bundles.sh --out-root DIR; manifest.json records
#                        # SHA, else DIR's .web-overlay-source (`build` writes it), else unknown
#   web-overlay.sh install-app APP    # install the web bundles of a built cmux .app
#   web-overlay.sh off                # bundled pages again (keeps the overlay files)
#   web-overlay.sh status
#
# The overlay folder is $CMUX_WEB_OVERLAY_DIR, else ~/Library/Application Support/cmux-next/web-overlay.
# An install copies the bundles into a new generation folder, swaps the agent-pane, pages and
# webviews-app symlinks to it one by one (a page loading mid-swap gets its bundled files), writes
# manifest.json last (the app reloads on it) and keeps the newest generations. A server wins over
# the overlay for the files it serves; a stopped server falls back to the overlay or bundle.
#
# The bundles talk to the app over the page bridge, so serve or build them from a tree close to the
# app's commit (CMUXCommit in the app's Info.plist): a tree much newer than the app can call ops the
# app does not have yet.
set -euo pipefail
if [[ $OSTYPE == darwin* ]] && ((BASH_VERSINFO[0] * 100 + BASH_VERSINFO[1] >= 501)); then BASH_COMPAT=50; fi  # macOS heredoc pipe hang: tests/test_bash_heredoc_pipe_guard.py

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
# An inherited `BUN_OPTIONS=--preload PATH` would fail every bun install here; this joins it to --preload=PATH.
. "$ROOT/scripts/lib/bun-options.sh"
# The app's settings file, whose folder holds web-dev.json: a DEV build's own (its CMUX_NEXT_CONFIG_FILE,
# which `cmux live` passes on), else NEXT's ~/.config/cmux-next since #53567 (BuildStatePaths.configDirectory).
# Writing web-dev.json into the Classic config folder pointed no release or nightly app anywhere (#56156).
config_file="${CMUX_NEXT_CONFIG_FILE:-$HOME/.config/cmux-next/cmux-next.json}"
config_dir="$(dirname "$config_file")"
web_dev="$config_dir/web-dev.json"
overlay="${CMUX_WEB_OVERLAY_DIR:-$HOME/Library/Application Support/cmux-next/web-overlay}"

# The bundles inside a build-web-bundles.sh output root, and their overlay names.
PANE="Packages/macOS/CmuxNext/Sources/CmuxNextAgentPane/Resources/agent-pane"
PAGES="Packages/macOS/CmuxNext/Sources/CmuxNextPages/Resources/pages"
APP="Resources/markdown-viewer/webviews-app"

# The comment block at the top of this file, up to `set`.
usage() { awk 'NR > 1 && !/^#/ { exit } NR > 1 { sub(/^# ?/, ""); print }' "$0"; exit "${1:-0}"; }
# What `server --local` and `server --slot` started (pid files, the dev server's log).
state="${CMUX_WEB_SLOT_STATE_DIR:-$HOME/Library/Caches/cmux-next/web-slot}"
DEFAULT_PORT=4200

# Sets keys of web-dev.json to JSON values in one write (`null` removes a key), keeping the others:
# set_key [--if-ours URL TOKEN] KEY VALUE [KEY VALUE]...
# Every write holds .web-dev.lock beside it, so each writer's read and write are one step. With
# --if-ours, it writes only while web-dev.json names server URL (`*`: any) with TOKEN (a non-empty
# one), and otherwise fails, writing nothing. Every running cmux NEXT build reloads every page on any
# change to the file, so a write that leaves its JSON as it is writes nothing, and a write that
# changes it names the running apps that reload.
set_key() {
  mkdir -p "$config_dir"
  python3 - "$web_dev" "$APP_PAGES" "$@" <<'PY'
import fcntl, json, os, re, subprocess, sys, tempfile
path, pages, pairs = sys.argv[1], sys.argv[2], sys.argv[3:]
lock = open(os.path.join(os.path.dirname(path), ".web-dev.lock"), "a")
fcntl.flock(lock, fcntl.LOCK_EX)  # released when this process ends
try:
    with open(path) as f:
        data = json.load(f)
    before = json.loads(json.dumps(data))
    if not isinstance(data, dict):
        data = {}
except (OSError, ValueError):
    data, before = {}, None
if pairs[:1] == ["--if-ours"]:
    url, token, pairs = pairs[1], pairs[2], pairs[3:]
    if not token or data.get("token") != token or url not in ("*", data.get("server")):
        sys.exit(3)
for key, raw in zip(pairs[::2], pairs[1::2]):
    value = json.loads(raw)
    if value is None:
        data.pop(key, None)
    else:
        data[key] = value
if data == before:
    print(f"{path}: unchanged, not written (no app reloads)")
    sys.exit(0)
fd, tmp = tempfile.mkstemp(dir=os.path.dirname(path), prefix=".web-dev.")  # 0600: it holds the token
with os.fdopen(fd, "w") as f:
    json.dump(data, f, indent=2)
    f.write("\n")
os.replace(tmp, path)  # one rename, so the app never reads half a file (and reloads once)
print(f"{path}: {json.dumps(data)}")
# The running apps that watch it: a main executable of an .app that ships the NEXT pages bundle.
try:
    listing = subprocess.run(["ps", "-axo", "command="], capture_output=True, text=True, timeout=5).stdout
except (OSError, subprocess.SubprocessError):
    listing = ""
apps = sorted({m.group(1) for m in re.finditer(r"^(/.*?\.app)/Contents/MacOS/", listing, re.M)
               if os.path.isdir(os.path.join(m.group(1), pages))})
print("reloads every page in: " + (", ".join(apps) if apps else "no running cmux NEXT app"))
PY
}

# The bundled pages of a cmux NEXT .app, and the web ABI file in them (WebDevOverride.bundledABI).
APP_PAGES="Contents/Resources/CmuxNext_CmuxNextPages.bundle"
APP_ABI="$APP_PAGES/Contents/Resources/pages/web-abi.json"
# The web ABI file of a checkout's web UI, which a dev server serves from.
TREE_ABI="webviews/src/web-abi.json"

# The apps a write to web-dev.json or the overlay is for: $CMUX_WEB_OVERLAY_APP, else the installed
# NEXT builds.
target_apps() {
  if [[ -n "${CMUX_WEB_OVERLAY_APP:-}" ]]; then
    echo "$CMUX_WEB_OVERLAY_APP"
  else
    printf '%s\n' "/Applications/cmux NIGHTLY.app" "/Applications/cmux NEXT.app"
  fi
}

# Exits 1, before anything is written, when the web ABI in file $1 (the web code of $2) is not the
# web ABI of a target app: the app would refuse that overlay (WebDevOverride.refusal), or its pages
# would call host ops it lacks, and any write to web-dev.json reloads every page it shows. A source
# or an app with no web-abi.json is not checked, as the app does not check it.
abi_preflight() {
  local apps=() app
  while IFS= read -r app; do apps+=("$app"); done < <(target_apps)
  python3 - "$1" "$2" "$APP_ABI" "${apps[@]}" <<'PY' || exit 1
import json, os, sys
source, what, app_abi, apps = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4:]
def abi(path):
    try:
        with open(path) as f:
            return int(json.load(f)["abi"])
    except (OSError, ValueError, KeyError, TypeError):
        return None
want = abi(source)
if want is None:
    sys.exit(0)
for app in apps:
    have = abi(os.path.join(app, app_abi)) if os.path.isdir(app) else None
    if have is not None and have != want:
        print(f"web-overlay.sh: nothing written: {what} needs web ABI {want}, {app} has web ABI {have} "
              f"(it would refuse it and reload every page); try it in a side copy instead: "
              f"`cmux app try .` in that checkout, or use a tree at web ABI {have}", file=sys.stderr)
        sys.exit(1)
PY
}

json_string() { python3 -c 'import json,sys; print(json.dumps(sys.argv[1]))' "$1"; }

# Copies the folder $1 to $2: an APFS clone on a Mac (cp -c, no file data copied), else a plain copy.
copy_tree() {
  if [[ "$(uname)" == Darwin ]] && cp -cR "$1" "$2" 2>/dev/null; then return 0; fi
  rm -rf "$2"
  cp -R "$1" "$2"
}

# Installs the bundles in $1 (agent pane), $2 (pages) and $3 (webviews app); $4 is their commit.
install_dirs() {
  local pane="$1" pages="$2" app="$3" source_commit="$4"
  local stamp gen
  abi_preflight "$pages/web-abi.json" "the overlay ($source_commit)"
  stamp="$(date -u +%Y%m%dT%H%M%SZ)-$$"
  gen="$overlay/.gen-$stamp"
  mkdir -p "$gen"
  local installed=()
  if [[ -f "$pane/index.html" ]]; then copy_tree "$pane" "$gen/agent-pane"; installed+=(agent-pane); fi
  if [[ -d "$pages" ]]; then copy_tree "$pages" "$gen/pages"; installed+=(pages); fi
  if [[ -d "$app" ]]; then copy_tree "$app" "$gen/webviews-app"; installed+=(webviews-app); fi
  if [[ ${#installed[@]} -eq 0 ]]; then
    rm -rf "$gen"
    echo "no web bundles in $pane, $pages or $app" >&2
    exit 1
  fi
  for name in "${installed[@]}"; do
    # A symlink renamed over the old one: each surface switches in one step.
    ln -sfn ".gen-$stamp/$name" "$overlay/.$name.next"  # -n: a leftover link is replaced, not entered
    mv -fh "$overlay/.$name.next" "$overlay/$name" 2>/dev/null || mv -fT "$overlay/.$name.next" "$overlay/$name"
  done
  # The native interface the bundles need (their pages/web-abi.json): the app refuses an overlay
  # whose abi is not its own (WebDevOverride.refusal), as it refuses such a web update.
  python3 - "$overlay" "$stamp" "$source_commit" "$pages/web-abi.json" "${installed[@]}" <<'PY'
import json, os, sys, tempfile
overlay, stamp, commit, abi_file, names = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4], sys.argv[5:]
manifest = {"stamp": stamp, "commit": commit, "surfaces": names}
try:
    with open(abi_file) as f:
        manifest["abi"] = int(json.load(f)["abi"])
except (OSError, ValueError, KeyError, TypeError):
    pass  # bundles with no web-abi.json: the app checks nothing, as before
fd, tmp = tempfile.mkstemp(dir=overlay, prefix=".manifest.")
with os.fdopen(fd, "w") as f:
    json.dump(manifest, f)
    f.write("\n")
os.replace(tmp, os.path.join(overlay, "manifest.json"))
PY
  # Keep the two newest generations (a page that started loading the previous one finishes) and any
  # a surface still points at (an install of only some surfaces leaves the others where they were).
  local live=" "
  for name in agent-pane pages webviews-app; do
    target="$(readlink "$overlay/$name" 2>/dev/null || true)"
    [[ -n "$target" ]] && live+="${target%%/*} "
  done
  ls -1d "$overlay"/.gen-* 2>/dev/null | sort -r | tail -n +3 | while read -r old; do
    [[ "$live" == *" ${old##*/} "* ]] || rm -rf "$old"
  done
  set_key overlay "$(json_string "$overlay")" enabled true
  echo "installed ${installed[*]} ($source_commit) into $overlay"
}

# The file in an output root that names the commit it was built from (`build` writes it).
SOURCE_FILE=".web-overlay-source"

# An output root of build-web-bundles.sh --out-root; $2 is the commit it was built from, else its
# $SOURCE_FILE, else unknown. Never this checkout's HEAD: the root may come from another tree.
install_from() {
  local commit="${2:-}"
  [[ -n "$commit" ]] || commit="$(head -n 1 "$1/$SOURCE_FILE" 2>/dev/null || true)"
  install_dirs "$1/$PANE" "$1/$PAGES" "$1/$APP" "${commit:-unknown}"
}

# This checkout's HEAD, with -dirty when the tree it builds from has changes.
checkout_commit() {
  local head
  head="$(git -C "$ROOT" rev-parse HEAD)"
  if [[ -n "$(git -C "$ROOT" status --porcelain --untracked-files=no 2>/dev/null)" ]]; then head+="-dirty"; fi
  echo "$head"
}

# A built cmux .app: its module bundles and its viewer folder hold the same files. $2 is the
# commit it was built from when known (DEV builds carry no CMUXCommit).
install_app() {
  local res="$1/Contents/Resources" commit="${2:-}"
  [[ -n "$commit" || -f "$1/Contents/Info.plist" ]] || commit=unknown
  [[ -n "$commit" ]] || commit="$(python3 -I -c '
import plistlib, sys
try:
    with open(sys.argv[1], "rb") as f:
        val = plistlib.load(f).get("CMUXCommit")
    print(val if val else "unknown")
except Exception:
    print("unknown")
' "$1/Contents/Info.plist" 2>/dev/null || echo unknown)"
  install_dirs "$res/CmuxNext_CmuxNextAgentPane.bundle/Contents/Resources/agent-pane" \
    "$res/CmuxNext_CmuxNextPages.bundle/Contents/Resources/pages" "$res/markdown-viewer/webviews-app" "$commit"
}

# Whether a server on 127.0.0.1:$1 serves the agent pane, retrying for up to $2 seconds (a server
# that is starting).
answers() {
  curl -fsS -o /dev/null --max-time 3 --retry "${2:-0}" --retry-delay 1 --retry-connrefused --retry-all-errors \
    "http://127.0.0.1:$1/agent-pane/index.html" 2>/dev/null
}

# The pid in state file $1 (dev-server, tunnel) while that process still runs the program it
# started (bun, ssh), else empty: a pid file that outlived a reboot never names another process.
live_pid() {
  local file="$state/$1.pid" program pid
  case "$1" in dev-server) program=bun ;; tunnel) program=ssh ;; *) return 0 ;; esac
  [[ -f "$file" ]] || return 0
  pid="$(cat "$file")"
  [[ "$pid" =~ ^[0-9]+$ ]] && [[ "$(basename "$(ps -o comm= -p "$pid" 2>/dev/null)")" == "$program" ]] && echo "$pid"
  return 0
}

# Whether the server listening on 127.0.0.1:$1 is the dev server this script started (a process of
# its group), not another program's that answers the same paths.
ours_listens() {
  local leader pid
  leader="$(live_pid dev-server)"
  [[ -n "$leader" ]] || return 1
  for pid in $(lsof -nP -t -iTCP:"$1" -sTCP:LISTEN 2>/dev/null); do
    [[ "$(ps -o pgid= -p "$pid" 2>/dev/null | tr -d ' ')" == "$leader" ]] && return 0
  done
  return 1
}

# Stops what `server` started (the local dev server, the slot tunnel).
stop_started() {
  local name pid
  for name in dev-server tunnel; do
    pid="$(live_pid "$name")"
    if [[ -n "$pid" ]]; then
      # The dev server leads its own process group (bun and its children); the tunnel is one ssh.
      if [[ "$name" == dev-server ]]; then kill -- "-$pid" 2>/dev/null || true; else kill "$pid" 2>/dev/null || true; fi
    fi
    rm -f "$state/$name.pid"
  done
  # dev-server.token stays until the next pick: it says whether web-dev.json still names the server
  # stopped here (forget_stopped).
  rm -f "$state/dev-server.tree" "$state/follow.pr"
}

# The pick `server` wrote last (its server URL and token, one per line), when web-dev.json still
# names it; nothing otherwise. Read before a start stops that server, so the start's cleanup knows
# which pick it may clear.
our_pick() {
  python3 - "$web_dev" "$(cat "$state/dev-server.token" 2>/dev/null)" <<'PY'
import json, sys
try:
    data = json.load(open(sys.argv[1]))
except (OSError, ValueError):
    sys.exit(0)
if isinstance(data, dict) and sys.argv[2] and data.get("token") == sys.argv[2] and data.get("server"):
    print(data["server"]); print(sys.argv[2])
PY
}

# Clears web-dev.json's server while it still names exactly server $1 with token $2 (a pick read by
# `our_pick` before its server was stopped), and says why ($3) in dev-server.exit for `cmux live
# status`. A pick made since (another start, `server URL`) has another token and is kept.
forget_stopped() {
  [[ -n "$1" && -n "$2" ]] || return 0
  set_key --if-ours "$1" "$2" server null >/dev/null 2>&1 || return 0
  echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) $3" >"$state/dev-server.exit"
}

# A field of web-dev.json's "slot" (host or port), empty when unset.
slot_field() {
  python3 - "$web_dev" "$1" <<'PY'
import json, sys
try:
    slot = json.load(open(sys.argv[1])).get("slot") or {}
except (OSError, ValueError, AttributeError):
    slot = {}
value = slot.get(sys.argv[2]) if isinstance(slot, dict) else None
print("" if value is None else value)
PY
}

# Runs checkout $1's webviews dev server on port $2, detached. Reuses a server on that port that
# this script started from the same checkout, or one it did not start at all.
start_local() {
  local tree="$1" port="$2" ours
  [[ -f "$tree/webviews/package.json" ]] || { echo "no webviews/ in $tree" >&2; exit 1; }
  ours="$(live_pid dev-server)"
  if answers "$port"; then
    if [[ -z "$ours" ]]; then
      echo "a dev server already answers on 127.0.0.1:$port; using it"
      return
    elif [[ "$(cat "$state/dev-server.tree" 2>/dev/null)" == "$tree:$port" ]]; then
      echo "dev server: http://127.0.0.1:$port/ from $tree (already running)"
      reused=1
      return
    fi
  fi
  # One dev server at a time: a new port or checkout replaces the one started before (and frees
  # the port when it is the same one). Until the new one answers, any way this start ends (a failed
  # install, a server that dies) clears the stopped server's pick, so the app does not keep asking it.
  local stopped
  stopped="$(our_pick)"
  stop_started
  trap "forget_stopped $(printf '%q %q' "$(sed -n 1p < <(printf '%s\n' "$stopped"))" "$(sed -n 2p < <(printf '%s\n' "$stopped"))") $(printf '%q' "it did not start on port $port")" EXIT
  answers "$port" && for _ in 1 2 3 4 5; do sleep 1; answers "$port" || break; done
  mkdir -p "$state"
  [[ -d "$tree/webviews/node_modules" ]] || (cd "$tree/webviews" && bun install --frozen-lockfile >/dev/null)
  # The generated string tables are gitignored; the dev server imports them. A failure says its own
  # words: silenced, set -e ended this script with no output at all (hot-verify's empty
  # "web-overlay.sh server --local:", 2026-11-22).
  local said
  if ! said="$(cd "$tree/webviews" && bun scripts/pages/gen-strings.mjs --best-effort 2>&1)"; then
    echo "webviews/scripts/pages/gen-strings.mjs failed in $tree: $(tail -n 20 < <(printf '%s\n' "$said"))" >&2; exit 1
  fi
  # Each module's React Compiler output, kept across starts (webviews/reactCompiler.mjs keys it by
  # the file's text, path and bun.lock), so a second start serves the agent pane in seconds, not
  # half a minute. About 50 MB per tree; entries older than 14 days go at each start.
  local transforms="${CMUX_VITE_TRANSFORM_CACHE:-${CI_SHARED_CACHE_DIR:+$CI_SHARED_CACHE_DIR/webviews-transform-cache}}"
  : "${transforms:=$state/transforms}"
  [[ -d "$transforms" ]] && find "$transforms" -type f -mtime +14 -delete 2>/dev/null
  rm -f "$state/dev-server.exit"
  # Its own process group (set -m), so `server off` stops bun and its children together, and the
  # exit watch with them. Every descriptor goes to the log, so the caller's pipe closes when this
  # script exits.
  ( set -m
    ( cd "$tree/webviews"
      self="$(exec sh -c 'echo $PPID')"
      watch_exit "$self" "$port" &
      # Default to native Oxc JSX + Fast Refresh without the Babel React Compiler in live HMR dev
      # (100-1500x faster per-save transforms on large chat files). Callers testing memoization can
      # still set CMUX_REACT_COMPILER=oxc or babel.
      CMUX_WEBVIEWS_DEV_PORT="$port" \
        CMUX_NEXT_CONFIG_FILE="$config_file" \
        CMUX_REACT_COMPILER="${CMUX_REACT_COMPILER:-off}" \
        CMUX_VITE_TRANSFORM_CACHE="$transforms" \
        exec nohup bun run dev
    ) </dev/null >"$state/dev-server.log" 2>&1 &
    echo $! >"$state/dev-server.pid" )
  echo "$tree:$port" >"$state/dev-server.tree"
  # A server that another process holds the port for answers too; only ours, still running, counts.
  if ! answers "$port" 60 || ! ours_listens "$port"; then
    # Its own last words, not only where they are: `cmux app try .` shows this line alone. The line bun
    # printed just before its first `error: script "..." exited` is what the failing script said, and goes
    # first: a generator's reason need not say "error" (hot-verify's look of cmux#79690, 2026-12-10, showed
    # only bun's two exit lines; the log went with the look's side copy, so the cause, a web tree without
    # cmux-tui/crates/cmux-github-refs, was nowhere).
    local reason
    reason="$(awk '/^error: script "/ { if (last != "") print last; exit } NF { last = $0 }' "$state/dev-server.log" 2>/dev/null)"
    echo "the dev server did not start: ${reason:+$reason | }$(grep -E 'Error|error' "$state/dev-server.log" 2>/dev/null | head -n 3 | tr '\n' ' ')(log: $state/dev-server.log)" >&2
    # A server still starting when the wait ran out says no error at all (a toolchain download, a slow codegen):
    # its last lines say what it was doing (perf cron hot-swap step e46a7fc1, 2026-12-13: the bare line above,
    # and the log went with the step's scratch).
    echo "its last lines:" >&2
    tail -n 15 "$state/dev-server.log" 2>/dev/null | sed 's/^/  /' >&2
    exit 1
  fi
  # Warm the agent chat entry first so the app points at a hot server in seconds; warm Settings and
  # the Monaco editor in the background right after so they never block chat iteration startup.
  local warmed
  if warmed="$(cd "$tree/webviews" && bun scripts/warm-dev-server.ts "http://127.0.0.1:$port" --timeout-s "${CMUX_WEB_DEV_WARM_TIMEOUT_S:-240}" /src/agent-session/acpmux/dev.tsx 2>&1)"; then
    echo "$warmed"
  else
    echo "warning: $warmed; pointing the app at it anyway" >&2
  fi
  ( cd "$tree/webviews" && nohup bun scripts/warm-dev-server.ts "http://127.0.0.1:$port" --timeout-s "${CMUX_WEB_DEV_WARM_TIMEOUT_S:-240}" /src/pages/settings/main.tsx /src/pages/editor/main.tsx >/dev/null 2>&1 & )
  trap - EXIT
  echo "dev server: http://127.0.0.1:$port/ from $tree (log: $state/dev-server.log)"
}

# abi_preflight for a server on 127.0.0.1:$1 that this script started from a checkout (its tree is
# known); another program's server, or a slot's, serves a tree this Mac cannot read.
served_tree_preflight() {
  local recorded
  recorded="$(cat "$state/dev-server.tree" 2>/dev/null || true)"
  [[ -n "$recorded" && "${recorded##*:}" == "$1" && -n "$(live_pid dev-server)" ]] || return 0
  abi_preflight "${recorded%:*}/$TREE_ABI" "the dev server's tree ${recorded%:*}"
}

# Waits beside the dev server (pid $1, port $2), in its process group: `stop_started` ends both.
# When the server exits on its own (a crash, a kill of bun alone), the app goes back to its shipped
# web UI at once (web-dev.json loses `server`, and the app reloads every page), and
# `$state/dev-server.exit` says when and why for `cmux live status`. Ends when the server does.
watch_exit() {
  local pid="$1" port="$2"
  trap '' HUP
  while kill -0 "$pid" 2>/dev/null; do sleep 2; done
  # A server this script started since (another port or checkout) is not this one's to clear.
  [[ "$(cat "$state/dev-server.pid" 2>/dev/null)" == "$pid" ]] || return 0
  rm -f "$state/dev-server.pid"
  # Nor is a server picked since (`server URL`, a slot): only web-dev.json still naming this one, with
  # the token `point_at` wrote for it, is cleared, checked and cleared in one locked write.
  set_key --if-ours "http://127.0.0.1:$port/" "$(cat "$state/dev-server.token" 2>/dev/null)" server null >/dev/null 2>&1 || return 0
  echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) it served port $port" >"$state/dev-server.exit"
}

# A fresh token for web-dev.json on every `server`: the app sends each request a random nonce and
# loads only answers proving HMAC-SHA256(token, nonce) (webviews/dev-server/plugins.ts reads the token
# from the same 0600 file, per request), so a process that takes the port of a stopped server serves
# the app nothing. $1, when long enough, is used instead (a slot's server's token).
ensure_token() {
  local token="${1:-}"
  [[ ${#token} -ge 32 ]] || token="$(python3 -c 'import secrets; print(secrets.token_hex(24))')"
  echo "$token"
}

# Points the app at a server on port $1; $2 is the token its answers carry (default: ours).
# The token is kept in the state folder too, so a dev server's exit watch clears only its own pick.
# A server start_local found already running (`reused`) that web-dev.json already names keeps its
# token, so pointing at it again writes nothing and no page reloads.
point_at() {
  local token="${2:-}" pick
  if [[ -z "$token" && -n "${reused:-}" ]]; then
    pick="$(our_pick)"
    [[ "$(sed -n 1p < <(printf '%s\n' "$pick"))" == "http://127.0.0.1:$1/" ]] && token="$(sed -n 2p < <(printf '%s\n' "$pick"))"
  fi
  token="$(ensure_token "$token")"
  mkdir -p "$state"
  (umask 077 && echo "$token" >"$state/dev-server.token")
  set_key server "$(json_string "http://127.0.0.1:$1/")" token "$(json_string "$token")" apps "$(server_apps)" enabled true
}

# The bundle ids whose app follows `server` (a JSON list for web-dev.json's `apps`). The shared
# ~/.config/cmux-next/web-dev.json is read by every installed build, so there an app follows the server
# only when `apps` names it (WebDevOverride.serverIsFor): on a Mac many lanes share, any lane's dev server
# pointed every installed NIGHTLY at that lane's code (2026-12-10). A DEV build's or a side copy's
# own file is followed whatever `apps` says. In order:
#   CMUX_WEB_DEV_APPS        comma-separated bundle ids, `none` for no app;
#   an agent session         (CMUX_AGENT_SESSION) none: an agent verifies in its own copy (`cmux app try .`)
#                            or names the app it means with CMUX_WEB_DEV_APPS;
#   CMUX_BUNDLE_ID           the app whose terminal runs this (`cmux live start` in your NIGHTLY);
#   else                     the installed apps (target_apps).
server_apps() {
  local ids=() id app
  if [[ -n "${CMUX_WEB_DEV_APPS:-}" ]]; then
    [[ "$CMUX_WEB_DEV_APPS" == none ]] || IFS=',' read -r -a ids < <(printf '%s\n' "$CMUX_WEB_DEV_APPS")
  elif [[ -n "${CMUX_AGENT_SESSION:-}" ]]; then
    [[ "$web_dev" != "$HOME/.config/cmux-next/web-dev.json" ]] || echo "web-overlay.sh: an agent session's server is followed by no installed app (set CMUX_WEB_DEV_APPS=<bundle id> to name one, or use \`cmux app try .\`)" >&2
  elif [[ -n "${CMUX_BUNDLE_ID:-}" ]]; then
    ids=("$CMUX_BUNDLE_ID")
  else
    local apps=()
    while IFS= read -r app; do
      [[ -f "$app/Contents/Info.plist" ]] && apps+=("$app/Contents/Info.plist")
    done < <(target_apps)
    python3 -I -c '
import json, plistlib, sys
out = []
for p in sys.argv[1:]:
    try:
        with open(p, "rb") as f:
            bid = plistlib.load(f).get("CFBundleIdentifier")
        if isinstance(bid, str) and bid.strip():
            out.append(bid.strip())
    except Exception:
        pass
print(json.dumps(out))
' ${apps[@]+"${apps[@]}"}
    return 0
  fi
  python3 -I -c 'import json,sys; print(json.dumps([i.strip() for i in sys.argv[1:] if i.strip()]))' ${ids[@]+"${ids[@]}"}
}

# The first lines of `status`: what the app loads its web UI from right now, and why, in the order
# the app decides (WebDevOverride.swift): the cmux Live setting ($1, `cmux settings get`'s answer),
# then web-dev.json, then whether its server answers with the proof of its token (a server that
# does not answer, or answers without the proof, is skipped for the overlay, else the shipped UI).
# $2 is the pid of the dev server `cmux live start` runs, empty when none runs.
explain() {
  python3 - "$1" "$2" "$web_dev" "$state" <<'PY'
import hashlib, hmac, json, os, re, secrets, sys, urllib.error, urllib.parse, urllib.request

setting_raw, pid, web_dev, state = sys.argv[1:5]
SHIPPED = "the web UI it shipped with"

def setting(raw):
    raw = raw.strip()
    try:
        value = json.loads(raw)
    except ValueError:
        # Human output: the value is its last word.
        value = raw.split()[-1].strip(".,'\"").lower() if raw else raw
    if isinstance(value, dict):
        value = value.get("value")
    if value in (True, "true"):
        return True
    if value in (False, "false"):
        return False
    return None

def read(path):
    try:
        with open(path) as handle:
            return handle.read().strip()
    except OSError:
        return None

def say(source, why=()):
    print(f"cmux loads its web UI from {source}.")
    for line in why:
        print(f"  {line}")

on = setting(setting_raw)
switch = {True: "on", False: "off", None: "unknown (`cmux settings get updates.liveWebReload` did not answer)"}[on]
print(f"cmux Live (Settings > General, updates.liveWebReload): {switch}")
if on is False:
    say(SHIPPED, ["Why: cmux Live is off, so the app ignores web-dev.json.",
                  "Turn it on in Settings > General, or: cmux settings set updates.liveWebReload true"])
    sys.exit(0)

raw = read(web_dev)
if raw is None:
    say(SHIPPED, [f"Why: there is no {web_dev}. `cmux live start` writes it."])
    sys.exit(0)
try:
    config = json.loads(raw)
except ValueError:
    config = None
if not isinstance(config, dict):
    say(SHIPPED, [f"Why: {web_dev} is not a JSON object."])
    sys.exit(0)
if config.get("enabled", True) is False:
    say(SHIPPED, [f'Why: {web_dev} says "enabled": false. `cmux live start` turns it back on.'])
    sys.exit(0)

def overlay_or_shipped(why):
    overlay = config.get("overlay")
    if not (isinstance(overlay, str) and overlay):
        say(SHIPPED, why)
        return
    folder = os.path.expanduser(overlay)
    if not os.path.isabs(folder) or not os.path.isfile(os.path.join(folder, "agent-pane", "index.html")):
        # WebDevOverride.overlayRoot: a page comes from the overlay only when its files are there.
        why.append(f"The overlay web-dev.json names, {folder}, has no agent-pane/index.html, so the app does not use it.")
        say(SHIPPED, why)
        return
    try:
        manifest = json.load(open(os.path.join(folder, "manifest.json")))
    except (OSError, ValueError):
        manifest = {}
    manifest = manifest if isinstance(manifest, dict) else {}
    commit = manifest.get("commit") or "unknown"
    why.append("So the app uses the overlay web-dev.json names, where it has the files.")
    if isinstance(manifest.get("abi"), int):
        # WebDevOverride.abiRefusal: the app refuses an overlay built for another web ABI.
        why.append(f"It needs web ABI {manifest['abi']}; an app with another ABI shows {SHIPPED} instead.")
    say(f"the overlay at {folder} (commit {commit})", why)

def loopback(raw):
    """PageDevServer.loopbackURL: http to 127.0.0.1 or localhost with a port, no user; else None."""
    try:
        parts = urllib.parse.urlsplit(raw.strip())
        port = parts.port
    except ValueError:
        return None
    host = (parts.hostname or "").lower()
    if parts.scheme.lower() != "http" or host not in ("127.0.0.1", "localhost") or port is None:
        return None
    if parts.username is not None or parts.password is not None:
        return None
    return f"http://{host}:{port}" + (parts.path or "/")

class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *args, **kwargs):
        return None

def last_stop():
    """Why the last server this script started is gone, from the exit watch's note."""
    stopped = read(os.path.join(state, "dev-server.exit")) if not pid else None
    if not stopped:
        return []
    when, _, reason = stopped.strip().partition(" ")
    return [f"It stopped on its own at {when}" + (f": {reason}" if reason else "") + ".",
            f"Its log: {os.path.join(state, 'dev-server.log')}"]

server = config.get("server")
if not isinstance(server, str) or not server:
    overlay_or_shipped([f"Why: {web_dev} names no dev server.", *last_stop(),
                        "`cmux live start` runs one."])
    sys.exit(0)
root = loopback(server)
if root is None:
    overlay_or_shipped([f"Why: {web_dev} names {server}, which is not http on 127.0.0.1 or localhost with a port,",
                        "so the app does not use it. `cmux live start` writes a local one."])
    sys.exit(0)
token = config.get("token")
# WebDevOverride.validToken: 32 or more of A-Z, a-z, 0-9, - and _.
if not isinstance(token, str) or not re.fullmatch(r"[A-Za-z0-9_-]{32,}", token):
    overlay_or_shipped([f"Why: {web_dev} names {server} but no valid token, so the app does not trust it.",
                        "`cmux live start` writes a fresh one."])
    sys.exit(0)

# WebDevOverride.serverIsFor: in the shared file a server is followed only by the apps `apps` names.
apps = config.get("apps")
if os.path.realpath(os.path.dirname(web_dev)) == os.path.realpath(os.path.expanduser("~/.config/cmux-next")):
    named = apps if isinstance(apps, list) else []
    print("followed by: " + (", ".join(map(str, named)) if named else
          "no installed app (`apps` names none; CMUX_WEB_DEV_APPS=<bundle id> cmux live start names one)"))

root = root if root.endswith("/") else root + "/"
tree = read(os.path.join(state, "dev-server.tree"))
checkout = None
if pid and tree and ":" in tree:
    path, _, port = tree.rpartition(":")
    if root.rstrip("/").endswith(":" + port):
        checkout = path

nonce = secrets.token_hex(16)
request = urllib.request.Request(root + "agent-pane/index.html", headers={"X-Cmux-Dev-Nonce": nonce})
try:
    # Never follows a redirect: the app asks only the server web-dev.json names.
    with urllib.request.build_opener(NoRedirect).open(request, timeout=3) as response:
        proof = response.headers.get("X-Cmux-Dev-Proof")
    answered = True
except urllib.error.HTTPError as error:
    # An error status or a refused redirect is still an answer; the proof decides whose.
    answered, proof = True, error.headers.get("X-Cmux-Dev-Proof")
except Exception:
    answered, proof = False, None

if not answered:
    why = [f"Why: the dev server web-dev.json names, {root}, does not answer.", *last_stop(),
           "`cmux live start` starts it again."]
    overlay_or_shipped(why)
    sys.exit(0)

want = hmac.new(token.encode(), nonce.encode(), hashlib.sha256).hexdigest()
if not proof or not hmac.compare_digest(proof.strip().lower(), want):
    overlay_or_shipped([
        f"Why: something answers on {root}, but not with the token in web-dev.json"
        + (" (it sent no proof)." if not proof else "."),
        "Another checkout's dev server or another program holds the port. `cmux live start` replaces it.",
    ])
    sys.exit(0)

source = f"the dev server at {root}" + (f", from the checkout {checkout}" if checkout else "")
why = ["Why: cmux Live is on, web-dev.json names this server, and it answers with its token."]
if not checkout:
    why.append("`cmux live start` did not start it here, so its checkout is unknown.")
say(source, why)
PY
}

# Bounded outside calls for `status`. It hung 5 minutes on a fleet Mac in `cmux settings get`: the
# `cmux` on PATH was a Classic app's CLI that never got past exec (stuck at _dyld_start in the
# launch check of a quarantined app), and a `timeout` around this script left that child running.
#
# $1 and every process under it, its own children found by parent (pgrep -P), never by name.
# SIGKILL: these are this script's own children. $1 stops first, so it starts no new child.
stop_tree() {
  local kids kid
  kids="$(pgrep -P "$1" 2>/dev/null || true)"
  kill -9 "$1" 2>/dev/null || true
  for kid in $kids; do stop_tree "$kid"; done
}

# Runs the command after $1 (seconds) and $2 (what it waits on) and prints its stdout. Past the
# bound it stops the command's process tree, says on stderr what it waited on and how that
# process stood, and returns 124.
bounded() {
  local secs="$1" what="$2" out pid end rc=0 stood
  shift 2
  out="$(mktemp "${TMPDIR:-/tmp}/web-overlay-call.XXXXXX")"
  "$@" >"$out" 2>/dev/null </dev/null &
  pid=$!
  end=$((SECONDS + secs))
  while kill -0 "$pid" 2>/dev/null; do
    if ((SECONDS >= end)); then
      stood="$(ps -o stat=,etime=,command= -p "$pid" 2>/dev/null | cut -c1-160 || true)"
      echo "web-overlay.sh: gave up after ${secs}s waiting on $what (pid $pid: ${stood:-gone})" >&2
      stop_tree "$pid"
      wait "$pid" 2>/dev/null || true
      rm -f "$out"
      return 124
    fi
    sleep 0.1
  done
  wait "$pid" || rc=$?
  cat "$out"
  rm -f "$out"
  return "$rc"
}

# The CLI that answers for the app `status` describes: the first installed target app's own, else
# the `cmux` on PATH. A Classic app's CLI there knows no NEXT setting (and was the one that hung).
setting_cli() {
  local app
  while IFS= read -r app; do
    [[ -x "$app/Contents/Resources/bin/cmux" ]] && { echo "$app/Contents/Resources/bin/cmux"; return 0; }
  done < <(target_apps)
  command -v cmux 2>/dev/null || true
}

cmd="${1:-}"; [[ -n "$cmd" ]] || usage 1; shift
case "$cmd" in
  server)
    mode="${1:-}"; [[ -n "$mode" ]] || usage 1; shift
    case "$mode" in
      off)
        stop_started
        set_key server null
        rm -f "$state/dev-server.token"
        ;;
      --local)
        tree="$ROOT" port="$(slot_field port)"; port="${port:-$DEFAULT_PORT}"
        while [[ $# -gt 0 ]]; do
          case "$1" in
            --worktree) tree="$(cd "$2" && pwd)"; shift 2 ;;
            --port) port="$2"; shift 2 ;;
            *) usage 1 ;;
          esac
        done
        abi_preflight "$tree/$TREE_ABI" "the dev server's tree $tree"
        start_local "$tree" "$port"
        point_at "$port"
        ;;
      --slot)
        host="$(slot_field host)" port="$(slot_field port)"; port="${port:-$DEFAULT_PORT}"
        if [[ -z "$host" ]]; then
          echo "no slot in $web_dev (\"slot\": {\"host\": \"<ssh host>\", \"port\": N}); using a local dev server" >&2
        elif answers "$port"; then
          echo "127.0.0.1:$port already answers; using it"
          served_tree_preflight "$port"
          point_at "$port"; exit 0
        else
          # The same port on both ends: the Vite client opens its HMR socket on the server's port.
          stop_started
          mkdir -p "$state"
          ssh -N -o BatchMode=yes -o ExitOnForwardFailure=yes -o ConnectTimeout=10 -L "$port:127.0.0.1:$port" "$host" </dev/null >"$state/tunnel.log" 2>&1 &
          echo $! >"$state/tunnel.pid"
          if answers "$port" 15; then
            echo "slot: $host:$port through a tunnel"
            # The slot's server sends the token of web-dev.json on its own machine.
            remote_token="$(ssh -o BatchMode=yes -o ConnectTimeout=10 "$host" python3 - <<'PY' 2>/dev/null || true
import json, os
# The NEXT folder since #53567 first, then the one a host from before it still writes.
token = ""
for folder in ("cmux-next", "cmux"):
    try:
        token = json.load(open(os.path.join(os.path.expanduser("~"), ".config", folder, "web-dev.json"))).get("token") or ""
    except Exception:
        continue
    if token:
        break
print(token)
PY
)"
            if [[ ${#remote_token} -lt 32 ]]; then
              echo "warning: $host has no token in its web-dev.json (~/.config/cmux-next, or the Classic config folder before #53567); start its server with CMUX_WEB_DEV_TOKEN set to the \"token\" in $web_dev, or the app keeps the bundled pages" >&2
            fi
            point_at "$port" "$remote_token"; exit 0
          fi
          kill "$(cat "$state/tunnel.pid")" 2>/dev/null || true; rm -f "$state/tunnel.pid"
          echo "the slot on $host:$port does not answer; using a local dev server" >&2
        fi
        abi_preflight "$ROOT/$TREE_ABI" "the dev server's tree $ROOT"
        start_local "$ROOT" "$port"
        point_at "$port"
        ;;
      *)
        url="$mode"
        [[ "$url" =~ ^http://(127\.0\.0\.1|localhost):[0-9]+(/.*)?$ ]] || {
          echo "the server must be http://127.0.0.1:PORT/" >&2; exit 1; }
        port="$(sed -E 's#^http://[^:]+:([0-9]+).*#\1#' < <(printf '%s\n' "$url"))"
        served_tree_preflight "$port"
        if ! curl -fsS -o /dev/null --max-time 5 "${url%/}/agent-pane/index.html"; then
          echo "warning: ${url%/}/agent-pane/index.html does not answer yet; the app uses the bundled pages until it does" >&2
        fi
        set_key server "$(json_string "$url")" token "$(json_string "$(ensure_token)")" enabled true
        echo "a webviews dev server on this Mac sends this token itself; any other server needs CMUX_WEB_DEV_TOKEN set to the \"token\" in $web_dev"
        ;;
    esac
    ;;
  follow)
    # A reviewer runs exactly the head under review: the PR's head ref comes from git (no GitHub
    # API), into one checkout of this repo that the script keeps; the dev server serves it, so a
    # later push is a checkout of the files that changed and Vite hot-reloads them.
    pr="${1:-}"; [[ "$pr" =~ ^[0-9]+$ ]] || usage 1; shift
    port="$(slot_field port)"; port="${port:-$DEFAULT_PORT}" fork=""
    while [[ $# -gt 0 ]]; do
      case "$1" in
        --port) port="$2"; shift 2 ;;
        --fork) fork=1; shift ;;
        *) usage 1 ;;
      esac
    done
    remote=origin tree="$state/follow" repo="$ROOT"
    # Fetch into the repo that owns the checkout, which another clone may have made.
    [[ -e "$tree/.git" ]] && repo="$tree"
    git -C "$repo" fetch --no-recurse-submodules -q "$remote" "refs/pull/$pr/head"
    head="$(git -C "$repo" rev-parse FETCH_HEAD)"
    # The dev server runs the head's own code (its Vite config and dev-server plugins) on this Mac.
    # A branch of the repo needs push access; a fork's head is anyone's code, so it needs --fork
    # after reading it.
    if [[ -z "$fork" ]] && ! git -C "$repo" ls-remote --heads "$remote" | awk -v head="$head" '$1 == head { n++ } END { exit !n }'; then
      echo "#$pr's head $head is not on a branch of $remote (a fork?): its dev server would run its code here." >&2
      echo "Read its webviews/ changes, then run \`web-overlay.sh follow $pr --fork\`." >&2
      exit 1
    fi
    if [[ -e "$tree/.git" ]]; then
      # Only this script writes here; a stray edit would block the move, so the head always wins.
      git -C "$tree" checkout -q --force --detach "$head"
    else
      mkdir -p "$state"
      git -C "$ROOT" worktree prune --expire now  # a deleted checkout stays registered until pruned
      git -C "$ROOT" worktree add -q --detach "$tree" "$head"
    fi
    # The files on disk are this head now, so status names it even if a step below fails.
    echo "$pr $head" >"$state/follow.pr"
    abi_preflight "$tree/$TREE_ABI" "#$pr's head $head"
    # Another program's server on the port would serve its own files, not this head.
    if answers "$port" && ! ours_listens "$port"; then
      echo "127.0.0.1:$port answers, but not from a server this script started; stop it or use --port N" >&2
      exit 1
    fi
    # A push that changes the lockfile needs its packages (a no-op when they are current).
    [[ -d "$tree/webviews/node_modules" ]] && (cd "$tree/webviews" && bun install --frozen-lockfile >/dev/null)
    start_local "$tree" "$port"
    echo "$pr $head" >"$state/follow.pr"  # start_local clears it when it replaces another server
    point_at "$port"
    echo "following #$pr at $head; run \`web-overlay.sh follow $pr\` again after a push"
    ;;
  install)
    [[ -n "${1:-}" ]] || usage 1
    dir="$1"; shift
    commit=""
    if [[ "${1:-}" == "--commit" ]]; then
      [[ -n "${2:-}" ]] || usage 1
      commit="$2"
    elif [[ -n "${1:-}" ]]; then usage 1; fi
    install_from "$(cd "$dir" && pwd)" "$commit"
    ;;
  install-app)
    [[ -d "${1:-}" ]] || usage 1
    install_app "$(cd "$1" && pwd)"
    ;;
  build)
    abi_preflight "$ROOT/$TREE_ABI" "this checkout ($ROOT)"
    out="$(mktemp -d "${TMPDIR:-/tmp}/web-overlay-build.XXXXXX")"
    trap 'rm -rf "$out"' EXIT
    "$ROOT/scripts/cmux-next/build-web-bundles.sh" --force --out-root "$out"
    checkout_commit > "$out/$SOURCE_FILE"
    install_from "$out"
    ;;
  fleet)
    # The fleet builds the app (cmux-ci; the Linux pool for cmux-next) and the overlay takes its web
    # bundles: nothing builds on this Mac, and the job is also a dev build of the whole app.
    # The tag names the build (cmux DEV <tag>.app); a build of a pushed ref needs a workspace, and
    # a later build with the same tag and workspace supersedes a queued one.
    ref="" tag="web-overlay" workspace="web-overlay:$(id -un)" working_tree="" args=()
    while [[ $# -gt 0 ]]; do
      case "$1" in
        --ref) ref="$2"; shift 2 ;;
        --working-tree) working_tree=1; shift ;;
        --tag) tag="$2"; shift 2 ;;
        --workspace) workspace="$2"; shift 2 ;;
        --submitter) args+=("$1" "$2"); shift 2 ;;
        *) usage 1 ;;
      esac
    done
    # The overlay takes only web bundles, so the build needs no cmux backend: a remote backend
    # would also require this checkout's HEAD to be the built ref.
    args+=(--tag "$tag" --backend-mode local)
    ci="${CMUX_CI:-$HOME/.local/bin/cmux-ci}"
    [[ -x "$ci" ]] || { echo "no cmux-ci client at $ci (CMUX_CI names another)" >&2; exit 1; }
    out="$(mktemp -d "${TMPDIR:-/tmp}/web-overlay-fleet.XXXXXX")"
    trap 'rm -rf "$out"' EXIT
    if [[ -n "$working_tree" ]]; then
      args+=(--working-tree)
      abi_preflight "$ROOT/$TREE_ABI" "this checkout ($ROOT)"
    else
      ref="${ref:-$(git -C "$ROOT" rev-parse HEAD)}"
      args+=(--ref "$ref" --workspace "$workspace")
      # Before a build: install_app checks the built bundles again.
      git -C "$ROOT" show "$ref:$TREE_ABI" >"$out/ref-web-abi.json" 2>/dev/null || true
      abi_preflight "$out/ref-web-abi.json" "$ref"
    fi
    job_json="$(cd "$ROOT" && "$ci" build cmux --builder linux "${args[@]}")"
    job="$(python3 -c 'import json,sys; print(json.load(sys.stdin)["id"])' < <(printf '%s\n' "$job_json"))"
    echo "fleet job $job" >&2
    "$ci" wait "$job" >&2 || { echo "job $job is not done; \`cmux-ci wait $job\` resumes, then \`web-overlay.sh install-app\`" >&2; exit 1; }
    # The per-file bundle, else the zip (artifact --bundle exits 3 when the store has no bundle).
    if "$ci" artifact "$job" "$out/bundle" --bundle >&2; then :
    else
      [[ $? -eq 3 ]] || exit 1
      "$ci" artifact "$job" "$out/app.zip" >&2
      mkdir -p "$out/bundle" && ditto -x -k "$out/app.zip" "$out/bundle"
    fi
    app="$(find "$out/bundle" -maxdepth 2 -name '*.app' -type d | head -1)"
    [[ -n "$app" ]] || { echo "job $job returned no app bundle" >&2; exit 1; }
    install_app "$app" "$ref"
    ;;
  off)
    set_key enabled false
    ;;
  status)
    # First the answer (what the app loads its web UI from, and why), then the details.
    # A hard deadline for all of it (CMUX_WEB_OVERLAY_STATUS_DEADLINE_S): past it, status says the
    # step it was waiting on, stops that step's processes and exits 124; it never hangs a caller.
    deadline="${CMUX_WEB_OVERLAY_STATUS_DEADLINE_S:-30}"
    step_file="$(mktemp "${TMPDIR:-/tmp}/web-overlay-status.XXXXXX")"
    step() { printf '%s\n' "$1" >"$step_file"; }
    step "start"
    main=$$
    trap 'exit 124' USR1
    (
      sleep "$deadline"
      echo "web-overlay.sh status: no answer in ${deadline}s; it was waiting on: $(cat "$step_file" 2>/dev/null)" >&2
      # The stuck step's processes first, then the signal: bash runs the USR1 trap once its
      # foreground child is gone, and that trap's exit stops this watchdog.
      me="$(cat "$step_file.watchdog" 2>/dev/null)"  # this watchdog's pid, which the main shell wrote
      for child in $(pgrep -P "$main" 2>/dev/null); do
        [[ "$child" == "$me" ]] || stop_tree "$child"
      done
      kill -USR1 "$main" 2>/dev/null || true
    ) >/dev/null &
    watchdog=$!
    echo "$watchdog" >"$step_file.watchdog"
    trap 'stop_tree "$watchdog"; rm -f "$step_file" "$step_file.watchdog"' EXIT
    # `cmux live status` reads the setting itself, from the app it was pointed at (--app-socket),
    # and passes it in CMUX_LIVE_WEB_RELOAD; run by hand, this asks the target app's CLI.
    setting="${CMUX_LIVE_WEB_RELOAD:-}"
    if [[ -z "$setting" ]]; then
      setting=unknown
      cli="$(setting_cli)"
      if [[ -n "$cli" ]]; then
        step "\`$cli settings get updates.liveWebReload\`"
        setting="$(bounded "${CMUX_WEB_OVERLAY_SETTING_TIMEOUT_S:-8}" "\`$cli settings get updates.liveWebReload\`" \
          "$cli" settings get updates.liveWebReload || echo unknown)"
      fi
    fi
    step "the dev server's answer (explain)"
    explain "$setting" "$(live_pid dev-server)"
    echo
    for name in dev-server tunnel; do
      pid="$(live_pid "$name")"
      [[ -n "$pid" ]] && echo "running: $name (pid $pid)"
    done
    [[ -n "$(live_pid dev-server)" && -f "$state/follow.pr" ]] && echo "following: #$(cat "$state/follow.pr")"
    echo "web-dev.json: $web_dev"
    cat "$web_dev" 2>/dev/null || echo "(none: the app serves its bundled pages)"
    echo "overlay: $overlay"
    cat "$overlay/manifest.json" 2>/dev/null || echo "(no overlay installed)"
    # The app's bridge check (WebDevOverride.refusal): an overlay for another web ABI is not served.
    # CMUX_WEB_OVERLAY_APP names the app; else the installed NEXT builds.
    while IFS= read -r app; do
      [[ -f "$overlay/manifest.json" && -d "$app" ]] || continue
      step "the web ABI check of $app"
      python3 - "$overlay/manifest.json" "$app" "$APP_ABI" <<'PY'
import json, sys
manifest, app, app_abi = sys.argv[1], sys.argv[2], sys.argv[3]
try:
    want = json.load(open(manifest)).get("abi")
    have = json.load(open(app + "/" + app_abi))["abi"]
except (OSError, ValueError, KeyError):
    sys.exit(0)
if want is not None and want != have:
    print(f"refused by {app}: the overlay needs web ABI {want}, the app has {have} (build it from a tree at the app's ABI)")
elif want is not None:
    print(f"served by {app}: web ABI {have}")
PY
    done < <(target_apps)
    ;;
  -h|--help) usage ;;
  *) echo "unknown command: $cmd" >&2; usage 1 ;;
esac
