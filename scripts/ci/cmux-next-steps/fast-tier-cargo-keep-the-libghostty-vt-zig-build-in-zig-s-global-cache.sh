#!/usr/bin/env bash
# cmux-next.yml fast-tier-cargo: "Keep the libghostty-vt zig build in Zig's global cache".
# Moved out of the workflow to keep cmux-next.yml under its size budget (tests/test_ci_workflow_file_size.py);
# the step's env: still sets every input, and the step runs it with `bash -e` as GitHub's default `bash -e {0}`
# ran the inline block.
set -euo pipefail
env_out="$("${CMUX_ZIG:-zig}" env)"
if [[ "${env_out:0:1}" == "{" ]]; then
  dir="$(python3 -I -c 'import json,sys; print(json.load(sys.stdin)["global_cache_dir"])' < <(printf '%s\n' "$env_out"))"
else
  dir="$(sed -n 's/^[[:space:]]*\.global_cache_dir = "\(.*\)",$/\1/p' < <(printf '%s\n' "$env_out"))"
fi
[[ -n "$dir" ]]
echo "ZIG_LOCAL_CACHE_DIR=$dir" >> "$GITHUB_ENV"
echo "libghostty-vt's zig build caches in $dir"
