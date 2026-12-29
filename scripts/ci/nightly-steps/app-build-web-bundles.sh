#!/usr/bin/env bash
# nightly.yml build-nightly-app: "Build the web bundles (cmux-next)". Moved out of the workflow to keep nightly.yml under
# its size budget (tests/test_workflow_file_size.py); the step's env: still sets every input.
# The hand-off from build-nightly-inputs first, then the bundles R2 holds for this source key
# (RESTORED, "Restore the published web bundles (cmux-next)"), then a build here.
set -euo pipefail
# Every path below runs build-web-bundles.sh in-tree, which writes the App Store packages
# (sync-app-runtime.sh --store); with the store key (STORE_SIGNING_KEY, secret CMUX_STORE_SIGNING_KEY of
# env artifacts on nightly-next) it signs cmux's own, which then list as Verified. The key lives only in
# a 0600 file under RUNNER_TEMP for this step and is never printed; without it the packages ship unsigned.
scripts/ci/store-signing-key.sh start
trap 'scripts/ci/store-signing-key.sh stop' EXIT
if [ -s "$RUNNER_TEMP/cmux-store-signing-key/key.pem" ]; then
  export CMUX_STORE_SIGNING_KEY_FILE="$RUNNER_TEMP/cmux-store-signing-key/key.pem"
fi
ensure_cloud_v2_bridge() {
  # nightly_inputs.py install-web only carries the web bundles, not cloud-ts/out/cmux-cloud-v2-bridge.
  # Build the bridge here where Bun is on PATH and NIGHTLY_COMPILE_ARCHS selects universal on RC.
  if [ -x scripts/cmux-next/build-cloud-v2-bridge.sh ] && [ -f cloud-ts/apps/cmux-bridge/src/main.ts ]; then
    scripts/cmux-next/build-cloud-v2-bridge.sh
  fi
}

# Persistent trusted Mac builders share a content-addressed web-bundle host cache keyed by the exact
# web-bundle source key (`web-bundle-key.py --source`), matching chief-build.sh and app-build-mobile-host.sh.
# Restoring via `build-web-bundles.sh --from` still validates every bundle path, checks the committed
# inspector page, runs `sync-app-runtime.sh --store` with the signing key, and verifies the Cloud v2 bridge.
web_host_cache_root=""
web_host_key=""
if [ "${COLD_CACHE:-false}" != true ] && [ "${CMUX_WEB_BUNDLES_HOST_CACHE:-1}" != 0 ]; then
  if [ -n "${CMUX_NEXT_WEB_BUNDLES_CACHE:-}" ]; then
    web_host_cache_root="$CMUX_NEXT_WEB_BUNDLES_CACHE"
  elif [ "${CMUX_NIGHTLY_KEEP_STATE:-}" = 1 ] && [ -n "${HOME:-}" ]; then
    is_owned_mac=0
    case "${RUNNER_NAME:-}" in *-glaeda|*-glaeda-*) is_owned_mac=1 ;; esac
    if [ "$is_owned_mac" = 0 ] && [ "${RUNNER_OS:-$(uname -s | sed 's/^Darwin$/macOS/')}" = macOS ] && [ -d /Users/Shared/cmux-build-fleet ] && [ -n "${RUNNER_NAME:-}" ] && [[ "${RUNNER_NAME}" != blacksmith-* ]] && [[ "${RUNNER_NAME}" != "GitHub Actions"* ]] && [[ "${RUNNER_ENVIRONMENT:-self-hosted}" == self-hosted ]]; then
      is_owned_mac=1
    fi
    if [ "$is_owned_mac" = 1 ]; then
      web_host_cache_root="$HOME/Library/Caches/cmux-nightly-next/host-caches/web-bundles"
    fi
  fi
fi
if [ -n "$web_host_cache_root" ]; then
  cand_key="${WEB_BUNDLE_KEY:-}"
  if ! [[ "$cand_key" =~ ^[0-9a-f]{64}$ ]] && [ -f scripts/cmux-next/web-bundle-key.py ]; then
    cand_key="$(python3 scripts/cmux-next/web-bundle-key.py . --source 2>/dev/null || true)"
  fi
  if [[ "$cand_key" =~ ^[0-9a-f]{64}$ ]]; then
    web_host_key="$cand_key"
  fi
fi

save_web_host_cache() {
  [ -n "$web_host_cache_root" ] && [ -n "$web_host_key" ] || return 0
  local dest="$web_host_cache_root/$web_host_key"
  [ -f "$dest/.complete" ] && return 0
  mkdir -p "$web_host_cache_root" 2>/dev/null || return 0
  local lockdir="$web_host_cache_root/.lock.$web_host_key"
  mkdir "$lockdir" 2>/dev/null || return 0
  local stage=""
  stage="$(mktemp -d "$web_host_cache_root/.stage.XXXXXX" 2>/dev/null)" || { rmdir "$lockdir" 2>/dev/null || true; return 0; }
  local p
  for p in \
    Packages/macOS/CmuxNext/Sources/CmuxNextAgentPane/Resources/agent-pane \
    Packages/macOS/CmuxNext/Sources/CmuxNextPages/Resources/pages \
    Packages/macOS/CmuxNext/Sources/CmuxNextAgentActivity/Resources/agent-activity \
    Resources/markdown-viewer/webviews-app; do
    if [ ! -d "$p" ]; then rm -rf "$stage"; rmdir "$lockdir" 2>/dev/null || true; return 0; fi
    mkdir -p "$stage/$(dirname "$p")"
    cp -R "$p" "$stage/$p" || { rm -rf "$stage"; rmdir "$lockdir" 2>/dev/null || true; return 0; }
  done
  local insp="Native/OptChat/optchat-chief/inspector/index.html"
  if [ ! -f "$insp" ]; then rm -rf "$stage"; rmdir "$lockdir" 2>/dev/null || true; return 0; fi
  mkdir -p "$stage/$(dirname "$insp")"
  cp "$insp" "$stage/$insp" || { rm -rf "$stage"; rmdir "$lockdir" 2>/dev/null || true; return 0; }
  printf '%s\n' "$web_host_key" > "$stage/.complete" || { rm -rf "$stage"; rmdir "$lockdir" 2>/dev/null || true; return 0; }
  if [ ! -e "$dest" ] && mv "$stage" "$dest" 2>/dev/null; then
    echo "saved web bundles to host cache (${web_host_key:0:12})"
  else
    rm -rf "$stage"
  fi
  rmdir "$lockdir" 2>/dev/null || true
  # Keep the 4 most recent cached keys so host cache disk usage stays bounded.
  local keep=4 seen=0 entry
  while IFS= read -r entry; do
    [ -n "$entry" ] || continue
    seen=$((seen + 1))
    if [ "$seen" -gt "$keep" ]; then
      rm -rf "$web_host_cache_root/$entry" 2>/dev/null || true
    fi
  done < <(ls -1t "$web_host_cache_root" 2>/dev/null | grep -E '^[0-9a-f]{64}$' || true)
}

if python3 scripts/ci/nightly_inputs.py install-web "$RUNNER_TEMP/nightly-inputs/web"; then
  ensure_cloud_v2_bridge
  exit 0
else
  status=$?
fi
[ "$status" = 3 ] || echo "::warning title=Web bundles hand-off::installing the handed-off web bundles failed (status $status); building them here"
if [ -n "$web_host_cache_root" ] && [ -n "$web_host_key" ] && [ -f "$web_host_cache_root/$web_host_key/.complete" ]; then
  if scripts/cmux-next/build-web-bundles.sh --from "$web_host_cache_root/$web_host_key"; then
    touch "$web_host_cache_root/$web_host_key" 2>/dev/null || true
    echo "installed the web bundles from the host cache (${web_host_key:0:12})"
    ensure_cloud_v2_bridge
    exit 0
  fi
  echo "::warning title=Web bundles host cache::cached entry ${web_host_key:0:12} failed validation; discarding"
  rm -rf "$web_host_cache_root/$web_host_key" 2>/dev/null || true
fi
if [ "${RESTORED:-}" = true ] && scripts/cmux-next/build-web-bundles.sh --from web-bundles-out; then
  echo "installed the web bundles R2 holds for this source key"
  save_web_host_cache || true
  ensure_cloud_v2_bridge
  exit 0
fi
scripts/cmux-next/build-web-bundles.sh --force
save_web_host_cache || true
ensure_cloud_v2_bridge
