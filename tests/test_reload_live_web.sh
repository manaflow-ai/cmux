#!/usr/bin/env bash
# Regression test: a tagged Debug `reload.sh --launch` launched on the bundled web UI, so every
# edit under webviews/ needed another reload (about a minute of web bundle build, then the Swift
# build and a relaunch). It now starts this checkout's dev server (scripts/cmux-next/dev-live-web.sh)
# beside the compile, and the app launches pointed at it. Only there: never for --release, a build
# without --launch, --no-live-web, CMUX_RELOAD_LIVE_WEB=0, a fleet step or CI, nor over a server
# the caller named.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
RELOAD="$ROOT_DIR/scripts/reload.sh"
fail() { echo "FAIL: $*" >&2; printf 'last reload output:\n%s\n' "$(tail -n 30 <<<"$OUTPUT")" >&2; exit 1; }

TMP_DIR="$(mktemp -d)"
# Keep shared temp paths and the account's log folder separate in the fixture.
export TMPDIR="$TMP_DIR"
USER_TEMP="$TMP_DIR/user-temp"
TAG="live-web-probe-$$"
RELOAD_LOGS=()
cleanup() {
  local log
  rm -rf "$TMP_DIR"
  for log in ${RELOAD_LOGS[@]+"${RELOAD_LOGS[@]}"}; do
    rm -f -- "$log"
  done
}
trap cleanup EXIT

# A scratch checkout whose build steps are stubs. xcodebuild fails, so no run goes past it; the
# live web step runs before it. The dev-live-web.sh stub records each call.
CHECKOUT="$TMP_DIR/checkout"
CALLS="$TMP_DIR/live-web-calls"
mkdir -p "$CHECKOUT/scripts/lib" "$CHECKOUT/scripts/cmux-next" "$TMP_DIR/bin" "$USER_TEMP"
REAL_GETCONF="$(command -v getconf)"
printf '#!/bin/sh\n[ "$1" = DARWIN_USER_TEMP_DIR ] && { echo "%s/"; exit 0; }\nexec "%s" "$@"\n' "$USER_TEMP" "$REAL_GETCONF" \
  > "$TMP_DIR/bin/getconf"
chmod +x "$TMP_DIR/bin/getconf"
ln -s "$ROOT_DIR/scripts/lib/dev-backend-origin.sh" "$CHECKOUT/scripts/lib/dev-backend-origin.sh"
for stub in dev-backend.sh ensure-ghosttykit.sh; do
  printf '#!/usr/bin/env bash\nexit 0\n' > "$CHECKOUT/scripts/$stub"
  chmod +x "$CHECKOUT/scripts/$stub"
done
cat > "$CHECKOUT/scripts/cmux-next/dev-live-web.sh" <<'STUB'
#!/usr/bin/env bash
if [[ "${1:-}" == port ]]; then
  echo 4321
else
  echo "live web startup probe"
fi
echo "$*" >> "$LIVE_WEB_CALLS"
exit 0
STUB
chmod +x "$CHECKOUT/scripts/cmux-next/dev-live-web.sh"
printf '#!/usr/bin/env bash\nexit 0\n' > "$TMP_DIR/bin/bun"
cat > "$TMP_DIR/bin/xcodebuild" <<'STUB'
#!/usr/bin/env bash
[[ "${1:-}" == -version ]] && { echo "Xcode 26.6"; exit 0; }
exit 3
STUB
chmod +x "$TMP_DIR/bin/bun" "$TMP_DIR/bin/xcodebuild"
# A tagged launch needs dev credentials before it builds; these placeholders only get it past that gate.
CREDS="$TMP_DIR/dev-credentials.env"
printf 'CMUX_DOGFOOD_STACK_EMAIL=probe@example.invalid\nCMUX_DOGFOOD_STACK_PASSWORD=probe\n' > "$CREDS"
chmod 600 "$CREDS"

OUTPUT=""
RUN_ENV=()
run_reload() {
  rm -f "$CALLS"
  set +e
  OUTPUT="$(cd "$CHECKOUT" && env \
    -u CMUX_TUI_CLIENT_LOCAL -u CMUX_TUI_CLIENT_MANIFEST_URL -u CMUX_SOURCE_PACKAGES_DIR \
    -u CMUX_DERIVED_DATA -u CMUX_RELOAD_TAG_LOCK_OWNER -u CMUX_DEV_BACKEND_URL \
    -u CMUX_CI_STEP_CLASS -u CI -u NX_REMOTE -u CMUX_RELOAD_LIVE_WEB -u CMUX_NEXT_PAGES_DEV_URL \
    -u CMUX_RELOAD_NATIVE_ARCH -u CMUX_NEXT_ACPMUX_ARCHS -u CMUX_NEXT_OPTCHAT_CHIEF_ARCHS \
    -u CMUX_NEXT_MOBILE_HOST_ARCHS \
    PATH="$TMP_DIR/bin:$PATH" LIVE_WEB_CALLS="$CALLS" CMUX_SKIP_CMUX_TUI_CLIENT=1 \
    CMUX_DEV_BACKEND_MODE=local CMUX_NEXT_TUI_MODE=pin \
    CMUX_NEXT_TUI_BIN="$TMP_DIR/cmux-tui" CMUX_NEXT_ACPMUX_BIN="$TMP_DIR/acpmux" \
    ${RUN_ENV[@]+"${RUN_ENV[@]}"} "$RELOAD" --raw --derived-data "$TMP_DIR/dd" --credentials-file "$CREDS" "$@" 2>&1)"
  set -e
  local log
  log="$(sed -n 's/^==> log: //p' <<<"$OUTPUT" | tail -n 1)"
  [[ -n "$log" ]] && RELOAD_LOGS+=("$log") && OUTPUT+=$'\n'"$(cat "$log" 2>/dev/null || true)"
  # The start runs in the background: give it a moment to record its call.
  for _ in $(seq 1 50); do grep -q '^start' "$CALLS" 2>/dev/null && break; sleep 0.1; done
  return 0
}

started() { grep -qx 'start --port 4321' "$CALLS" 2>/dev/null; }

live_web_log() { sed -n 's/^==> cmux-next: live web UI .*; log \(.*\))$/\1/p' <<<"$OUTPUT"; }

# A directory at the former shared log name stands in for an unwritable file.
SHARED_LOG="$TMP_DIR/cmux-dev-live-web-$TAG.log"
ACCOUNT_LOG="$USER_TEMP/cmux-reload-logs-$(id -u)/$TAG.live-web.log"
mkdir "$SHARED_LOG"
run_reload --tag "$TAG" --launch
started || fail "a tagged Debug --launch did not start the live web server (calls: $(cat "$CALLS" 2>/dev/null))"
grep -q 'live web UI from http://127.0.0.1:4321/' <<<"$OUTPUT" || fail "reload.sh did not say where the live web UI comes from"
[[ -d "$SHARED_LOG" && "$(live_web_log)" == "$ACCOUNT_LOG" ]] || fail "reload.sh did not use the account's live web log"
grep -qx 'live web startup probe' "$ACCOUNT_LOG" || fail "startup output was missing from the account's live web log"

# A blocked account log falls back to a fresh file without stopping live web startup.
rm -f -- "$ACCOUNT_LOG"
mkdir "$ACCOUNT_LOG"
run_reload --tag "$TAG" --launch
started || fail "a blocked account log stopped live web startup"
FALLBACK_LOG="$(live_web_log)"
[[ "$FALLBACK_LOG" == "$USER_TEMP/cmux-reload-$TAG.live-web."* ]] || fail "reload.sh did not disclose its fallback live web log"
grep -qx 'live web startup probe' "$FALLBACK_LOG" || fail "startup output was missing from the fallback log"

run_reload --tag "$TAG" --launch --no-live-web
started && fail "--no-live-web still started the live web server"

RUN_ENV=(CMUX_RELOAD_LIVE_WEB=0)
run_reload --tag "$TAG" --launch
started && fail "CMUX_RELOAD_LIVE_WEB=0 still started the live web server"

RUN_ENV=(CI=1)
run_reload --tag "$TAG" --launch
started && fail "a CI run started the live web server"

RUN_ENV=(CMUX_NEXT_PAGES_DEV_URL=http://127.0.0.1:4190/)
run_reload --tag "$TAG" --launch
started && fail "a caller's CMUX_NEXT_PAGES_DEV_URL was replaced by the live web server"

RUN_ENV=()
run_reload --tag "$TAG"
started && fail "a build without --launch started the live web server"

run_reload --tag "$TAG" --launch --release
started && fail "a Release build started the live web server (Release never reads the variables)"

echo "PASS: reload.sh starts the live web UI only for a tagged Debug --launch"
