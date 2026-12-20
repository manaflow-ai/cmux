#!/usr/bin/env bash
# Behavioral test for scripts/sparkle_generate_appcast.sh on the stable release
# path, where no previous archives exist and therefore no delta arguments.
#
# Release dry run 34227505375 (2026-09-08) uploaded a DMG with no appcast: the
# script expanded an empty array as "${delta_args[@]}", which is an "unbound
# variable" error under `set -u` in bash 3.2 (macOS /bin/bash), and the EXIT
# trap made bash 3.2 exit 0 anyway, so the workflow step passed. Nightly never
# hit it because it always has previous archives. Drive the script with fake
# git/xcodebuild/generate_appcast tools under every bash on this machine
# (macOS /bin/bash 3.2 reproduces the bug; bash 4.4+ never did) and require a
# signed appcast to land at the requested output path. The source-build path
# (unpinned Sparkle versions) is covered through fake git/xcodebuild; the
# pinned release download/checksum/extraction path through fake tools.
set -euo pipefail
# shellcheck source=scripts/cmux-next/tests/lib/git-fixture.sh
source "$(dirname "${BASH_SOURCE[0]}")/../scripts/cmux-next/tests/lib/git-fixture.sh"  # turns off git's background maintenance in temp repos

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
SCRIPT="$ROOT_DIR/scripts/sparkle_generate_appcast.sh"
TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/cmux-appcast-no-deltas.XXXXXX")"
bg_pids=()
git_fixture_trap_exit 'for p in "${bg_pids[@]:-}"; do [ -n "$p" ] && kill "$p" 2>/dev/null || true; done; rm -rf "$TMP_DIR"'
FAKE_BIN="$TMP_DIR/bin"
mkdir -p "$FAKE_BIN"
fail() { echo "FAIL: $*" >&2; exit 1; }

# `git clone ... <dest>`: pretend the Sparkle checkout exists.
cat > "$FAKE_BIN/git" <<'GIT'
#!/usr/bin/env bash
set -euo pipefail
[ "${1:-}" = "clone" ] || { echo "fake git: unexpected $*" >&2; exit 1; }
mkdir -p "${@: -1}"
GIT

# `xcodebuild ... -scheme <tool> ... -derivedDataPath <dir> ... build`: drop a
# fake tool binary where the script expects the Release product.
cat > "$FAKE_BIN/xcodebuild" <<'XC'
#!/usr/bin/env bash
set -euo pipefail
scheme=""; derived=""
while [ $# -gt 0 ]; do
  case "$1" in
    -scheme) scheme="$2"; shift ;;
    -derivedDataPath) derived="$2"; shift ;;
  esac
  shift
done
[ -n "$scheme" ] && [ -n "$derived" ] || { echo "fake xcodebuild: missing -scheme/-derivedDataPath" >&2; exit 1; }
mkdir -p "$derived/Build/Products/Release"
cp "$CMUX_TEST_FAKE_TOOLS/$scheme" "$derived/Build/Products/Release/$scheme"
chmod +x "$derived/Build/Products/Release/$scheme"
XC

FAKE_TOOLS="$TMP_DIR/tools"
mkdir -p "$FAKE_TOOLS"
# generate_appcast: record argv (one per line, so an empty argument is visible),
# then write a signed feed for the DMG found in the archives dir (last argument).
# CMUX_TEST_GENERATE_UNSIGNED=1 emulates the real tool when the private key's
# public key differs from the app's SUPublicEDKey: it writes the feed but no
# sparkle:edSignature. CMUX_TEST_ENCLOSURE_LENGTH overrides the length it writes.
cat > "$FAKE_TOOLS/generate_appcast" <<'GA'
#!/usr/bin/env bash
set -euo pipefail
: > "$CMUX_TEST_ARGV_LOG"
for arg in "$@"; do printf '%s\n' "$arg" >> "$CMUX_TEST_ARGV_LOG"; done
archives="${@: -1}"
dmg="$(find "$archives" -maxdepth 1 -name '*.dmg' | sort | tail -n 1)"
[ -n "$dmg" ] || { echo "fake generate_appcast: no dmg in $archives" >&2; exit 1; }
name="$(basename "$dmg")"
length="${CMUX_TEST_ENCLOSURE_LENGTH:-$(wc -c < "$dmg" | tr -d ' ')}"
signature='sparkle:edSignature="fixture-signature" '
[ "${CMUX_TEST_GENERATE_UNSIGNED:-}" = 1 ] && signature=""
# CMUX_TEST_ITEM_PER_ARCHIVE=1: like the real tool, one item per archive in the folder.
extra=""
if [ "${CMUX_TEST_ITEM_PER_ARCHIVE:-}" = 1 ]; then
  for other in "$archives"/*.dmg; do
    [ "$other" = "$dmg" ] && continue
    extra="${extra}    <item><sparkle:version>101</sparkle:version><enclosure url=\"https://example.invalid/$(basename "$other")\" length=\"3\" type=\"application/octet-stream\"/></item>
"
  done
fi
cat > "$archives/appcast.xml" <<XML
<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
  <channel>
    <item>
      <sparkle:version>102</sparkle:version>
      <enclosure url="https://example.invalid/${name}" sparkle:version="102" ${signature}length="${length}" type="application/octet-stream"/>
    </item>
${extra}  </channel>
</rss>
XML
GA
# sign_update: `-p --ed-key-file KEY FILE` prints the signature; `--verify
# --ed-key-file KEY FILE SIGNATURE` checks it (CMUX_TEST_VERIFY_FAIL=1 fails).
cat > "$FAKE_TOOLS/sign_update" <<'SU'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${CMUX_TEST_SIGN_LOG:-/dev/null}"
if [ "${1:-}" = --verify ]; then
  [ "${CMUX_TEST_VERIFY_FAIL:-}" = 1 ] && { echo "fake sign_update: signature does not verify" >&2; exit 1; }
  [ "${@: -1}" = fallback-signature ] || { echo "fake sign_update: unexpected signature ${@: -1}" >&2; exit 1; }
  exit 0
fi
echo "fallback-signature"
SU
# BinaryDelta: the fixture DMGs never mount, so delta prebuilding must fall
# back to generate_appcast without calling it.
cat > "$FAKE_TOOLS/BinaryDelta" <<'BD'
#!/usr/bin/env bash
touch "$CMUX_TEST_BINARY_DELTA_MARKER"
echo "fake BinaryDelta must not run for fixture archives" >&2
exit 1
BD
# hdiutil: the fixture DMGs are plain files, so `attach -mountpoint DIR`
# lays out the app the DMG would hold, with CMUX_TEST_APP_PUBLIC_KEY as its
# SUPublicEDKey (an empty value leaves the key out).
HDI_BIN="$TMP_DIR/hdi-bin"
mkdir -p "$HDI_BIN"
cat > "$HDI_BIN/hdiutil" <<'HDI'
#!/usr/bin/env bash
set -euo pipefail
case "${1:-}" in
  detach) exit 0 ;;
  attach) ;;
  *) echo "fake hdiutil: unexpected $*" >&2; exit 1 ;;
esac
mountpoint=""
while [ $# -gt 0 ]; do
  case "$1" in -mountpoint) mountpoint="$2"; shift ;; esac
  shift
done
[ -n "$mountpoint" ] || { echo "fake hdiutil: no -mountpoint" >&2; exit 1; }
mkdir -p "$mountpoint/cmux.app/Contents"
python3 - "$mountpoint/cmux.app/Contents/Info.plist" "${CMUX_TEST_APP_PUBLIC_KEY-}" <<'PY'
import plistlib, sys
info = {"CFBundleIdentifier": "com.cmuxterm.app"}
if sys.argv[2]:
    info["SUPublicEDKey"] = sys.argv[2]
with open(sys.argv[1], "wb") as f:
    plistlib.dump(info, f)
PY
HDI
cp "$HDI_BIN/hdiutil" "$FAKE_BIN/hdiutil"
chmod +x "$FAKE_BIN"/* "$FAKE_TOOLS"/* "$HDI_BIN"/*

# RFC 8032 test vectors 1 and 2: a real Ed25519 seed (Sparkle's private key
# format), its public key, and a different public key.
TEST_PRIVATE_KEY="nWGxne/9WmC6hEr0kuwsxERJxWl7MmkZcDusAxyuf2A"
TEST_PUBLIC_KEY="11qYAYKxCrfVS/7TyWQHOg7hcvPapiMlrwIaaPcHURo="
OTHER_PUBLIC_KEY="PUAXw+hDiVqStwqnTRt+vJyYLM8uxJaMwM1V8Sr0Zgw="

# Isolate the pinned download path from source builds and tools injection.
PINNED_BIN="$TMP_DIR/pinned-bin"
mkdir -p "$PINNED_BIN"
cat > "$PINNED_BIN/curl" <<'CURL'
#!/usr/bin/env bash
set -euo pipefail
out=""
while [ $# -gt 0 ]; do
  case "$1" in -o) out="$2"; shift;; esac
  url="$1"
  shift
done
[ "$url" = "https://github.com/sparkle-project/Sparkle/releases/download/2.8.1/Sparkle-2.8.1.tar.xz" ]
[ -n "$out" ]
printf fixture-tarball > "$out"
echo download >> "$CMUX_TEST_PINNED_CALLS"
CURL
cat > "$PINNED_BIN/shasum" <<'SHA'
#!/usr/bin/env bash
set -euo pipefail
[ "$1" = -a ] && [ "$2" = 256 ]
if [ "$3" = "$CMUX_TEST_PINNED_CACHE_FILE" ]; then
  echo cache-checksum >> "$CMUX_TEST_PINNED_CALLS"
else
  echo checksum >> "$CMUX_TEST_PINNED_CALLS"
fi
expected=5cddb7695674ef7704268f38eccaee80e3accbf19e61c1689efff5b6116d85be
actual=${CMUX_TEST_PINNED_SHA:-$expected}
[ "$(cat "$3")" = fixture-tarball ] || actual=bad
if [ "$actual" = "$expected" ]; then
  printf '%s\n' "$3" > "$CMUX_TEST_PINNED_VERIFIED"
fi
printf '%s  %s\n' "$actual" "$3"
SHA
cat > "$PINNED_BIN/tar" <<'TAR'
#!/usr/bin/env bash
set -euo pipefail
[ "$1" = -xf ] && [ "$3" = -C ] && [ "$5" = ./bin ]
if [ "$2" = "$CMUX_TEST_PINNED_CACHE_FILE" ] || [ "$2" != "$(cat "$CMUX_TEST_PINNED_VERIFIED")" ]; then
  echo "fake tar: extraction requires a verified private tarball" >&2
  exit 1
fi
[ "$(cat "$2")" = fixture-tarball ]
mkdir -p "$4/bin"
cp "$CMUX_TEST_FAKE_TOOLS/"* "$4/bin/"
echo extract >> "$CMUX_TEST_PINNED_CALLS"
TAR
for command in git xcodebuild; do
  printf '#!/usr/bin/env bash\necho "unexpected source build" >&2\nexit 99\n' > "$PINNED_BIN/$command"
done
chmod +x "$PINNED_BIN/"*

run_script() {
  local bash_bin="$1" out="$2"
  shift 2
  PATH="$FAKE_BIN:$PATH" \
  CMUX_TEST_FAKE_TOOLS="$FAKE_TOOLS" \
  CMUX_TEST_ARGV_LOG="${CMUX_TEST_ARGV_LOG:-$out.argv.log}" \
  CMUX_TEST_BINARY_DELTA_MARKER="${CMUX_TEST_BINARY_DELTA_MARKER:-$out.binary-delta-called}" \
  SPARKLE_PRIVATE_KEY="$TEST_PRIVATE_KEY" \
  CMUX_TEST_APP_PUBLIC_KEY="${CMUX_TEST_APP_PUBLIC_KEY-$TEST_PUBLIC_KEY}" \
  SPARKLE_VERSION="0.0.0-test" \
  SPARKLE_TOOLS_CACHE_DIR="$TMP_DIR/sparkle-cache-unset" \
  SPARKLE_MINIMUM_SYSTEM_VERSION="${CMUX_TEST_MINIMUM_SYSTEM_VERSION-26.0}" \
  "$@" \
  "$bash_bin" "$SCRIPT" "$TMP_DIR/cmux-macos.dmg" "v0.0.0-test" "$out"
}

printf 'dmg' > "$TMP_DIR/cmux-macos.dmg"
mkdir -p "$TMP_DIR/previous"
printf 'old' > "$TMP_DIR/previous/cmux-macos-101.dmg"

# Every bash on this machine: /bin/bash is 3.2 on macOS runners (the bug), and
# whichever bash `env` resolves is what the shebang would pick.
candidates=()
[ -x /bin/bash ] && candidates+=(/bin/bash)
resolved="$(command -v bash)"
if [ -n "$resolved" ] && [ "$resolved" != "/bin/bash" ]; then candidates+=("$resolved"); fi
[ "${#candidates[@]}" -gt 0 ] || fail "no bash found"

# Run each local bash candidate's suite, key checks, and dedup check concurrently.
cand_specs=()
for bash_bin in "${candidates[@]}"; do
  out_dir="$TMP_DIR/out-$(echo "$bash_bin" | tr '/' '_')"
  mkdir -p "$out_dir"
  (
    set -euo pipefail
    version="$("$bash_bin" -c 'echo "${BASH_VERSION%%(*}"')"
    sub_specs=()
    # Sub-group A: no-previous-archives + phased rollout + invalid phased + no-floor
    (
      set -euo pipefail
      if ! run_script "$bash_bin" "$out_dir/appcast.xml" env -u SPARKLE_PREVIOUS_ARCHIVES_DIR >"$out_dir/run.log" 2>&1; then
        fail "bash $version: script failed on the no-previous-archives path: $(tail -n 5 "$out_dir/run.log")"
      fi
      [ -s "$out_dir/appcast.xml" ] || fail "bash $version: no appcast written to the requested output path"
      grep -q 'sparkle:edSignature' "$out_dir/appcast.xml" || fail "bash $version: appcast lacks sparkle:edSignature"
      grep -q 'cmux-macos.dmg' "$out_dir/appcast.xml" || fail "bash $version: appcast does not reference the DMG"
      grep -q "unbound variable" "$out_dir/run.log" && fail "bash $version: script still reports an unbound variable"
      grep -q '<sparkle:minimumSystemVersion>26.0</sparkle:minimumSystemVersion>' "$out_dir/appcast.xml" \
        || fail "bash $version: appcast item lacks sparkle:minimumSystemVersion 26.0"
      grep -q 'sparkle:phasedRolloutInterval' "$out_dir/appcast.xml" \
        && fail "bash $version: phased rollout element appeared without SPARKLE_PHASED_ROLLOUT_INTERVAL"
      grep -qx -- "--maximum-deltas" "$out_dir/appcast.xml.argv.log" && fail "bash $version: delta arguments passed although there were no previous archives"
      grep -qx "" "$out_dir/appcast.xml.argv.log" && fail "bash $version: generate_appcast received an empty argument"
      [ ! -e "$out_dir/appcast.xml.binary-delta-called" ] || fail "BinaryDelta ran for unmountable fixtures"

      if ! run_script "$bash_bin" "$out_dir/appcast-phased.xml" env -u SPARKLE_PREVIOUS_ARCHIVES_DIR SPARKLE_PHASED_ROLLOUT_INTERVAL=86400 >"$out_dir/run-phased.log" 2>&1; then
        fail "bash $version: phased rollout failed: $(tail -n 5 "$out_dir/run-phased.log")"
      fi
      grep -q '<sparkle:phasedRolloutInterval>86400</sparkle:phasedRolloutInterval>' "$out_dir/appcast-phased.xml" \
        || fail "bash $version: appcast item lacks sparkle:phasedRolloutInterval 86400"
      if run_script "$bash_bin" "$out_dir/appcast-bad-phased.xml" env -u SPARKLE_PREVIOUS_ARCHIVES_DIR SPARKLE_PHASED_ROLLOUT_INTERVAL=0 >"$out_dir/run-bad-phased.log" 2>&1; then
        fail "bash $version: generation succeeded with invalid SPARKLE_PHASED_ROLLOUT_INTERVAL=0"
      fi
      [ ! -e "$out_dir/appcast-bad-phased.xml" ] || fail "bash $version: an appcast was written with invalid phased rollout"
      if CMUX_TEST_MINIMUM_SYSTEM_VERSION= run_script "$bash_bin" "$out_dir/appcast-no-floor.xml" env -u SPARKLE_PREVIOUS_ARCHIVES_DIR >"$out_dir/run-no-floor.log" 2>&1; then
        fail "bash $version: generation succeeded without SPARKLE_MINIMUM_SYSTEM_VERSION"
      fi
      [ ! -e "$out_dir/appcast-no-floor.xml" ] || fail "bash $version: an appcast was written without a macOS floor"
      [ ! -e "$out_dir/appcast-phased.xml.binary-delta-called" ] || fail "BinaryDelta ran for unmountable fixtures"
    ) >"$out_dir/sub-a.log" 2>&1 &
    sub_specs+=("no-deltas:$!:$out_dir/sub-a.log")

    # Sub-group B: delta paths + SPARKLE_TOOLS_DIR
    (
      set -euo pipefail
      if ! run_script "$bash_bin" "$out_dir/appcast-deltas.xml" env SPARKLE_PREVIOUS_ARCHIVES_DIR="$TMP_DIR/previous" SPARKLE_MAXIMUM_DELTAS=1 >"$out_dir/run-deltas.log" 2>&1; then
        fail "bash $version: script failed with previous archives: $(tail -n 5 "$out_dir/run-deltas.log")"
      fi
      [ -s "$out_dir/appcast-deltas.xml" ] || fail "bash $version: no appcast written on the delta path"
      paste -sd' ' "$out_dir/appcast-deltas.xml.argv.log" | grep -q -- "--maximum-deltas 1 " || fail "bash $version: --maximum-deltas 1 not passed with previous archives: $(paste -sd' ' "$out_dir/appcast-deltas.xml.argv.log")"
      if ! run_script "$bash_bin" "$out_dir/appcast-stable-deltas.xml" env SPARKLE_PREVIOUS_ARCHIVES_DIR="$TMP_DIR/previous" SPARKLE_MAXIMUM_DELTAS=1 SPARKLE_KEEP_ONLY_ARCHIVE_ITEM=1 CMUX_TEST_ITEM_PER_ARCHIVE=1 >"$out_dir/run-stable-deltas.log" 2>&1; then
        fail "bash $version: stable delta path failed: $(tail -n 5 "$out_dir/run-stable-deltas.log")"
      fi
      [ "$(grep -c '<item>' "$out_dir/appcast-stable-deltas.xml")" = 1 ] || fail "bash $version: stable delta appcast kept an earlier release's item: $(cat "$out_dir/appcast-stable-deltas.xml")"
      grep -q 'example.invalid/cmux-macos.dmg"' "$out_dir/appcast-stable-deltas.xml" || fail "bash $version: stable delta appcast lost the new item"
      grep -q 'cmux-macos-101.dmg' "$out_dir/appcast-stable-deltas.xml" && fail "bash $version: an earlier archive's enclosure survived"
      run_script "$bash_bin" "$out_dir/appcast-all-items.xml" env SPARKLE_PREVIOUS_ARCHIVES_DIR="$TMP_DIR/previous" SPARKLE_MAXIMUM_DELTAS=1 CMUX_TEST_ITEM_PER_ARCHIVE=1 >"$out_dir/run-all-items.log" 2>&1 \
        || fail "bash $version: per-archive items failed without the switch: $(tail -n 5 "$out_dir/run-all-items.log")"
      [ "$(grep -c '<item>' "$out_dir/appcast-all-items.xml")" = 2 ] || fail "bash $version: items dropped without SPARKLE_KEEP_ONLY_ARCHIVE_ITEM"
      if ! run_script "$bash_bin" "$out_dir/appcast-tools.xml" env SPARKLE_TOOLS_DIR="$FAKE_TOOLS" SPARKLE_PREVIOUS_ARCHIVES_DIR="$TMP_DIR/previous" SPARKLE_MAXIMUM_DELTAS=1 PATH="$HDI_BIN:/usr/bin:/bin" >"$out_dir/run-tools.log" 2>&1; then
        fail "bash $version: script failed with SPARKLE_TOOLS_DIR: $(tail -n 5 "$out_dir/run-tools.log")"
      fi
      grep -q 'sparkle:edSignature' "$out_dir/appcast-tools.xml" || fail "bash $version: SPARKLE_TOOLS_DIR appcast lacks sparkle:edSignature"
      for m in appcast-deltas.xml appcast-stable-deltas.xml appcast-all-items.xml appcast-tools.xml; do
        [ ! -e "$out_dir/$m.binary-delta-called" ] || fail "BinaryDelta ran for unmountable fixtures"
      done
    ) >"$out_dir/sub-b.log" 2>&1 &
    sub_specs+=("deltas:$!:$out_dir/sub-b.log")

    # Sub-group C: pinned tarball cache lifecycle
    (
      set -euo pipefail
      pinned_calls="$out_dir/pinned-calls"
      pinned_verified="$out_dir/pinned-verified"
      cache="$out_dir/sparkle-cache"
      cached_tarball="$cache/Sparkle-2.8.1-5cddb7695674ef77.tar.xz"
      pinned() {
        local appcast="$1" log="$2"
        shift 2
        : > "$pinned_calls"
        : > "$pinned_verified"
        run_script "$bash_bin" "$appcast" env -u SPARKLE_TOOLS_DIR -u SPARKLE_PREVIOUS_ARCHIVES_DIR SPARKLE_VERSION=2.8.1 \
          CMUX_TEST_PINNED_CALLS="$pinned_calls" CMUX_TEST_PINNED_VERIFIED="$pinned_verified" \
          CMUX_TEST_PINNED_CACHE_FILE="$cached_tarball" PATH="$PINNED_BIN:$HDI_BIN:$PATH" "$@" >"$log" 2>&1
      }
      pinned "$out_dir/appcast-pinned.xml" "$out_dir/run-pinned.log" SPARKLE_TOOLS_CACHE_DIR="$cache" \
        || fail "bash $version: pinned download path failed: $(tail -n 5 "$out_dir/run-pinned.log")"
      [ "$(paste -sd, "$pinned_calls")" = download,checksum,extract ] || fail "pinned tools did not download, verify, then extract: $(paste -sd, "$pinned_calls")"
      grep -q 'sparkle:edSignature' "$out_dir/appcast-pinned.xml" || fail "pinned download path produced no signed appcast"
      [ "$(cat "$cached_tarball" 2>/dev/null)" = fixture-tarball ] || fail "the verified pinned tarball was not cached"
      pinned "$out_dir/appcast-cached.xml" "$out_dir/run-cached.log" SPARKLE_TOOLS_CACHE_DIR="$cache" \
        || fail "bash $version: cached pinned path failed: $(tail -n 5 "$out_dir/run-cached.log")"
      case "$(paste -sd, "$pinned_calls")" in
        checksum,extract|cache-checksum,checksum,extract) ;;
        *) fail "a warm cache did not verify the private copy once before extraction: $(paste -sd, "$pinned_calls")" ;;
      esac
      printf damaged-cache > "$cached_tarball"
      pinned "$out_dir/appcast-restored-cache.xml" "$out_dir/run-restored-cache.log" SPARKLE_TOOLS_CACHE_DIR="$cache" \
        || fail "bash $version: restoring from a corrupt cache failed: $(tail -n 5 "$out_dir/run-restored-cache.log")"
      case "$(paste -sd, "$pinned_calls")" in
        checksum,download,checksum,extract|cache-checksum,download,checksum,extract) ;;
        *) fail "a corrupt cache was extracted or left unrepaired: $(paste -sd, "$pinned_calls")" ;;
      esac
      [ "$(cat "$cached_tarball")" = fixture-tarball ] || fail "the damaged cache was not replaced"
      if pinned "$out_dir/appcast-bad-checksum.xml" "$out_dir/run-bad-checksum.log" SPARKLE_TOOLS_CACHE_DIR="$out_dir/empty-cache" CMUX_TEST_PINNED_SHA=bad; then
        fail "bash $version: mismatched pinned tarball checksum was accepted"
      fi
      [ "$(paste -sd, "$pinned_calls")" = download,checksum ] || fail "mismatched pinned tarball was extracted: $(paste -sd, "$pinned_calls")"
      [ ! -e "$out_dir/appcast-bad-checksum.xml" ] || fail "mismatched pinned tarball produced an appcast"
      [ -z "$(ls -A "$out_dir/empty-cache" 2>/dev/null)" ] || fail "a mismatched pinned tarball was cached"
      if pinned "$out_dir/appcast-bad-cache.xml" "$out_dir/run-bad-cache.log" SPARKLE_TOOLS_CACHE_DIR="$cache" CMUX_TEST_PINNED_SHA=bad; then
        fail "bash $version: a mismatched cache and download were accepted"
      fi
      case "$(paste -sd, "$pinned_calls")" in
        checksum,download,checksum|cache-checksum,download,checksum) ;;
        *) fail "a mismatched cache was not downloaded again before failing: $(paste -sd, "$pinned_calls")" ;;
      esac
      [ ! -e "$out_dir/appcast-bad-cache.xml" ] || fail "a mismatched cache produced an appcast"
      for m in appcast-pinned.xml appcast-cached.xml appcast-restored-cache.xml appcast-bad-checksum.xml appcast-bad-cache.xml; do
        [ ! -e "$out_dir/$m.binary-delta-called" ] || fail "BinaryDelta ran for unmountable fixtures"
      done
    ) >"$out_dir/sub-c.log" 2>&1 &
    sub_specs+=("pinned:$!:$out_dir/sub-c.log")

    sub_fail=0
    for s in "${sub_specs[@]}"; do
      IFS=: read -r slabel spid slog <<<"$s"
      if ! wait "$spid"; then
        sub_fail=1
        cat "$slog" >&2
      fi
    done
    [ "$sub_fail" -eq 0 ] || exit 1
    echo "ok: bash $version generates a signed appcast with and without previous archives"
  ) >"$out_dir/cand.stdout" 2>&1 &
  pid=$!; bg_pids+=("$pid")
  cand_specs+=("$bash_bin:$pid:$out_dir/cand.stdout")
done

# Key checks (HQ 2906) and dedup check run concurrently with the bash candidate matrix above.
bash_bin="$(command -v bash)"
key_dir="$TMP_DIR/keys"
mkdir -p "$key_dir"
expect_refused() {
  local label="$1" out="$key_dir/$2.xml" pattern="$3"
  shift 3
  if run_script "$bash_bin" "$out" env -u SPARKLE_PREVIOUS_ARCHIVES_DIR "$@" >"$key_dir/$label.log" 2>&1; then
    fail "$label: generation succeeded: $(tail -n 5 "$key_dir/$label.log")"
  fi
  [ ! -e "$out" ] || fail "$label: an appcast was written"
  grep -q -- "$pattern" "$key_dir/$label.log" || fail "$label: missing '$pattern' in: $(tail -n 5 "$key_dir/$label.log")"
}
(
  set -euo pipefail
  expect_refused mismatch mismatch "does not match the app's SUPublicEDKey" \
    CMUX_TEST_APP_PUBLIC_KEY="$OTHER_PUBLIC_KEY" CMUX_TEST_GENERATE_UNSIGNED=1
  expect_refused mismatch-signed mismatch-signed "does not match the app's SUPublicEDKey" \
    CMUX_TEST_APP_PUBLIC_KEY="$OTHER_PUBLIC_KEY"
  expect_refused no-app-key no-app-key "has no SUPublicEDKey" CMUX_TEST_APP_PUBLIC_KEY=
  expect_refused bad-private-key bad-private-key "could not derive" SPARKLE_PRIVATE_KEY=Zml4dHVyZS1rZXk
  expect_refused wrong-length wrong-length "length" CMUX_TEST_ENCLOSURE_LENGTH=4
  expect_refused verify-fails verify-fails "signature does not verify" \
    CMUX_TEST_GENERATE_UNSIGNED=1 CMUX_TEST_VERIFY_FAIL=1
  : > "$key_dir/sign.log"
  if ! run_script "$bash_bin" "$key_dir/fallback.xml" env -u SPARKLE_PREVIOUS_ARCHIVES_DIR \
    CMUX_TEST_GENERATE_UNSIGNED=1 CMUX_TEST_SIGN_LOG="$key_dir/sign.log" >"$key_dir/fallback.log" 2>&1; then
    fail "fallback: generation failed: $(tail -n 5 "$key_dir/fallback.log")"
  fi
  grep -q -- "^--verify --ed-key-file .* fallback-signature$" "$key_dir/sign.log" \
    || fail "fallback: the injected signature was not verified with sign_update --verify: $(cat "$key_dir/sign.log")"
  python3 - "$key_dir/fallback.xml" "$(wc -c < "$TMP_DIR/cmux-macos.dmg" | tr -d ' ')" <<'PY' || fail "fallback: enclosure is not signed with the exact DMG length"
import sys
import xml.etree.ElementTree as ET
path, size = sys.argv[1:3]
ns = "{http://www.andymatuschak.org/xml-namespaces/sparkle}"
enclosures = [e for e in ET.parse(path).iter("enclosure") if e.get("url", "").endswith("/cmux-macos.dmg")]
assert len(enclosures) == 1, enclosures
enclosure = enclosures[0]
assert enclosure.get(ns + "edSignature") == "fallback-signature", enclosure.attrib
assert enclosure.get("length") == size, enclosure.attrib
PY
  echo "PASS: sparkle_generate_appcast.sh refuses a private key the app does not trust and verifies the fallback signature and length"
) >"$key_dir/keys.stdout" 2>&1 &
keys_pid=$!; bg_pids+=("$keys_pid")

# release.yml must not trust the generator's exit status alone (bash 3.2 masks it).
RELEASE_WORKFLOW="$ROOT_DIR/.github/workflows/release.yml"
step="$(awk '/sparkle_generate_appcast\.sh (cmux-macos\.dmg|"\$DMG_RELEASE")/{p=1} p{print} p&&/^      - name:/{exit}' "$RELEASE_WORKFLOW")"
grep -Eq 'test -s (appcast\.xml|"\$APPCAST_OUT")' <<<"$step" || fail "release.yml must verify appcast.xml exists after generation"
grep -Eq "grep -q 'sparkle:edSignature' (appcast\.xml|\"\\\$APPCAST_OUT\")" <<<"$step" || fail "release.yml must verify the appcast is signed after generation"

# Duplicate archive versions must not compete for the same output path or
# consume both slots, excluding an older distinct version.
mkdir -p "$TMP_DIR/dedup"
for archive in new-103 old-102 duplicate-102 old-101; do
  touch "$TMP_DIR/dedup/$archive.dmg"
done
cat > "$TMP_DIR/dedup/BinaryDelta" <<'BD'
#!/usr/bin/env bash
if [ "$1" = create ]; then
  basename "$4" >> "$CMUX_TEST_DELTA_CALLS"
  sleep 0.1
  touch "$4"
fi
BD
chmod +x "$TMP_DIR/dedup/BinaryDelta"
export CMUX_TEST_DELTA_CALLS="$TMP_DIR/dedup/calls"
bash -c '
  hdiutil() {
    [ "$1" = attach ] || return 0
    archive="$2"
    shift 2
    while [ "$1" != -mountpoint ]; do shift; done
    mkdir -p "$2/cmux.app/Contents"
    version="${archive%.dmg}"
    printf "%s" "${version##*-}" > "$2/cmux.app/Contents/Info.plist"
  }
  ditto() { cp -R "$1" "$2"; }
  function /usr/libexec/PlistBuddy() {
    case "$3" in
      *Frameworks*) echo 2041 ;;
      *) cat "$3" ;;
    esac
  }
  script="$1"
  shift
  source "$script"
' _ "$ROOT_DIR/scripts/prebuild_sparkle_deltas.sh" "$TMP_DIR/dedup/BinaryDelta" "$TMP_DIR/dedup" "$TMP_DIR/dedup/new-103.dmg" 2
[ "$(sort "$CMUX_TEST_DELTA_CALLS" | uniq | wc -l | tr -d ' ')" = 2 ] || fail "duplicate versions consumed a delta slot"
[ "$(wc -l < "$CMUX_TEST_DELTA_CALLS" | tr -d ' ')" = 2 ] || fail "duplicate delta workers ran"
[ -f "$TMP_DIR/dedup/cmux103-101.delta" ] || fail "older distinct version was excluded"
[ -f "$TMP_DIR/dedup/cmux103-102.delta" ] || fail "newest prior version was excluded"

top_fail=0
for spec in "${cand_specs[@]}" "keys:$keys_pid:$key_dir/keys.stdout"; do
  IFS=: read -r label pid log_path <<<"$spec"
  if ! wait "$pid"; then
    top_fail=1
    echo "FAIL: concurrent group $label failed:" >&2
    cat "$log_path" >&2
  else
    cat "$log_path"
  fi
done
[ "$top_fail" -eq 0 ] || exit 1
echo "PASS: sparkle_generate_appcast.sh produces a signed appcast on the no-delta release path under every local bash"
echo "PASS: duplicate archive versions produce distinct delta workers"
