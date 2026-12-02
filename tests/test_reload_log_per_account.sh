#!/usr/bin/env bash
# Regression test: reload.sh logged every account's tagged reload to one fixed name in the shared /tmp,
# /tmp/cmux-reload-<tag>.log, and truncated it with `: > "$RELOAD_LOG"` before anything else. A log that another
# account left at that name can't be truncated, so the reload ended there, before it built anything. That is how the
# scale fixture failed for two unrelated PRs on three Macs (cmux#61279 job 061d6188, cmux#66627 jobs 410a986e and
# 798f649e): "./scripts/reload.sh: line 1630: /tmp/cmux-reload-split-spring.log: Permission denied", then exit 1,
# before any build or measurement.
#
# A folder at a log's path stands for that log: no account (root included) can truncate it as a file, as this account
# can't truncate another account's leftover log. In every case reload.sh must still reach its build step and name a
# log it wrote. The log lives in a folder of this account's own (scripts/lib/reload-log-path.sh), and when that folder
# is not this account's own, reload.sh never writes through it. A getconf stub answers DARWIN_USER_TEMP_DIR with a
# folder of this run's (as macOS answers with the account's own), so that folder holds the log on Linux and macOS alike.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
RELOAD="$ROOT_DIR/scripts/reload.sh"
LOG_PATH="$ROOT_DIR/scripts/lib/reload-log-path.sh"
fail() { echo "FAIL: $*" >&2; exit 1; }

TMP_DIR="$(mktemp -d)"
# reload.sh's tag lock (tempfile.gettempdir()) goes in this private folder.
export TMPDIR="$TMP_DIR"
# The account's temp folder, as getconf DARWIN_USER_TEMP_DIR names it (with macOS's trailing slash).
USER_TEMP="$TMP_DIR/user-temp"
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
# mkdir, not mkdir -p: the block is made by this run, never an entry someone else left at the name.
block() { mkdir -- "$1" || fail "could not make the block $1"; BLOCKS+=("$1"); }

# A scratch checkout whose build steps are stubs (as tests/test_reload_release_configuration.sh). The xcodebuild stub
# records that it ran, then fails, so no run goes past the build step.
CHECKOUT="$TMP_DIR/checkout"
REACHED="$TMP_DIR/xcodebuild-ran"
mkdir -p "$CHECKOUT/scripts/lib" "$TMP_DIR/bin" "$USER_TEMP"
REAL_GETCONF="$(command -v getconf)"
printf '#!/bin/sh\n[ "$1" = DARWIN_USER_TEMP_DIR ] && { echo "%s/"; exit 0; }\nexec "%s" "$@"\n' "$USER_TEMP" "$REAL_GETCONF" \
  > "$TMP_DIR/bin/getconf"
chmod +x "$TMP_DIR/bin/getconf"
ln -s "$ROOT_DIR/scripts/lib/dev-backend-origin.sh" "$CHECKOUT/scripts/lib/dev-backend-origin.sh"
for stub in dev-backend.sh ensure-ghosttykit.sh; do
  printf '#!/usr/bin/env bash\nexit 0\n' > "$CHECKOUT/scripts/$stub"
  chmod +x "$CHECKOUT/scripts/$stub"
done
cat > "$TMP_DIR/bin/xcodebuild" <<'STUB'
#!/usr/bin/env bash
[[ "${1:-}" == -version ]] && { echo "Xcode 26.6"; exit 0; }
: > "$STUB_REACHED"
echo "xcodebuild stub reached"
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

# 2. Readers and reload.sh agree on the path: the measure scripts and cleanup follow the log the helper names, in a
# folder only this account can write (here in the stubbed account temp folder).
[[ -x "$LOG_PATH" ]] || fail "no scripts/lib/reload-log-path.sh for readers to ask the log's path"
OWN="$(PATH="$TMP_DIR/bin:$PATH" "$LOG_PATH" "$TAG")"
[[ "$LOG" == "$OWN" ]] || fail "reload.sh logged to '$LOG' but scripts/lib/reload-log-path.sh names '$OWN'"
OWN_DIR="$USER_TEMP/cmux-reload-logs-$(id -u)"
[[ "$OWN" == "$OWN_DIR/$TAG.log" ]] || fail "the log '$OWN' is not in this account's folder $OWN_DIR"
[[ "$(ls -ld "$OWN_DIR" | cut -c1-10)" == drwx------ ]] || fail "the log folder is not mode 700: $(ls -ld "$OWN_DIR")"
# A reader in another session (ssh has no TMPDIR, a GUI terminal has its own) names the same log.
for tmpdir in "" /nonexistent-tmpdir "$TMP_DIR/other"; do
  other="$(env TMPDIR="$tmpdir" PATH="$TMP_DIR/bin:$PATH" "$LOG_PATH" "$TAG")"
  [[ "$other" == "$OWN" ]] || fail "with TMPDIR='$tmpdir' the helper names '$other', not the log reload.sh wrote ('$OWN')"
done
echo "PASS: reload.sh logs in this account's own folder, at the path scripts/lib/reload-log-path.sh names"

# 3. This account's own log blocked: the reload still runs, logging to a fresh file in the temp folder, and says so.
rm -f -- "$OWN"
block "$OWN"
run_reload
reached_build "a blocked per-account log"
[[ "$LOG" == "$USER_TEMP"/cmux-reload-"$TAG".* ]] || fail "with its log blocked, reload.sh logged to '$LOG', not a fresh file in the temp folder"
grep -qF "$OWN is not writable by this account" <<<"$OUTPUT" || fail "reload.sh did not say its own log was blocked"
rmdir -- "$OWN"
echo "PASS: a blocked per-account log moves to a fresh temporary file and the reload goes on"

# 4. The folder's name is a link (what another account could plant in a shared /tmp): reload.sh writes nothing
# through it, and logs to a fresh file instead.
rm -rf -- "$OWN_DIR"
mkdir "$TMP_DIR/elsewhere"
ln -s "$TMP_DIR/elsewhere" "$OWN_DIR"
run_reload
reached_build "a log folder that is a link"
[[ -z "$(ls -A "$TMP_DIR/elsewhere")" ]] || fail "reload.sh wrote through a linked log folder: $(ls -A "$TMP_DIR/elsewhere")"
[[ "$LOG" == "$USER_TEMP"/cmux-reload-"$TAG".* ]] || fail "with its folder a link, reload.sh logged to '$LOG', not a fresh file in the temp folder"
echo "PASS: a log folder that is a link is never written through"
