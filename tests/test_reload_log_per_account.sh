#!/usr/bin/env bash
# Regression test: reload.sh logged every account's tagged reload to one fixed name in the shared /tmp,
# /tmp/cmux-reload-<tag>.log, and truncated it with `: > "$RELOAD_LOG"` before anything else. A log that another
# account left at that name can't be truncated, so the reload ended there, before it built anything. That is how the
# scale fixture failed on two fleet hosts for two unrelated PRs (cmux#61279 job 061d6188 on cmux32, cmux#66627 job
# 410a986e on cmuxs-Mac-mini-3): "./scripts/reload.sh: line 1630: /tmp/cmux-reload-split-spring.log: Permission
# denied", then exit 1, before any build or measurement.
#
# Each case blocks a log path with a folder, which no account (root included) can truncate as a file, the way
# another account's leftover log blocks this one. reload.sh must still reach its build step and name a log it wrote.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
RELOAD="$ROOT_DIR/scripts/reload.sh"
LOG_PATH="$ROOT_DIR/scripts/lib/reload-log-path.sh"
fail() { echo "FAIL: $*" >&2; exit 1; }

TMP_DIR="$(mktemp -d)"
# reload.sh's tag lock (tempfile.gettempdir()) and any fallback log go in this private folder.
export TMPDIR="$TMP_DIR"
TAG="logblock-probe-$$"
BLOCKS=()
RELOAD_LOGS=()
cleanup() {
  local path
  for path in ${BLOCKS[@]+"${BLOCKS[@]}"}; do rmdir -- "$path" 2>/dev/null || true; done
  for path in ${RELOAD_LOGS[@]+"${RELOAD_LOGS[@]}"}; do rm -f -- "$path" "$path.cache.json" "$path.incremental.json"; done
  rm -rf "$TMP_DIR"
}
trap cleanup EXIT
block() { mkdir -p -- "$1"; BLOCKS+=("$1"); }

# A scratch checkout whose build steps are stubs (as tests/test_reload_release_configuration.sh). The xcodebuild stub
# records that it ran, then fails, so no run goes past the build step.
CHECKOUT="$TMP_DIR/checkout"
REACHED="$TMP_DIR/xcodebuild-ran"
mkdir -p "$CHECKOUT/scripts/lib" "$TMP_DIR/bin"
ln -s "$ROOT_DIR/scripts/lib/dev-backend-origin.sh" "$CHECKOUT/scripts/lib/dev-backend-origin.sh"
for stub in dev-backend.sh ensure-ghosttykit.sh; do
  printf '#!/usr/bin/env bash\nexit 0\n' > "$CHECKOUT/scripts/$stub"
  chmod +x "$CHECKOUT/scripts/$stub"
done
cat > "$TMP_DIR/bin/xcodebuild" <<'STUB'
#!/usr/bin/env bash
[[ "${1:-}" == -version ]] && { echo "Xcode 26.6"; exit 0; }
: > "$STUB_REACHED"
exit 3
STUB
chmod +x "$TMP_DIR/bin/xcodebuild"

OUTPUT=""
LOG=""
run_reload() {
  rm -f "$REACHED"
  set +e
  OUTPUT="$(cd "$CHECKOUT" && env \
    -u CMUX_TUI_CLIENT_LOCAL -u CMUX_TUI_CLIENT_MANIFEST_URL -u CMUX_SOURCE_PACKAGES_DIR \
    -u CMUX_DERIVED_DATA -u CMUX_RELOAD_TAG_LOCK_OWNER -u CMUX_DEV_BACKEND_URL \
    -u CMUX_CI_STEP_CLASS -u CMUX_RELOAD_NATIVE_ARCH -u CMUX_NEXT_ACPMUX_ARCHS -u CMUX_NEXT_OPTCHAT_CHIEF_ARCHS \
    -u CMUX_NEXT_MOBILE_HOST_ARCHS \
    PATH="$TMP_DIR/bin:$PATH" STUB_REACHED="$REACHED" CMUX_SKIP_CMUX_TUI_CLIENT=1 \
    CMUX_DEV_BACKEND_MODE=local CMUX_NEXT_TUI_MODE=pin \
    CMUX_NEXT_TUI_BIN="$TMP_DIR/cmux-tui" CMUX_NEXT_ACPMUX_BIN="$TMP_DIR/acpmux" \
    "$RELOAD" --tag "$TAG" --build-only --derived-data "$TMP_DIR/dd" 2>&1)"
  set -e
  LOG="$(sed -n 's/^==> log: //p' <<<"$OUTPUT" | tail -n 1)"
  if [[ -n "$LOG" ]]; then RELOAD_LOGS+=("$LOG"); fi
}
reached_build() {
  local what="$1"
  [[ -f "$REACHED" ]] || fail "$what: reload.sh ended before its build step: $(tail -n 5 <<<"$OUTPUT")"
  [[ -n "$LOG" && -f "$LOG" && -s "$LOG" ]] || fail "$what: reload.sh named no log it wrote (log: '${LOG}')"
}

# 1. The fleet incident: another account's log at the shared name every account used before.
block "/tmp/cmux-reload-$TAG.log"
run_reload
reached_build "a blocked /tmp/cmux-reload-<tag>.log"
[[ "$LOG" != "/tmp/cmux-reload-$TAG.log" ]] || fail "reload.sh still logs to the shared name another account can own"
echo "PASS: another account's log at the old shared name no longer ends the reload"

# 2. Readers and reload.sh agree on the path: the measure scripts and cleanup follow the log the helper names.
[[ -x "$LOG_PATH" ]] || fail "no scripts/lib/reload-log-path.sh for readers to ask the log's path"
OWN="$("$LOG_PATH" "$TAG")"
[[ "$LOG" == "$OWN" ]] || fail "reload.sh logged to '$LOG' but scripts/lib/reload-log-path.sh names '$OWN'"
[[ "$OWN" == *".u$(id -u).log" ]] || fail "the log path '$OWN' is not this account's own"
echo "PASS: reload.sh logs to the per-account path scripts/lib/reload-log-path.sh names"

# 3. This account's own path blocked too (a name squatted by another account): the reload still runs, logging to a
# fresh file in this account's temporary folder, and says so.
block "$OWN"
run_reload
reached_build "a blocked per-account log"
[[ "$LOG" == "$TMP_DIR"/* ]] || fail "with its own log blocked, reload.sh logged to '$LOG', not a fresh file in TMPDIR"
grep -qF "$OWN is not writable by this account" <<<"$OUTPUT" || fail "reload.sh did not say its own log was blocked"
echo "PASS: a blocked per-account log moves to a fresh temporary file and the reload goes on"
