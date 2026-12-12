#!/usr/bin/env bash
# check-release-compile.sh compiles Release by default and Debug with --debug (`cmux-ci compile-check --mac`
# without --release). A stub xcodebuild records the -configuration it gets.
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/../../.." && pwd)
TMP=$(mktemp -d /tmp/cmux-debug-config-test.XXXXXX); trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/bin" "$TMP/steptmp" "$TMP/dev"
cat > "$TMP/bin/xcodebuild" <<EOF
#!/bin/bash
if [[ "\$1" == "-version" ]]; then echo "Xcode 26.6"; exit 0; fi
for arg in "\$@"; do [[ "\$arg" == -resolvePackageDependencies ]] && exit 0; done
while [[ \$# -gt 0 ]]; do
  [[ "\$1" == -configuration ]] && printf '%s\n' "\$2" >> "$TMP/configs"
  shift
done
exit 0
EOF
chmod +x "$TMP/bin/xcodebuild"
run() {
  env -i CMUX_NEXT_RELEASE_FLEET_CAS=off PATH="$TMP/bin:/usr/bin:/bin" HOME="$TMP" TMPDIR="$TMP/steptmp" CMUX_CI_STEP_KEY=test-step \
    DEVELOPER_DIR="$TMP/dev" CMUX_XCODEBUILD_HEARTBEAT_SECONDS=1 \
    /bin/bash "$ROOT/scripts/cmux-next/check-release-compile.sh" "$@" >"$TMP/out" 2>&1
}
fail() { printf 'FAIL: %s\n' "$1"; cat "$TMP/out"; exit 1; }
run || fail "default run exited $?"
run --archs arm64 --debug || fail "--debug run exited $?"
[[ "$(sed -n 1p "$TMP/configs")" == Release ]] || fail "default configuration is not Release"
[[ "$(sed -n 2p "$TMP/configs")" == Debug ]] || fail "--debug did not compile Debug"
echo "release-compile-debug-config: ok"
