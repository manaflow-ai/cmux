#!/usr/bin/env bash
# Signing survives Apple's timestamp service failing for a moment, and still fails at once on any other
# codesign error. codesign is a stub that fails its first N calls; no keychain, runs on Linux.
# Red before scripts/codesign-retry.sh: one failed timestamp turned nightly-next runs 43587666320,
# 43595656749 and 43649298848 red.
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }

cat > "$TMP/codesign" <<'STUB'
#!/usr/bin/env bash
# Fails its first $STUB_FAILS calls with $STUB_MESSAGE, then succeeds; logs every call.
n=$(( $(cat "$STUB_COUNT" 2>/dev/null || echo 0) + 1 )); echo "$n" > "$STUB_COUNT"
printf '%s\n' "$*" >> "$STUB_LOG"
if (( n <= STUB_FAILS )); then echo "${@: -1}: $STUB_MESSAGE" >&2; exit 1; fi
STUB
cat > "$TMP/file" <<'STUB'
#!/usr/bin/env bash
echo "Mach-O 64-bit executable arm64"
STUB
chmod +x "$TMP/codesign" "$TMP/file"

run() { # <fails> <message> <command...>: run with a fresh stub
  rm -f "$TMP/count" "$TMP/log"
  STUB_FAILS="$1" STUB_MESSAGE="$2" STUB_COUNT="$TMP/count" STUB_LOG="$TMP/log" \
    CMUX_CODESIGN_TOOL="$TMP/codesign" CMUX_FILE_TOOL="$TMP/file" CMUX_CODESIGN_RETRY_DELAY=0 "${@:3}"
}
calls() { cat "$TMP/count" 2>/dev/null || echo 0; }

# 1. The SSH payload signer: two timestamp failures, then a signature.
app="$TMP/cmux NIGHTLY.app"; dir="$app/Contents/Resources/bin/cmux-tui-ssh"; mkdir -p "$dir"
printf 'MACHO' > "$dir/cmux-tui-aarch64-apple-darwin"
printf '{"binaries": {"cmux-tui-aarch64-apple-darwin": "%s"}}\n' \
  "$(sha256sum "$dir/cmux-tui-aarch64-apple-darwin" | cut -d' ' -f1)" > "$dir/manifest.json"
out=$(run 2 "The timestamp service is not available." \
  "$ROOT/scripts/sign-cmux-tui-ssh-payloads.sh" "$app" /dev/null "Developer ID Application: Test (TEAMID1234)" 2>&1) \
  || fail "a transient timestamp failure failed the signing: $out"
[[ "$(calls)" == 3 ]] || fail "expected 3 codesign calls (2 failed, 1 signed), got $(calls)"

# 2. The wrapper: the other message Apple's service gives (runs 43595656749, 43649298848).
run 1 "A timestamp was expected but was not found." "$ROOT/scripts/codesign-retry.sh" --force x >/dev/null 2>&1 \
  || fail "the wrapper did not retry 'A timestamp was expected but was not found.'"
[[ "$(calls)" == 2 ]] || fail "expected 2 calls, got $(calls)"

# 3. Any other codesign error exits at once with its status.
if run 5 "errSecInternalComponent" "$ROOT/scripts/codesign-retry.sh" --force x >/dev/null 2>&1; then
  fail "a non-timestamp failure was reported as success"
fi
[[ "$(calls)" == 1 ]] || fail "a non-timestamp failure was retried ($(calls) calls)"

# 4. The tries are bounded: a service that stays down fails after CMUX_CODESIGN_TIMESTAMP_TRIES calls.
if CMUX_CODESIGN_TIMESTAMP_TRIES=3 run 9 "The timestamp service is not available." \
  "$ROOT/scripts/codesign-retry.sh" --force x >/dev/null 2>&1; then
  fail "a service that stayed down was reported as success"
fi
[[ "$(calls)" == 3 ]] || fail "expected 3 bounded tries, got $(calls)"

# 5. Every Developer ID signing script goes through the wrapper (the class, not one script).
for f in scripts/sign-cmux-bundle.sh scripts/sign-cmux-bundle-helpers.sh scripts/sign-cmux-tui-ssh-payloads.sh \
  scripts/cmux-next/sign-cef.sh scripts/cmux-next/remote-browser-host-layout.sh; do
  grep -q 'codesign-retry.sh' "$ROOT/$f" || fail "$f signs without scripts/codesign-retry.sh"
  if grep -nE '^[^#]*(^|[;&|( ]|then |do )(/usr/bin/)?codesign ("\$\{(COMMON|flags)|--force)' "$ROOT/$f"; then
    fail "$f still runs codesign itself to sign"
  fi
done

# 6. Every Developer ID signature that asks for a secure timestamp, in a *.sh or *.yml file under scripts/ or
#    .github/workflows/, goes through the wrapper (the iOS upload scripts under cmux-next-ios/ and ios/, and Python, are
#    not read here). A list of scripts (5.) missed the DMG's signature in scripts/ci/notarize-nightly-dmg.sh: nightly-next
#    run 46975378741 (2026-12-02) lost it to one failed timestamp after its app had been signed on the second try.
# timestamp_outside_wrapper TREE: each line of TREE's scripts and workflows that asks for a timestamp outside the wrapper.
# Two forms. On the command line, --timestamp is outside unless that line runs the wrapper. In a list (an assignment:
# flags+=(--timestamp), TS_FLAG=(--timestamp), ts=--timestamp), it is passed on later, maybe through another list
# (COMMON=("${TS_FLAG[@]}" ...)): it is outside when its file runs codesign itself to sign anywhere, so a file that
# builds one signs only through the wrapper. Comments and tests/ are not read.
TS_LIST='[A-Za-z_][A-Za-z0-9_]*\+?=(\([^)]*)?--timestamp([[:space:])};]|$)'
SIGNS_ITSELF='(^|[;&|({ ]|then |do )(/usr/bin/)?codesign[[:space:]]+("\$|\$|--force|--sign|-s[[:space:]])'
timestamp_outside_wrapper() {
  local lines file
  lines="$(cd "$1" && grep -rnE --include='*.sh' --include='*.yml' -e '--timestamp' scripts .github/workflows \
    | grep -vE '^[^:]+:[0-9]+:[[:space:]]*#' | grep -vE '^[^:]*/tests/' || true)"
  grep -E -e '--timestamp([[:space:]]|\\|"|$)' <<<"$lines" | grep -vE "^[^:]+:[0-9]+:.*$TS_LIST" \
    | grep -vE 'codesign-retry\.sh|"\$CODESIGN_RETRY_TOOL"' || true
  grep -E "^[^:]+:[0-9]+:.*$TS_LIST" <<<"$lines" | cut -d: -f1 | sort -u | while read -r file; do
    if (cd "$1" && grep -nE "^[^#]*$SIGNS_ITSELF" "$file" >/dev/null); then
      grep -E "^$file:[0-9]+:.*$TS_LIST" <<<"$lines" | sed 's/$/  (a list its file passes to codesign itself)/'
    fi
  done
}
bad="$(timestamp_outside_wrapper "$ROOT")"
[[ -z "$bad" ]] || fail "these ask for a timestamp outside scripts/codesign-retry.sh, so one failed timestamp fails them:
$bad"

# 7. The scan reads a flag list too: a script that builds its flags first (flags+=(--timestamp), TS_FLAG=(--timestamp),
#    ts=--timestamp) and passes them to codesign itself is caught; one that passes them only to the wrapper, or asks
#    for no timestamp, is not. Case 6's scan read only --timestamp on the line that signs, and missed these.
# The fixture paths go through $S and $W so shell_guards_reading_changes.py reads no fixture as a repo file.
tree="$TMP/tree" S=scripts W=.github/workflows; mkdir -p "$tree/$S" "$tree/$W"
cat > "$tree/$S/list-to-codesign.sh" <<'SH'
flags=(--force --options runtime --sign "$identity")
flags+=(--timestamp)
codesign "${flags[@]}" "$app"
SH
cat > "$tree/$S/variable-to-codesign.sh" <<'SH'
ts=--timestamp
/usr/bin/codesign --force $ts --sign "$identity" "$app"
SH
cat > "$tree/$W/array-to-codesign.yml" <<'YML'
      - run: |
          TS_FLAG=(--timestamp)
          COMMON=(--force --options runtime "${TS_FLAG[@]}" --sign "$IDENTITY")
          codesign "${COMMON[@]}" "$app"
YML
cat > "$tree/$S/list-to-wrapper.sh" <<'SH'
flags=(--force --sign "$identity")
if [[ "${CMUX_TIMESTAMP:-}" == "none" ]]; then flags+=(--timestamp=none); else flags+=(--timestamp); fi
"$repo/scripts/codesign-retry.sh" "${flags[@]}" "$app"
codesign --verify --strict "$app"
SH
cat > "$tree/$S/variable-to-wrapper.sh" <<'SH'
ts=--timestamp
"$repo/scripts/codesign-retry.sh" --force "$ts" --sign "$identity" "$app"
SH
cat > "$tree/$S/no-timestamp.sh" <<'SH'
flags=(--force --sign - --timestamp=none)
codesign "${flags[@]}" "$app"
SH
found="$(timestamp_outside_wrapper "$tree")"
for f in "$S/list-to-codesign.sh" "$S/variable-to-codesign.sh" "$W/array-to-codesign.yml"; do
  grep -q "^$f:" <<<"$found" || fail "the scan missed $f, which puts --timestamp in a list and signs with codesign itself:
$found"
done
for f in "$S/list-to-wrapper.sh" "$S/variable-to-wrapper.sh" "$S/no-timestamp.sh"; do
  if grep -q "^$f:" <<<"$found"; then fail "the scan flagged $f, which signs only through the wrapper or asks for no timestamp:
$found"; fi
done

# 8. A lossy line, not an outage: on 2026-12-14 the office line dropped about one request in three for an hour and
#    Apple's timestamp server missed a helper's signature four times in a row; every NIGHTLY publish path failed its
#    Codesign apps step three runs in a row ("A timestamp was expected but was not found.", try 4 of 4). The
#    default tries ride out six misses in a row.
run 6 "A timestamp was expected but was not found." "$ROOT/scripts/codesign-retry.sh" --force x >/dev/null 2>&1 \
  || fail "six timestamp misses in a row failed the signature with the default tries"
[[ "$(calls)" == 7 ]] || fail "expected 7 calls (6 missed, 1 signed), got $(calls)"

# 9. The wait between tries doubles up to CMUX_CODESIGN_RETRY_MAX_DELAY, so more tries never wait minutes apart.
grep -qE 'CMUX_CODESIGN_RETRY_MAX_DELAY' "$ROOT/scripts/codesign-retry.sh" \
  || fail "scripts/codesign-retry.sh has no cap on the wait between tries"

# 10. Through the relay: with a relay URL, odd tries ask the relay (--timestamp=URL) and even tries ask Apple directly
#     (plain --timestamp), so a dead relay or exit costs one try, never the signature. "none" always asks directly.
CMUX_CODESIGN_TIMESTAMP_URL=http://127.0.0.1:9/ts01 run 2 "A timestamp was expected but was not found." \
  "$ROOT/scripts/codesign-retry.sh" --force --timestamp --sign id x >/dev/null 2>&1 \
  || fail "a signature through the relay failed"
[[ "$(sed -n 1p "$TMP/log")" == "--force --timestamp=http://127.0.0.1:9/ts01 --sign id x" ]] \
  || fail "the first try did not ask the relay: $(sed -n 1p "$TMP/log")"
[[ "$(sed -n 2p "$TMP/log")" == "--force --timestamp --sign id x" ]] \
  || fail "the second try did not ask Apple directly: $(sed -n 2p "$TMP/log")"
[[ "$(sed -n 3p "$TMP/log")" == "--force --timestamp=http://127.0.0.1:9/ts01 --sign id x" ]] \
  || fail "the third try did not go back to the relay: $(sed -n 3p "$TMP/log")"
CMUX_CODESIGN_TIMESTAMP_URL=none run 0 "" "$ROOT/scripts/codesign-retry.sh" --force --timestamp x >/dev/null 2>&1 \
  || fail "a direct signature failed"
[[ "$(cat "$TMP/log")" == "--force --timestamp x" ]] || fail "\"none\" did not ask Apple directly: $(cat "$TMP/log")"

# 11. Active CI signing keychain: pin --keychain to this job's own keychain when the caller did not
#     pass --keychain and is not ad-hoc signing (--sign -), so packed sibling signing jobs never
#     resolve each other's keychain from the shared user search list.
kc_state="$TMP/kc-state"; kc_dir="$TMP/kc-dir"; mkdir -p "$kc_state" "$kc_dir"
: > "$kc_state/cmux-signing-job-a.keychain.password"
: > "$kc_dir/cmux-signing-job-a.keychain-db"
CMUX_CODESIGN_TIMESTAMP_URL=none CMUX_SIGNING_KEYCHAIN_STATE_DIR="$kc_state" CMUX_KEYCHAIN_DIR="$kc_dir" \
  run 0 "" "$ROOT/scripts/codesign-retry.sh" --force --timestamp --sign "Developer ID Application: Test" x >/dev/null 2>&1 \
  || fail "active CI signing keychain call failed"
[[ "$(cat "$TMP/log")" == "--keychain $kc_dir/cmux-signing-job-a.keychain-db --force --timestamp --sign Developer ID Application: Test x" ]] \
  || fail "did not pin active CI signing keychain: $(cat "$TMP/log")"
CMUX_CODESIGN_TIMESTAMP_URL=none CMUX_SIGNING_KEYCHAIN_STATE_DIR="$kc_state" CMUX_KEYCHAIN_DIR="$kc_dir" \
  run 0 "" "$ROOT/scripts/codesign-retry.sh" --force --timestamp --keychain custom.keychain --sign "Developer ID Application: Test" x >/dev/null 2>&1 \
  || fail "explicit --keychain call failed"
[[ "$(cat "$TMP/log")" == "--force --timestamp --keychain custom.keychain --sign Developer ID Application: Test x" ]] \
  || fail "explicit --keychain was overridden: $(cat "$TMP/log")"
CMUX_CODESIGN_TIMESTAMP_URL=none CMUX_SIGNING_KEYCHAIN_STATE_DIR="$kc_state" CMUX_KEYCHAIN_DIR="$kc_dir" \
  run 0 "" "$ROOT/scripts/codesign-retry.sh" --force --timestamp=none --sign - x >/dev/null 2>&1 \
  || fail "ad-hoc --sign - call failed"
[[ "$(cat "$TMP/log")" == "--force --timestamp=none --sign - x" ]] \
  || fail "ad-hoc --sign - unexpectedly injected --keychain: $(cat "$TMP/log")"

echo "codesign timestamp retry tests: ok"
