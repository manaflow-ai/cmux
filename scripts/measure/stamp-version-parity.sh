#!/usr/bin/env bash
# stamp-version-parity.sh PATCH: the version lines the cmux-tui binaries print are the same with and
# without PATCH (a change to how they read their build stamps, cmux#75367). It builds cmux-relay,
# cmux-browser-host and cmux-tui (debug) under three stamp sets (a stamped release, no stamp, an empty
# CMUX_TUI_BUILD_COMMIT beside CMUX_MUX_BUILD_COMMIT and CMUX_BUILD_SHA), at this checkout and with
# PATCH reversed, and prints each version line. Exit 0 only when every line matches.
#   cmux-ci test --setup rust -- bash scripts/measure/stamp-version-parity.sh PATCH
set -u
patch=$(cd "$(dirname "$1")" && pwd)/$(basename "$1")
root=$(git rev-parse --show-toplevel) || exit 2
cd "$root/cmux-tui" || exit 2
out=$(mktemp -d "${TMPDIR:-/tmp}/stamp-version-parity.XXXXXX") || exit 2
trap 'rm -rf -- "$out"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
mkdir -p "$out/home"
versions() {
  local arm=$1 set=$2 bin=target/debug
  shift 2
  env -u CMUX_TUI_BUILD_COMMIT -u CMUX_MUX_BUILD_COMMIT -u CMUX_TUI_GHOSTTY_COMMIT -u CMUX_BUILD_SHA "$@" cargo build -q -p cmux-relay --bin cmux-relay -p cmux-browser-host --bin cmux-browser-host \
    -p cmux-tui --bin cmux-tui >"$out/$arm.$set.build" 2>&1 || { tail -30 "$out/$arm.$set.build"; exit 1; }
  ln -sf "$PWD/$bin/cmux-tui" "$out/cmux-browser-host"
  {
    echo "relay: $("$bin/cmux-relay" --version 2>&1)"
    echo "browser-host: $("$bin/cmux-browser-host" version 2>&1)"
    echo "cmux-tui argv0 browser-host: $("$out/cmux-browser-host" version 2>&1)"
    echo "cmux-tui --version: $(HOME=$out/home "$bin/cmux-tui" --version 2>&1)"
  } >"$out/$arm.$set.txt"
  sed "s/^/$arm $set | /" "$out/$arm.$set.txt"
}
sets() {
  # stamped: a release; none: nothing set; mux: an empty CMUX_TUI_BUILD_COMMIT hides CMUX_MUX_BUILD_COMMIT.
  versions "$1" stamped CMUX_TUI_BUILD_COMMIT=0123456789abcdef CMUX_TUI_GHOSTTY_COMMIT=fedcba9876543210
  versions "$1" none
  versions "$1" mux CMUX_TUI_BUILD_COMMIT= CMUX_MUX_BUILD_COMMIT=mux0123 CMUX_BUILD_SHA=sha0123
}
sets after
(cd "$root" && git apply -R "$patch") || exit 3
sets before
fail=0
for set in stamped none mux; do
  if ! diff -u "$out/before.$set.txt" "$out/after.$set.txt"; then fail=1; fi
done
[ $fail = 0 ] && echo "PARITY OK: every version line matches" || echo "PARITY FAILED"
exit $fail
