#!/usr/bin/env bash
# measure_ensure_npm (scripts/measure/pinned-node.sh): npm on PATH is left alone; without it a pinned Node is fetched,
# a tarball whose checksum differs is refused (exit 3, nothing unpacked), and an unknown platform names npm (exit 2).
set -euo pipefail
root="$(cd "$(dirname "$0")/../../.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
fail() { echo "FAIL pinned-node: $*" >&2; exit 1; }
mkdir -p "$TMP/bin" "$TMP/with-npm"
for t in bash shasum tar mkdir cat gzip env dirname printf; do
  p="$(command -v "$t")" && ln -sf "$p" "$TMP/bin/$t"
done
# uname reports a fleet Mac whatever this host is.
printf '#!/bin/sh\ncase "$1" in -s) echo Darwin ;; -m) echo arm64 ;; esac\n' >"$TMP/bin/uname"
# curl writes the tarball named by MEASURE_NODE_TEST_TARBALL to -o's path, without a network.
printf '#!/bin/sh\nwhile [ $# -gt 0 ]; do [ "$1" = -o ] && { cp "$MEASURE_NODE_TEST_TARBALL" "$2"; exit 0; }; shift; done; exit 7\n' >"$TMP/bin/curl"
ln -sf "$(command -v cp)" "$TMP/bin/cp"
chmod +x "$TMP/bin/uname" "$TMP/bin/curl"
printf '#!/bin/sh\necho 10.0.0\n' >"$TMP/with-npm/npm"; chmod +x "$TMP/with-npm/npm"

run() {  # run DIR PATH: source the helper and call it; output in $out, exit in $code.
  code=0
  out=$(env -i PATH="$2" MEASURE_NODE_TEST_TARBALL="$TMP/node.tar.gz" /bin/bash -c \
    ". '$root/scripts/measure/pinned-node.sh'; measure_ensure_npm '$1' T; command -v npm || echo no-npm" 2>&1) || code=$?
}

# 1. npm already on PATH: nothing fetched, nothing printed but its own path.
run "$TMP/n1" "$TMP/with-npm:$TMP/bin"
[[ "$code" -eq 0 && "$out" == "$TMP/with-npm/npm" ]] || fail "npm on PATH was not left alone ($code): $out"
[[ ! -e "$TMP/n1" ]] || fail "npm on PATH still fetched a Node"

# 2. A tarball whose checksum is not the pinned one is refused: exit 3, named, no npm put on PATH.
mkdir -p "$TMP/fake/node/bin"; printf '#!/bin/sh\n' >"$TMP/fake/node/bin/npm"; chmod +x "$TMP/fake/node/bin/npm"
tar -czf "$TMP/node.tar.gz" -C "$TMP/fake" node
run "$TMP/n2" "$TMP/bin"
[[ "$code" -eq 3 ]] || fail "a wrong checksum exited $code: $out"
grep -q '^T node v[0-9.]* darwin-arm64 checksum mismatch' < <(printf '%s\n' "$out") || fail "the mismatch is not named: $out"
[[ ! -e "$TMP/n2/bin/npm" ]] || fail "a refused tarball was unpacked"

# 3. An unknown platform names the missing npm with exit 2.
printf '#!/bin/sh\ncase "$1" in -s) echo Plan9 ;; -m) echo mips ;; esac\n' >"$TMP/bin/uname"
run "$TMP/n3" "$TMP/bin"
[[ "$code" -eq 2 ]] || fail "an unknown platform exited $code: $out"
grep -q '^T-MISSING-TOOL npm (no pinned Node for Plan9 mips)' < <(printf '%s\n' "$out") || fail "the unknown platform is not named: $out"

echo "PASS pinned-node"
