#!/usr/bin/env bash
# The cx-f58x browser-data notary-test guard must pass a bundle without browser
# targets (cmux's own "cmux Safe Storage" item and prose about a Safe Storage
# are fine, the Chromium engine is skipped) and fail on another browser's
# Safe Storage name or credential file, or on a shipped target list.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
CHECKER="$ROOT_DIR/scripts/ci/check-browser-data-import-absent.sh"
tmp="$(mktemp -d "${TMPDIR:-/tmp}/cmux-browser-data-guard.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT

app="$tmp/clean.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Frameworks/Chromium Embedded Framework.framework/Subdir" "$app/Contents/Resources"
printf 'cmux Safe Storage\nonly Chromium rows have a Safe Storage\n' > "$app/Contents/MacOS/cmux"
# Binary bytes (NUL + non-UTF-8) with clean content, plus an empty file and symlink, must pass.
printf '\000\377\376cmux Safe Storage\000prose about a Safe Storage\000' > "$app/Contents/MacOS/cmux-bin"
: > "$app/Contents/Resources/empty.dat"
ln -s /nonexistent-target "$app/Contents/Resources/broken-link"
printf 'Login Data\nChrome Safe Storage\n' > "$app/Contents/Frameworks/Chromium Embedded Framework.framework/engine"
printf 'key4.db\nBrave Safe Storage\n' > "$app/Contents/Frameworks/Chromium Embedded Framework.framework/Subdir/nested"
printf '{"schemaVersion": 1, "engines": {}, "browsers": []}\n' > "$app/Contents/Resources/browser-sources.json"
if ! "$CHECKER" "$app"; then
  echo "FAIL: a bundle without browser targets must pass" >&2
  exit 1
fi

for case in \
  'Brave Safe Storage' \
  'Google Chrome Safe Storage' \
  'Login Data' \
  'logins.json' \
  'key4.db' \
  'cookies.sqlite' \
  'places.sqlite' \
  'Network/Cookies' \
  'Cookies.binarycookies' \
  '"dataDirectories": ["Library/Application Support/Google/Chrome"]'; do
  bad="$tmp/bad.app"
  rm -rf "$bad"
  cp -R "$app" "$bad"
  printf '\000\377%s\000\n' "$case" >> "$bad/Contents/MacOS/cmux"
  err="$("$CHECKER" "$bad" 2>&1 >/dev/null || true)"
  if "$CHECKER" "$bad" >/dev/null 2>&1; then
    echo "FAIL: '$case' must fail the guard" >&2
    exit 1
  fi
  case "$err" in
    *"Contents/MacOS/cmux:"*"FAIL: 1 file(s) still carry browser-data import targets"*) ;;
    *)
      echo "FAIL: unexpected stderr for '$case': $err" >&2
      exit 1
      ;;
  esac
done

echo "PASS: browser-data import guard catches browser targets outside the Chromium engine"
