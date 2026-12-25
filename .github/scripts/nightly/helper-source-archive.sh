#!/usr/bin/env bash
# nightly.yml: "Build the cmux-next source archive". Moved out of the workflow
# to keep nightly.yml under its size budget (tests/test_workflow_file_size.py);
# the step env still sets every input.
#
# Reuses the runner's already-populated ZIG_GLOBAL_CACHE_DIR when set (falling
# back to $HOME/.cache/zig only when unset) so cached Ghostty and ghostty-next
# Zig package archives are not re-fetched.
#
# Blocking: any fetch, collect, verify, or reproducibility failure fails the
# job so no nightly-next ships without its Ghostty license tree. Fetch/network
# failures emit a distinct error annotation instead of license-pin instructions.
set -euo pipefail

export ZIG_GLOBAL_CACHE_DIR="${ZIG_GLOBAL_CACHE_DIR:-$HOME/.cache/zig}"

log="$(mktemp "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/cmux-source-archive.XXXXXX")"
trap 'rm -f "$log"' EXIT

status=0
set +e
./scripts/cmux-next/build-ghostty-source-archive.sh "$RUNNER_TEMP/source-archive" 2>&1 | tee "$log"
status=${PIPESTATUS[0]}
set -e

if [[ "$status" -ne 0 ]]; then
  if grep -Eq \
    'Ghostty archive phase: [A-Za-z0-9_.-]+\.fetch seconds=[0-9]+ status=[1-9]|zig build --fetch=all .* failed|server connection failed:|unable to connect to server:|ConnectionRefused|ConnectionResetByPeer|UnknownHostName|TlsInitializationFailed|TemporaryNameServerFailure|seed: .*could not (be )?download|zig-packages-r2: .*exhausted' \
    "$log"; then
    echo "::error title=cmux-next source archive fetch failed::Zig package fetch failed (network/connection or package mirror error while populating ZIG_GLOBAL_CACHE_DIR=$ZIG_GLOBAL_CACHE_DIR). Check the fetch/connection errors in the log above rather than license pins; retry or verify the runner Zig cache and package mirror."
  else
    echo "::error title=cmux-next source archive failed::If the log names a Ghostty package without a license file, review its upstream license and pin the text in cmux-tui/build-support/notices/ghostty/pinned-licenses/MANIFEST.json (update PINNED_MANIFEST_SHA256 in collect-ghostty-licenses.py). nightly-next does not ship without the Ghostty license tree."
  fi
  exit "$status"
fi
