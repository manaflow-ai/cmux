#!/usr/bin/env bash
# Runs the tests that read cmux-next.yml on this head, then reruns its reds with the base's workflows; prints reds this change causes.
set -o pipefail
V=$(mktemp -d)/v
"$(python3 -c 'import os, sys; print(os.path.realpath(sys.executable))')" -m venv "$V" && "$V/bin/pip" install -q pytest pyyaml pytest-xdist || exit 3
T=$(grep -l -E "cmux-next\.yml|repeated_scalars|workflow_file_size" tests/test_*.py | grep -v -E "test_check_ghostty_zig_workflows|test_nightly_next_supersede")
"$V/bin/python" -m pytest -q -n 8 -p no:cacheprovider -rf $T > /tmp/head.out 2>&1
grep -E "^FAILED " /tmp/head.out | sed 's/^FAILED //; s/ - .*//' | sort -u > /tmp/head.fail
echo "head reds: $(wc -l < /tmp/head.fail)"
git checkout -q "${1:?usage: workflow-alias-reds.sh BASE_SHA}" -- .github/workflows/cmux-next.yml
"$V/bin/python" -m pytest -q -n 8 -p no:cacheprovider -rf $(cat /tmp/head.fail) > /tmp/base.out 2>&1
grep -E "^FAILED " /tmp/base.out | sed 's/^FAILED //; s/ - .*//' | sort -u > /tmp/base.fail
git checkout -q HEAD -- .github/workflows/cmux-next.yml
comm -23 /tmp/head.fail /tmp/base.fail > /tmp/ours.fail
echo "reds this change causes: $(wc -l < /tmp/ours.fail)"
cat /tmp/ours.fail
for t in $(cat /tmp/ours.fail); do grep -A25 "_ ${t##*::} _" /tmp/head.out | grep -E "^E " | head -3; done
test ! -s /tmp/ours.fail
