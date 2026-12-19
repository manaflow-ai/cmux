#!/usr/bin/env bash
# check-release-compile.sh called directly (a workflow, `cmux-ci run --script`) on a host wired to the fleet
# compile cache goes through release-compile-fleet-cas.sh with its own flags and path; on a host with no
# node it builds as before; the wrapper's own call back does not loop. Stub wrapper, bound socket.
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/../../.." && pwd)
TMP=$(cd "$(mktemp -d "${TMPDIR:-/tmp}/cmux-release-cas-route.XXXXXX")" && pwd -P)
SOCKDIR=$(mktemp -d /tmp/rccr.XXXXXX)
trap 'rm -rf "$TMP" "$SOCKDIR"' EXIT
fail() { printf 'FAIL: %s\n' "$1"; cat "$TMP/out" 2>/dev/null || true; exit 1; }

mkdir -p "$TMP/bin" "$TMP/dev" "$TMP/steptmp" "$TMP/fleet" "$TMP/ws/scripts/cmux-next/lib"
cp -R "$ROOT/scripts/cmux-next/lib/." "$TMP/ws/scripts/cmux-next/lib/"
cp "$ROOT/scripts/cmux-next/check-release-compile.sh" "$TMP/ws/scripts/cmux-next/"
for f in release-derived-data-path.sh; do
  [[ ! -f "$ROOT/scripts/cmux-next/$f" ]] || cp "$ROOT/scripts/cmux-next/$f" "$TMP/ws/scripts/cmux-next/"
done
# Each run writes its own record (run N), so nothing is deleted between runs.
cat > "$TMP/ws/scripts/cmux-next/release-compile-fleet-cas.sh" <<STUB
#!/bin/bash
{ echo "mode=\${CMUX_NEXT_RELEASE_FLEET_CAS-}"; echo "routed=\${CMUX_NEXT_RELEASE_CAS_ROUTED-}"
  echo "flags<<"; printf '%s\n' "\${CMUX_NEXT_RELEASE_FLAGS-}"; echo ">>"; echo "args=\$*"; } > "$TMP/wrapper-called"
exit 0
STUB
chmod +x "$TMP/ws/scripts/cmux-next/release-compile-fleet-cas.sh"
cat > "$TMP/bin/xcodebuild" <<EOF
#!/bin/bash
if [[ "\$1" == "-version" ]]; then echo "Xcode 26.6"; exit 0; fi
echo called > "$TMP/xcodebuild-called"
exit 0
EOF
chmod +x "$TMP/bin/xcodebuild"
python3 -c 'import socket, sys; socket.socket(socket.AF_UNIX).bind(sys.argv[1])' "$SOCKDIR/s"
ln -s "$SOCKDIR/s" "$TMP/fleet/fleet-cas.sock"

n=0
run() {  # VAR=VALUE... -- ARGS...
  local envs=()
  while [[ "$1" != -- ]]; do envs+=("$1"); shift; done; shift
  n=$((n + 1))
  # Fresh record paths per run: the stubs write where WRAPPER_REC / XCB_REC point.
  : > "$TMP/wrapper-called"; : > "$TMP/xcodebuild-called"
  env -i PATH="$TMP/bin:/usr/bin:/bin" HOME="$TMP" TMPDIR="$TMP/steptmp" CMUX_CI_STEP_KEY=test-step \
    DEVELOPER_DIR="$TMP/dev" ${envs[@]+"${envs[@]}"} \
    /bin/bash "$TMP/ws/scripts/cmux-next/check-release-compile.sh" "$@" >"$TMP/out" 2>&1
}
# Empty record file = not called (a stub always writes at least one line).
called() { [[ -s "$TMP/$1" ]]; }

# Wired host, flags and a path: the wrapper gets both, read mode.
run FLEET_CAS_ROOT="$TMP/fleet" -- --archs x86_64 --nightly "$TMP/dd" || fail "wired run exited $?"
called wrapper-called || fail "a wired host did not route through release-compile-fleet-cas.sh"
! called xcodebuild-called || fail "a wired host compiled directly"
grep -qx 'mode=read' "$TMP/wrapper-called" || fail "mode is not read"
grep -qx -- "args=$TMP/dd" "$TMP/wrapper-called" || fail "the path did not reach the wrapper"
got=$(sed -n '/^flags<</,/^>>/p' "$TMP/wrapper-called" | grep -v -e '<<' -e '>>' | grep -v '^$' | tr '\n' ' ')
[[ "$got" == "--archs x86_64 --nightly " ]] || fail "flags did not reach the wrapper: $got"
# No path: the wrapper gets none.
run FLEET_CAS_ROOT="$TMP/fleet" -- || fail "wired run with no path exited $?"
grep -qx 'args=' "$TMP/wrapper-called" || fail "a path appeared from nowhere"
# The wrapper's own call back (routed) builds here.
run FLEET_CAS_ROOT="$TMP/fleet" CMUX_NEXT_RELEASE_CAS_ROUTED=1 -- "$TMP/dd" || true
! called wrapper-called || fail "the routed call looped back into the wrapper"
# Off: builds here.
run FLEET_CAS_ROOT="$TMP/fleet" CMUX_NEXT_RELEASE_FLEET_CAS=off -- "$TMP/dd" || true
! called wrapper-called || fail "off still routed"
# No node socket (an AWS Mac): builds here, as before.
run FLEET_CAS_ROOT="$TMP/none" -- "$TMP/dd" || true
! called wrapper-called || fail "a host with no fleet-cas node routed"
# The wrapper marks its call back, so the routed case above holds in a real run.
grep -q 'export CMUX_NEXT_RELEASE_CAS_ROUTED=1' "$ROOT/scripts/cmux-next/release-compile-fleet-cas.sh" \
  || fail "the wrapper does not mark its call back"
echo "release-compile-cas-routing: ok"
