#!/usr/bin/env bash
# mac-move-matrix.sh takes the NIGHTLY's acpmux as the app ships it: Contents/Resources/bin/acpmux is a link to the
# multicall bin/cmux (scripts/cmux-next/bundle-cmux-tui.sh, `ln -s cmux "$dest_dir/$name"`), not a file. A lookup
# for files only found none, so every NIGHTLY run of the matrix ended "FAIL rig: no acpmux in .../cmux NIGHTLY.app"
# before its first move (feat-cmux-next runs 49565498201, 49643730289, 49707647761). The client copied out of the
# bundle must still run as acpmux (the multicall dispatches on its name).
#
# The DMG download and mount are stubbed (curl, hdiutil); the script runs from a scratch copy of its folder, so this
# checkout's .build is not touched. harness=codex makes the run stop right after the client step: the fixture
# answers nothing but --version, so `harness install codex` fails ("FAIL rig: codex install"), exit 3.
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
tmp="$(mktemp -d "${TMPDIR:-/tmp}/mmx-nightly-acpmux-test.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT

root="$tmp/root"
mkdir -p "$root/scripts/measure"
cp "$here/mac-move-matrix.sh" "$here/remove-scratch.sh" "$here/nightly-dmg-cache.sh" "$root/scripts/measure/"

# The NIGHTLY's bin folder as the DMG holds it: the multicall cmux and acpmux a relative link to it.
app="$tmp/fixture/cmux NIGHTLY.app"
mkdir -p "$app/Contents/Resources/bin" "$app/Contents/MacOS"
cat >"$app/Contents/Resources/bin/cmux" <<'SH'
#!/bin/sh
case "$(basename "$0")" in
  acpmux) [ "${1:-}" = --version ] && { echo "acpmux 9.9.9-fixture"; exit 0; }; exit 1 ;;
  *) echo "the multicall ran as $(basename "$0"), not acpmux" >&2; exit 1 ;;
esac
SH
chmod 755 "$app/Contents/Resources/bin/cmux"
ln -s cmux "$app/Contents/Resources/bin/acpmux"
printf '#!/bin/sh\n' >"$app/Contents/MacOS/cmux"; chmod 755 "$app/Contents/MacOS/cmux"

stubs="$tmp/stubs"; mkdir -p "$stubs"
cat >"$stubs/curl" <<'SH'
#!/bin/sh
# Only the DMG download: -o PATH URL.
while [ $# -gt 0 ]; do [ "$1" = -o ] && { shift; printf 'dmg' >"$1"; exit 0; }; shift; done
echo "curl stub: no -o" >&2; exit 1
SH
cat >"$stubs/hdiutil" <<SH
#!/bin/sh
case "\$1" in
  attach) while [ \$# -gt 0 ]; do [ "\$1" = -mountpoint ] && { shift; cp -RP "$tmp/fixture/." "\$1/"; exit 0; }; shift; done; exit 1 ;;
  detach) exit 0 ;;
esac
exit 1
SH
chmod 755 "$stubs/curl" "$stubs/hdiutil"
if ! command -v ditto >/dev/null; then
  # Not a Mac: macOS ditto copies the file a source link names (checked on macOS 27.2), so cp -L.
  printf '#!/bin/sh\n[ "$1" = --noqtn ] && shift\nexec cp -L "$@"\n' >"$stubs/ditto"; chmod 755 "$stubs/ditto"
fi

token="$(printf '%064d' 0 | tr 0 a)"
set +e
PATH="$stubs:$PATH" TMPDIR="$tmp" bash "$root/scripts/measure/mac-move-matrix.sh" role=driver peer=127.0.0.1 \
  token="$token" laps=1 harness=codex dmg=https://files-next.cmux.com/nightly-next/fixture.dmg >"$tmp/out.log" 2>&1
status=$?
set -e
log="$root/.build/mac-move-matrix/run.log"
fail() { echo "mac-move-matrix NIGHTLY acpmux: $*" >&2; echo "--- script output (exit $status):" >&2; cat "$tmp/out.log" >&2; exit 1; }
[[ -f "$log" ]] || fail "no run.log"
if grep -q 'no acpmux in' "$log"; then fail "the NIGHTLY's acpmux link was not found: $(grep 'no acpmux in' "$log")"; fi
grep -q 'client nightly:fixture.dmg; acpmux 9.9.9-fixture;' "$log" \
  || fail "want the client line 'client nightly:fixture.dmg; acpmux 9.9.9-fixture;' (the copied link runs as acpmux)"
grep -q 'FAIL rig: codex install' "$log" || fail "want the run to stop at the codex install, the step after the client"
echo "ok: the NIGHTLY's acpmux link is found, copied and runs as acpmux"
