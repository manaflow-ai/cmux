#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Verifies warm-build caching and mtime preservation for:
#   - write-daemon-capabilities.sh + write-cmux-tui-build-stamp.sh
#   - check-daemon-capabilities.sh (live daemon probe cache)
#   - bundle-acpmux.sh (symlink + acpmux.version preservation)
#   - build-cloud-v2-bridge.sh (batched source_key + parallel universal build)
# Runs on Linux and macOS.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
TMP="$(mktemp -d)"
cleanup() {
  chmod -R u+w "$TMP" 2>/dev/null || true
  rm -rf "$TMP"
}
trap cleanup EXIT

fail() { printf 'FAIL: %s\n%s\n' "$1" "${2:-}" >&2; exit 1; }
count_lines() { [[ -f "$1" ]] && wc -l < "$1" | tr -d ' ' || echo 0; }
inode_of() { python3 -I -c 'import os, sys; print(os.stat(sys.argv[1]).st_ino)' "$1"; }

# ---------------------------------------------------------------------------
# 1. write-daemon-capabilities.sh + write-cmux-tui-build-stamp.sh warm cache
# ---------------------------------------------------------------------------
wc_dir="$TMP/write-caps"
mkdir -p "$wc_dir/bin" "$wc_dir/temp"
wc_log="$wc_dir/calls.log"
wc_cache="$wc_dir/temp/write-daemon-capabilities.input-key"

cat > "$wc_dir/bin/cmux-tui" <<SH
#!/usr/bin/env bash
echo "\$(basename "\$0") \$*" >> "$wc_log"
case "\$(basename "\$0") \$*" in
  "cmux-tui --version --json") echo '{"build_commit":"deadbeef","build_identity":"id-v1"}' ;;
  "cmux-tui __daemon-capabilities --json") echo '{"capabilities":["cap-a","cap-b"]}' ;;
  "acpmux capabilities --json") echo '{"capabilities":["acp-a"]}' ;;
  *) exit 64 ;;
esac
SH
chmod 755 "$wc_dir/bin/cmux-tui"
ln -s cmux-tui "$wc_dir/bin/acpmux"

out="$(CMUX_DAEMON_CAPABILITIES_WRITE_CACHE="$wc_cache" \
  bash "$ROOT/scripts/cmux-next/write-daemon-capabilities.sh" --require "$wc_dir/bin" 2>&1)"
[[ "$out" == *"daemon-capabilities.json: cmux-tui 2, acpmux 1 capabilities"* ]] \
  || fail "write-daemon-capabilities cold run failed" "$out"
[[ -f "$wc_dir/bin/daemon-capabilities.json" && -f "$wc_dir/bin/cmux-tui.version.json" && -f "$wc_cache" ]] \
  || fail "write-daemon-capabilities cold outputs missing"
[[ ! -e "$wc_dir/bin/write-daemon-capabilities.input-key" ]] || fail "write cache leaked into bin dir"
[[ "$(count_lines "$wc_log")" == 3 ]] || fail "expected 3 cold binary calls, got $(count_lines "$wc_log")"
caps_ino="$(inode_of "$wc_dir/bin/daemon-capabilities.json")"
stamp_ino="$(inode_of "$wc_dir/bin/cmux-tui.version.json")"

# Warm unchanged rerun: 0 binary calls, preserves exact inodes even when outputs are read-only.
chmod a-w "$wc_dir/bin/daemon-capabilities.json" "$wc_dir/bin/cmux-tui.version.json"
out="$(CMUX_DAEMON_CAPABILITIES_WRITE_CACHE="$wc_cache" \
  bash "$ROOT/scripts/cmux-next/write-daemon-capabilities.sh" --require "$wc_dir/bin" 2>&1)"
[[ "$out" == *"daemon-capabilities.json: unchanged"* ]] || fail "write-daemon-capabilities warm hit failed" "$out"
[[ "$(count_lines "$wc_log")" == 3 ]] || fail "warm hit invoked binary (calls=$(count_lines "$wc_log"))"
[[ "$(inode_of "$wc_dir/bin/daemon-capabilities.json")" == "$caps_ino" \
   && "$(inode_of "$wc_dir/bin/cmux-tui.version.json")" == "$stamp_ino" ]] \
  || fail "warm hit replaced output inodes"
chmod u+w "$wc_dir/bin/daemon-capabilities.json" "$wc_dir/bin/cmux-tui.version.json"

# Output tampering invalidates output_sig and regenerates.
printf 'corrupt\n' > "$wc_dir/bin/cmux-tui.version.json"
out="$(CMUX_DAEMON_CAPABILITIES_WRITE_CACHE="$wc_cache" \
  bash "$ROOT/scripts/cmux-next/write-daemon-capabilities.sh" --require "$wc_dir/bin" 2>&1)"
[[ "$(count_lines "$wc_log")" == 6 ]] || fail "tampered stamp did not invalidate write cache" "$out"
grep -q '"id-v1"' "$wc_dir/bin/cmux-tui.version.json" || fail "tampered stamp was not restored"

# Binary edit invalidates input_key and regenerates.
printf '\n# v2\n' >> "$wc_dir/bin/cmux-tui"
out="$(CMUX_DAEMON_CAPABILITIES_WRITE_CACHE="$wc_cache" \
  bash "$ROOT/scripts/cmux-next/write-daemon-capabilities.sh" --require "$wc_dir/bin" 2>&1)"
[[ "$(count_lines "$wc_log")" == 9 ]] || fail "binary change did not invalidate write cache" "$out"

echo "ok write-daemon-capabilities.sh warm cache"

# ---------------------------------------------------------------------------
# 2. check-daemon-capabilities.sh live daemon probe cache
# ---------------------------------------------------------------------------
cc_dir="$TMP/check-caps"
mkdir -p "$cc_dir/scripts/cmux-next" "$cc_dir/temp"
cp "$ROOT/scripts/cmux-next/check-daemon-capabilities.sh" "$cc_dir/scripts/cmux-next/"
cc_log="$cc_dir/probe.log"
cc_cache="$cc_dir/temp/check-daemon-capabilities.probe-key"

cat > "$cc_dir/caps.json" <<'JSON'
{"required": ["cap-a"], "optional": ["cap-b"], "unservedByBundledDaemon": []}
JSON

cat > "$cc_dir/fake-daemon.py" <<'PY'
import json, os, socket, sys
sock_path, caps_csv = sys.argv[1], sys.argv[2]
if os.path.exists(sock_path):
    os.unlink(sock_path)
s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
s.bind(sock_path)
s.listen(4)
s.settimeout(10)
try:
    conn, _ = s.accept()
    conn.recv(4096)
    reply = {"id": 1, "ok": True, "data": {"build_commit": "abc1234", "capabilities": [c for c in caps_csv.split(",") if c]}}
    conn.sendall((json.dumps(reply) + "\n").encode("utf-8"))
    conn.close()
finally:
    s.close()
    if os.path.exists(sock_path):
        os.unlink(sock_path)
PY

cat > "$cc_dir/fake-cmux-tui" <<SH
#!/usr/bin/env bash
set -euo pipefail
# CAPS=cap-a,cap-b
cmd="\$*"
case "\$cmd" in
  *"server ensure"*)
    echo "ensure" >> "$cc_log"
    sock="\${CMUX_TUI_STATE_DIR}/s.sock"
    caps="\$(sed -n 's/^# CAPS=//p' "\$0" | head -n 1)"
    /usr/bin/env python3 -I "$cc_dir/fake-daemon.py" "\$sock" "\$caps" >/dev/null 2>&1 &
    pid=\$!
    for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
      [[ -S "\$sock" ]] && break
      sleep 0.05
    done
    printf '{"socket":"%s","pid":%d}\n' "\$sock" "\$pid"
    ;;
  *"server stop"*)
    exit 0
    ;;
  *)
    exit 0
    ;;
esac
SH
chmod 755 "$cc_dir/fake-cmux-tui"

# Cold probe starts the fake daemon once and caches PASS.
out="$(CMUX_DAEMON_CAPABILITIES_PROBE_CACHE="$cc_cache" \
  bash "$cc_dir/scripts/cmux-next/check-daemon-capabilities.sh" \
    --binary "$cc_dir/fake-cmux-tui" --capabilities "$cc_dir/caps.json" 2>&1)"
[[ "$out" == *"check-daemon-capabilities: PASS:"* && -f "$cc_cache" ]] || fail "cold probe failed" "$out"
[[ "$(count_lines "$cc_log")" == 1 ]] || fail "expected 1 cold probe, got $(count_lines "$cc_log")"

# Warm unchanged rerun hits probe cache with 0 daemon startups.
out="$(CMUX_DAEMON_CAPABILITIES_PROBE_CACHE="$cc_cache" \
  bash "$cc_dir/scripts/cmux-next/check-daemon-capabilities.sh" \
    --binary "$cc_dir/fake-cmux-tui" --capabilities "$cc_dir/caps.json" 2>&1)"
[[ "$out" == *"check-daemon-capabilities: cached PASS"* ]] || fail "warm probe did not hit cache" "$out"
[[ "$(count_lines "$cc_log")" == 1 ]] || fail "warm probe started daemon (count=$(count_lines "$cc_log"))"

# Capabilities JSON change invalidates probe cache.
cat > "$cc_dir/caps.json" <<'JSON'
{"required": ["cap-a", "cap-b"], "optional": [], "unservedByBundledDaemon": []}
JSON
out="$(CMUX_DAEMON_CAPABILITIES_PROBE_CACHE="$cc_cache" \
  bash "$cc_dir/scripts/cmux-next/check-daemon-capabilities.sh" \
    --binary "$cc_dir/fake-cmux-tui" --capabilities "$cc_dir/caps.json" 2>&1)"
[[ "$out" == *"check-daemon-capabilities: PASS:"* && "$(count_lines "$cc_log")" == 2 ]] \
  || fail "capabilities edit did not invalidate probe cache" "$out"

# Binary change that drops a required capability invalidates cache, fails, and clears probe cache.
sed 's/^# CAPS=.*/# CAPS=cap-a/' "$cc_dir/fake-cmux-tui" > "$cc_dir/fake-cmux-tui.new"
mv "$cc_dir/fake-cmux-tui.new" "$cc_dir/fake-cmux-tui"
chmod 755 "$cc_dir/fake-cmux-tui"
set +e
out="$(CMUX_DAEMON_CAPABILITIES_PROBE_CACHE="$cc_cache" \
  bash "$cc_dir/scripts/cmux-next/check-daemon-capabilities.sh" \
    --binary "$cc_dir/fake-cmux-tui" --capabilities "$cc_dir/caps.json" 2>&1)"
rc=$?
set -e
[[ "$rc" != 0 && ! -e "$cc_cache" && "$(count_lines "$cc_log")" == 3 ]] \
  || fail "failing probe did not fail or clear probe cache (rc=$rc)" "$out"

echo "ok check-daemon-capabilities.sh warm probe cache"

# ---------------------------------------------------------------------------
# 3. bundle-acpmux.sh preserves symlink + acpmux.version mtime/inode
# ---------------------------------------------------------------------------
ac_dir="$TMP/acpmux"
mkdir -p "$ac_dir/repo/scripts/cmux-next" "$ac_dir/build/cmux.app/Contents/Resources/bin"
cp "$ROOT/scripts/cmux-next/bundle-acpmux.sh" "$ac_dir/repo/scripts/cmux-next/"
printf 'commit=1111111\nsource=tree-hosted\n' > "$ac_dir/build/cmux.app/Contents/Resources/bin/cmux-tui.version"
printf '#!/bin/sh\necho bridge\n' > "$ac_dir/bridge"
chmod 755 "$ac_dir/bridge"

run_acpmux() {
  TARGET_BUILD_DIR="$ac_dir/build" \
    UNLOCALIZED_RESOURCES_FOLDER_PATH="cmux.app/Contents/Resources" \
    SRCROOT="$ac_dir/repo" \
    CMUX_NEXT_CLOUD_V2_BRIDGE_BIN="$ac_dir/bridge" \
    bash "$ac_dir/repo/scripts/cmux-next/bundle-acpmux.sh" 2>&1
}

out="$(run_acpmux)"
ver_file="$ac_dir/build/cmux.app/Contents/Resources/bin/acpmux.version"
[[ -L "$ac_dir/build/cmux.app/Contents/Resources/bin/acpmux" && -f "$ver_file" ]] || fail "acpmux cold run failed" "$out"
ver_ino="$(inode_of "$ver_file")"

# Warm unchanged rerun does not rewrite acpmux.version (verified read-only + inode).
chmod a-w "$ver_file"
out="$(run_acpmux)"
[[ "$(inode_of "$ver_file")" == "$ver_ino" ]] || fail "acpmux warm run replaced acpmux.version" "$out"
chmod u+w "$ver_file"

# Updating cmux-tui.version updates acpmux.version cleanly.
printf 'commit=2222222\nsource=tree-hosted\n' > "$ac_dir/build/cmux.app/Contents/Resources/bin/cmux-tui.version"
out="$(run_acpmux)"
grep -q '^commit=2222222$' "$ver_file" || fail "acpmux.version did not update on commit change" "$(cat "$ver_file")"

echo "ok bundle-acpmux.sh mtime preservation"

# ---------------------------------------------------------------------------
# 4. build-cloud-v2-bridge.sh batched source_key + parallel universal build
# ---------------------------------------------------------------------------
br_dir="$TMP/bridge"
mkdir -p "$br_dir/repo/scripts/cmux-next" \
         "$br_dir/repo/cloud-ts/apps/cmux-bridge/src" \
         "$br_dir/repo/cloud-ts/packages/protocol/src" \
         "$br_dir/repo/cloud-ts/packages/client/src" \
         "$br_dir/stubs"
cp "$ROOT/scripts/cmux-next/build-cloud-v2-bridge.sh" "$br_dir/repo/scripts/cmux-next/"
printf 'export const v = 1;\n' > "$br_dir/repo/cloud-ts/apps/cmux-bridge/src/main.ts"
printf 'export const p = 1;\n' > "$br_dir/repo/cloud-ts/packages/protocol/src/proto.ts"
printf '{}\n' > "$br_dir/repo/cloud-ts/tsconfig.json"

cat > "$br_dir/stubs/bun" <<'SH'
#!/bin/sh
set -eu
target="host"
out=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    --target=*) target="${1#--target=}"; shift ;;
    --outfile) out="$2"; shift 2 ;;
    *) shift ;;
  esac
done
printf 'slice:%s\n' "$target" > "$out"
SH
cat > "$br_dir/stubs/lipo" <<'SH'
#!/bin/sh
set -eu
out=""
inputs=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    -create) shift ;;
    -output) out="$2"; shift 2 ;;
    *) inputs="$inputs $1"; shift ;;
  esac
done
: > "$out"
for f in $inputs; do cat "$f" >> "$out"; done
SH
chmod 755 "$br_dir/stubs/bun" "$br_dir/stubs/lipo"

out="$(PATH="$br_dir/stubs:/usr/bin:/bin" ARCHS="arm64 x86_64" \
  sh "$br_dir/repo/scripts/cmux-next/build-cloud-v2-bridge.sh" 2>&1)"
[[ "$out" == *"cloud v2 bridge built"* ]] || fail "universal bridge build failed" "$out"
out="$(PATH="$br_dir/stubs:/usr/bin:/bin" ARCHS="arm64 x86_64" \
  sh "$br_dir/repo/scripts/cmux-next/build-cloud-v2-bridge.sh" --verify 2>&1)"
[[ "$out" == *"cloud v2 bridge is current"* ]] || fail "universal bridge verify failed" "$out"
printf 'export const p = 2;\n' > "$br_dir/repo/cloud-ts/packages/protocol/src/proto.ts"
if PATH="$br_dir/stubs:/usr/bin:/bin" ARCHS="arm64 x86_64" \
  sh "$br_dir/repo/scripts/cmux-next/build-cloud-v2-bridge.sh" --verify >/dev/null 2>&1; then
  fail "batched source_key did not detect protocol/src/proto.ts edit"
fi

echo "ok build-cloud-v2-bridge.sh batched key + parallel universal"
echo "PASS: bundle-cmux-tui, daemon capabilities, acpmux, and cloud-v2-bridge warm caches"
