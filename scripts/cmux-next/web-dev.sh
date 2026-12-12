#!/usr/bin/env bash
# Run the cmux-next webviews and a private acpmux daemon in a normal browser.
# This script never builds Rust locally. A missing SHA cache is built by cmux-ci
# and downloaded into ~/.cache/cmux-web-dev/acpmux/<sha>/.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
webviews_root="$repo_root/webviews"
sha="$(git -C "$repo_root" rev-parse HEAD)"
home_root="${HOME:?HOME is required}"
# An inherited ACPMUX_* variable (ACPMUX_SOCKET above all) would point the private daemon, and its
# `daemon shutdown --end-agents` on exit, at the caller's daemon.
for name in $(compgen -A export ACPMUX_); do unset "$name"; done
work_dir="$(mktemp -d "${TMPDIR:-/tmp}/cmux-next-web-dev.XXXXXX")"
index_dir="$work_dir/index"
agent_state_dir="$work_dir/agent-state"
markdown_root="$work_dir/markdown-root"
editor_root="$work_dir/editor-root"
mkdir -p "$index_dir" "$agent_state_dir" "$markdown_root" "$editor_root"
# The browser dev host confines repository reads to this checkout. Keep the state inside the
# per-run directory so cleanup removes the slot and the next run cannot reuse a stale cwd.
printf '%s\n' "$repo_root" >"$agent_state_dir/cwd"

# One stable port per surface. They are all loopback-only; the index is separate so its links can
# carry the daemon token in a URL fragment (fragments never reach a server or appear in Vite logs).
base_port="${CMUX_WEB_DEV_BASE_PORT:-4200}"
agent_port="${CMUX_WEB_DEV_AGENT_PORT:-4176}"
preview_port="${CMUX_WEB_DEV_PREVIEW_PORT:-4175}"
settings_port="${CMUX_WEB_DEV_SETTINGS_PORT:-4177}"
gallery_port="${CMUX_WEB_DEV_GALLERY_PORT:-4178}"
pages_port="${CMUX_WEB_DEV_PAGES_PORT:-4190}"
index_port="${CMUX_WEB_DEV_INDEX_PORT:-4199}"
base_origin="http://127.0.0.1:$base_port"
agent_origin="http://127.0.0.1:$agent_port"
preview_origin="http://127.0.0.1:$preview_port"
settings_origin="http://127.0.0.1:$settings_port"
gallery_origin="http://127.0.0.1:$gallery_port"
pages_origin="http://127.0.0.1:$pages_port"
index_origin="http://127.0.0.1:$index_port"
index_token="$(openssl rand -hex 16 2>/dev/null || python3 -c 'import secrets; print(secrets.token_hex(16))')"

server_pids=()
daemon_pid=""
index_pid=""
hmr_pid=""
daemon_home="${CMUX_WEB_DEV_ACPMUX_HOME:-$work_dir/acpmux-home}"
acpmux_bin=""
fleet_seconds="cached"
daemon_seconds="unmeasured"
hmr_seconds="unmeasured"

now_ms() {
  python3 -c 'import time; print(time.time_ns() // 1_000_000)'
}

cleanup() {
  local status=$?
  trap - EXIT INT TERM
  if [[ -n "$daemon_pid" ]] && kill -0 "$daemon_pid" 2>/dev/null; then
    # The daemon owns its socket and agent children; ask it to close those first. This is scoped
    # by ACPMUX_HOME and never searches for or kills another process.
    ACPMUX_HOME="$daemon_home" "$acpmux_bin" daemon shutdown --end-agents >/dev/null 2>&1 || true
    if kill -0 "$daemon_pid" 2>/dev/null; then kill -TERM "$daemon_pid" 2>/dev/null || true; fi
    wait "$daemon_pid" 2>/dev/null || true
  fi
  if [[ -n "$index_pid" ]] && kill -0 "$index_pid" 2>/dev/null; then kill -TERM "$index_pid" 2>/dev/null || true; fi
  if [[ -n "$hmr_pid" ]] && kill -0 "$hmr_pid" 2>/dev/null; then kill -TERM "$hmr_pid" 2>/dev/null || true; fi
  for pid in "${server_pids[@]}"; do
    if kill -0 "$pid" 2>/dev/null; then kill -TERM "$pid" 2>/dev/null || true; fi
  done
  for pid in "${server_pids[@]}"; do wait "$pid" 2>/dev/null || true; done
  [[ -z "$index_pid" ]] || wait "$index_pid" 2>/dev/null || true
  rm -rf "$work_dir"
  exit "$status"
}
trap cleanup EXIT INT TERM

wait_http() {
  local url="$1"
  local deadline=$(( $(date +%s) + 30 ))
  while (( $(date +%s) < deadline )); do
    if curl -fsS --max-time 1 "$url" >/dev/null 2>&1; then return 0; fi
    for pid in "${server_pids[@]}"; do
      if ! kill -0 "$pid" 2>/dev/null; then
        echo "error: a Vite server exited while waiting for $url (logs: $work_dir/*.log)" >&2
        exit 1
      fi
    done
    sleep 0.1
  done
  echo "error: dev server did not answer at $url" >&2
  exit 1
}

start_vite() {
  local name="$1" log="$work_dir/$1.log"
  shift
  echo "starting $name (log: $log)"
  (cd "$webviews_root" && "$@") >"$log" 2>&1 &
  server_pids+=("$!")
}

find_acpmux() {
  local cache="$home_root/.cache/cmux-web-dev/acpmux/$sha/acpmux"
  if [[ -x "$cache" ]]; then
    acpmux_bin="$cache"
    return
  fi
  if [[ -n "${CMUX_NEXT_ACPMUX_BIN:-}" && -x "$CMUX_NEXT_ACPMUX_BIN" ]]; then
    acpmux_bin="$CMUX_NEXT_ACPMUX_BIN"
    echo "warning: using CMUX_NEXT_ACPMUX_BIN; it is not the SHA cache" >&2
    return
  fi

  local ci="${CMUX_CI_BIN:-$home_root/.local/bin/cmux-ci}"
  local artifact_rel=".cmux-web-dev-acpmux-$sha"
  local fleet_log="$work_dir/acpmux-fleet.log"
  local artifact_tmp="$work_dir/acpmux"
  if [[ -x "$ci" ]]; then
    local started job
    started="$(now_ms)"
    echo "no cached acpmux for $sha; requesting a macOS fleet build"
    if (cd "$repo_root" && "$ci" run --class light --script scripts/cmux-next/build-acpmux.sh \
      --ref "$sha" --repo "$(git -C "$repo_root" remote get-url canonical 2>/dev/null || git -C "$repo_root" remote get-url origin)" \
      --arg=--output --arg="$artifact_rel" --artifact "$artifact_rel" \
      --label cmux --label ram48 --timeout 1800) >"$fleet_log" 2>&1; then
      job="$(sed -n 's/.*cmux-ci: step \([0-9a-f][0-9a-f]*\).*/\1/p' "$fleet_log" | tail -1)"
      if [[ "$job" =~ ^[0-9a-f]{24}$ ]] && "$ci" artifact "$job" "$artifact_tmp" >/dev/null 2>&1; then
        mkdir -p "$(dirname "$cache")"
        install -m 755 "$artifact_tmp" "$cache"
        printf 'sha=%s\n' "$sha" >"$cache.ref"
        fleet_seconds="$(( ($(now_ms) - started) / 1000 ))s"
        acpmux_bin="$cache"
        return
      fi
    fi
    echo "warning: fleet acpmux build did not produce an artifact; see $fleet_log" >&2
  else
    echo "warning: cmux-ci is unavailable; using the local acpmux fallback" >&2
  fi
  if [[ -x "$home_root/.local/bin/acpmux" ]]; then
    acpmux_bin="$home_root/.local/bin/acpmux"
    echo "warning: using ~/.local/bin/acpmux; it may not match SHA $sha" >&2
    return
  fi
  echo "error: no SHA-cached acpmux, fleet client, or ~/.local/bin/acpmux" >&2
  exit 1
}

start_daemon() {
  local ready_file="$work_dir/daemon.ready"
  local token
  # 700 under any umask: acpmux refuses a home others can read.
  (umask 077; mkdir -p "$daemon_home"); chmod 700 "$daemon_home"
  token="$(openssl rand -hex 32 2>/dev/null || python3 -c 'import secrets; print(secrets.token_hex(32))')"
  rm -f "$ready_file"
  # A fixed descriptor, not exec {ready_fd}>: preview.sh runs this on a developer's Mac, whose /bin/bash 3.2 has no
  # {fd} redirections ("exec: {ready_fd}: not found", exit 127). Nothing else here opens 9.
  local ready_fd=9
  exec 9>"$ready_file"
  local started
  started="$(now_ms)"
  local -a origin_args=(
    --allow-dev-origin "$base_origin"
    --allow-dev-origin "$agent_origin"
    --allow-dev-origin "$preview_origin"
    --allow-dev-origin "$settings_origin"
  )
  if [[ "${gallery_enabled:-0}" -eq 1 ]]; then origin_args+=(--allow-dev-origin "$gallery_origin"); fi
  ACPMUX_HOME="$daemon_home" "$acpmux_bin" daemon run --listen 127.0.0.1:0 --token "$token" \
    --ready-fd "$ready_fd" --dev "${origin_args[@]}" \
    >"$work_dir/acpmux.log" 2>&1 &
  daemon_pid="$!"
  exec 9>&-
  for _ in $(seq 1 300); do
    if [[ -s "$ready_file" ]]; then break; fi
    if ! kill -0 "$daemon_pid" 2>/dev/null; then
      echo "error: acpmux exited before readiness (log: $work_dir/acpmux.log)" >&2
      exit 1
    fi
    sleep 0.1
  done
  [[ -s "$ready_file" ]] || { echo "error: acpmux did not become ready" >&2; exit 1; }
  local listen
  listen="$(python3 -c 'import json,sys; print(json.loads(sys.stdin.read())["listen"])' <"$ready_file")"
  daemon_endpoint="ws://$listen/"
  daemon_fragment="endpoint=$(python3 -c 'import sys,urllib.parse; print(urllib.parse.quote(sys.argv[1], safe=""))' "$daemon_endpoint")&token=$(python3 -c 'import sys,urllib.parse; print(urllib.parse.quote(sys.argv[1], safe=""))' "$token")&new&cwd=$(python3 -c 'import sys,urllib.parse; print(urllib.parse.quote(sys.argv[1], safe=""))' "$repo_root")&editor=$(python3 -c 'import sys,urllib.parse; print(urllib.parse.quote(sys.argv[1], safe=""))' "$base_origin")"
  daemon_seconds="$(( ($(now_ms) - started) / 1000 ))s"
}

measure_hmr() {
  local ready="$work_dir/hmr.ready"
  local probe="$work_dir/hmr-probe.ts"
  cat >"$probe" <<'BUN'
const url = process.env.CMUX_HMR_URL.replace(/^http/, "ws") + "/";
const ready = process.env.CMUX_HMR_READY;
const socket = new WebSocket(url);
socket.onopen = () => Bun.write(ready, "connected\n");
socket.onmessage = (event) => {
  try {
    if (JSON.parse(String(event.data)).type === "update") process.exit(0);
  } catch {}
};
setTimeout(() => process.exit(2), 5000);
BUN
  local started
  started="$(now_ms)"
  CMUX_HMR_URL="$agent_origin" CMUX_HMR_READY="$ready" bun "$probe" >"$work_dir/hmr.log" 2>&1 &
  hmr_pid="$!"
  for _ in $(seq 1 50); do
    [[ -s "$ready" ]] && break
    sleep 0.1
  done
  if [[ -s "$ready" ]]; then
    touch "$webviews_root/src/agent-session/acpmux/dev.tsx"
    if wait "$hmr_pid"; then hmr_seconds="$(( ($(now_ms) - started) / 1000 ))s"; fi
  else
    kill -TERM "$hmr_pid" 2>/dev/null || true
    wait "$hmr_pid" 2>/dev/null || true
  fi
  hmr_pid=""
}

find_acpmux
start_vite "webviews" env CMUX_WEBVIEWS_DEV_PORT="$base_port" \
  CMUX_WEBVIEWS_DEV_STATE_DIR="$agent_state_dir" \
  CMUX_DIFF_DEV_REPO="$repo_root" \
  CMUX_MARKDOWN_DEV_ROOT="$markdown_root" \
  CMUX_MARKDOWN_DEV_READONLY_ROOTS="$repo_root" \
  CMUX_EDITOR_DEV_ROOTS="$editor_root" \
  CMUX_EDITOR_DEV_READONLY_ROOTS="$repo_root" bun run dev
start_vite "agent-pane" env CMUX_AGENT_PANE_DEV_PORT="$agent_port" \
  CMUX_WEBVIEWS_DEV_STATE_DIR="$agent_state_dir" bun run dev:agent-pane
start_vite "preview" env CMUX_PREVIEW_DEV_PORT="$preview_port" bun run preview:dev
start_vite "settings" env CMUX_SETTINGS_DEV_PORT="$settings_port" bun run dev:settings
# Every page for a Debug or tagged app launched with CMUX_NEXT_PAGES_DEV_URL (vite.config.pages-dev.ts).
start_vite "pages" env CMUX_PAGES_DEV_PORT="$pages_port" bun run dev:pages
gallery_enabled=0
# The live gallery dev server (vite.config.gallery-dev.ts) serves /gallery/ on loopback.
if [[ -f "$webviews_root/vite.config.gallery-dev.ts" ]]; then
  gallery_enabled=1
  start_vite "gallery" env CMUX_GALLERY_DEV_PORT="$gallery_port" bun run gallery:dev
fi
wait_http "$base_origin/"
wait_http "$agent_origin/"
wait_http "$preview_origin/"
wait_http "$settings_origin/"
wait_http "$pages_origin/history/"
if [[ "$gallery_enabled" -eq 1 ]]; then wait_http "$gallery_origin/gallery/"; fi
measure_hmr

start_daemon

markdown_file="$(python3 -c 'import sys,urllib.parse; print(urllib.parse.quote(sys.argv[1], safe=""))' "$repo_root/docs/cmux-next-web-dev.md")"
editor_file="$(python3 -c 'import sys,urllib.parse; print(urllib.parse.quote(sys.argv[1], safe=""))' "$repo_root/webviews/src/agent-session/acpmux/README.md")"

cat >"$index_dir/index.html" <<EOF
<!doctype html>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<meta name="cmux-preview-token" content="$index_token">
<title>cmux-next web dev</title>
<style>body{font:15px system-ui,sans-serif;line-height:1.6;margin:2rem;max-width:60rem}li{margin:.35rem 0}code{font-size:.9em}</style>
<h1>cmux-next web dev</h1>
<p>All surfaces are local and hot reload through Vite. Capture the gallery matrix remotely with <code>scripts/gallery-matrix</code>; do not run a headless browser on this laptop.</p>
<ul>
  <li><a href="$agent_origin/#$daemon_fragment">Agent pane (real local acpmux + read-only checkout)</a></li>
  <li><a href="$preview_origin/">Agent pane preview fixtures</a></li>
  <li><a href="$base_origin/diff/?source=uncommitted">Diff viewer (this checkout)</a> · <a href="$base_origin/diff/?pick">picker</a></li>
  <li><a href="$base_origin/markdown?file=$markdown_file">Markdown (read-only checkout file)</a> · <a href="$base_origin/markdown?pick">picker</a></li>
  <li><a href="$base_origin/editor?file=$editor_file">Code editor (read-only checkout file)</a> · <a href="$base_origin/editor?pick">picker</a></li>
  <li><a href="$settings_origin/">Settings</a></li>
$(if [[ "$gallery_enabled" -eq 1 ]]; then printf '  <li><a href="%s/gallery/">Gallery</a> (manual inspection; matrix captures run remotely)</li>\n' "$gallery_origin"; fi)
  <li><a href="$base_origin/history/?mock">History (mock provider)</a> · <a href="$base_origin/apps/?mock">Apps (mock provider)</a> · <a href="$base_origin/cloud/?mock">Cloud (mock provider)</a> · <a href="$base_origin/keybindings/?mock">Keyboard shortcuts (mock provider)</a></li>
</ul>
<p>These page links use in-memory providers. For the real Swift host, use a tagged app with hot reload: <code>CMUX_NEXT_PAGES_DEV_URL=$pages_origin/ CMUX_NEXT_AGENT_PANE_DEV_URL=$agent_origin/ ./scripts/reload.sh --tag &lt;tag&gt;</code></p>
<p><small>Measured React edit → Vite HMR update: <strong>$hmr_seconds</strong>. ACPMUX iteration: fleet build + artifact fetch <strong>$fleet_seconds</strong>, daemon readiness <strong>$daemon_seconds</strong>.</small></p>
EOF
python3 -m http.server "$index_port" --bind 127.0.0.1 --directory "$index_dir" >"$work_dir/index.log" 2>&1 &
index_pid="$!"
wait_http "$index_origin/"

echo
echo "cmux-next web dev ready"
if [[ "$gallery_enabled" -eq 1 ]]; then echo "GALLERY_URL=$gallery_origin/gallery/"; fi
echo "INDEX_URL=$index_origin/"
echo "INDEX_TOKEN=$index_token"
echo "app hot reload: CMUX_NEXT_PAGES_DEV_URL=$pages_origin/ CMUX_NEXT_AGENT_PANE_DEV_URL=$agent_origin/"
echo "timing: React edit -> Vite HMR update $hmr_seconds (visible change is normally about 1 s)"
echo "timing: acpmux fleet build + fetch $fleet_seconds; daemon restart/readiness $daemon_seconds"
echo "Press Ctrl-C to stop Vite, the index server, and this ACPMUX_HOME daemon."
wait
