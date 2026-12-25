#!/usr/bin/env bash
# Offline RC replay. Set CMUX_TEST_INSTALLER_BASH to a Bash 3.2 executable
# on Linux to exercise macOS EXIT trap semantics.
set -euo pipefail
cd "$(dirname "$0")/.."
python3 tests/test_release_pipeline_chaos.py -v \
  ReleasePipelineChaosTests.test_rc_helper_checkout_populated_index \
  ReleasePipelineChaosTests.test_chaos_01_universal_json_commit_indirection \
  ReleasePipelineChaosTests.test_rc_before_checkpoint_cannot_resume_at_sign
python3 tests/test_release_rc_helpers.py -v ReleaseRcHelpers.test_release_packaging_admission
python3 tests/test_release_presign_checkpoint.py -v \
  ReleasePresignCheckpointTests.test_compiled_checkpoint_does_not_bypass_install_or_release_gates

"${CMUX_TEST_INSTALLER_BASH:-/bin/bash}" --version | sed -n '1p'
log="$(mktemp "${TMPDIR:-/tmp}/release-installer.XXXXXX")"
trap 'rm -f "$log"' EXIT
if ! bash tests/test_install_cmux_tui_client.sh --release-only >"$log" 2>&1; then
  cat "$log" >&2
  exit 1
fi
sed -n 's/^error: cmux-tui-/Expected rejection: cmux-tui-/p; /^PASS: release reuse/p' "$log"
