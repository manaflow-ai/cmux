#!/usr/bin/env bash
# workflow-alias-reds.sh BASE_SHA_OR_FILE [TEST_FILE...]: the reds an aliasing change to .github/workflows/cmux-next.yml causes.
# Runs the same test set twice, once on this head and once with BASE_SHA's cmux-next.yml, and prints the reds only the
# head has. Both runs are the same full set, so test-order effects show on both sides. Default set: every test that
# names cmux-next.yml.
# Run: cmux-ci test --route fleet -- "set -o pipefail; bash scripts/measure/workflow-alias-reds.sh BASE_SHA"
set -o pipefail
base="${1:?usage: workflow-alias-reds.sh BASE_SHA [TEST_FILE...]}"; shift
V=$(mktemp -d)/v
"$(python3 -c 'import os, sys; print(os.path.realpath(sys.executable))')" -m venv "$V" && "$V/bin/pip" install -q pytest pyyaml pytest-xdist || exit 3
if [ $# -gt 0 ]; then T="$*"; else
  T=$(grep -l -E "cmux-next\.yml|repeated_scalars|workflow_file_size" tests/test_*.py | grep -v -E "test_check_ghostty_zig_workflows|test_nightly_next_supersede")
fi
run() { "$V/bin/python" -m pytest -q -n 8 -p no:cacheprovider -rf $T > "$1.out" 2>&1; grep -E "^FAILED " "$1.out" | sed 's/^FAILED //; s/ - .*//' | sort -u > "$1.fail"; }
W=$(mktemp -d)
run "$W/head"
echo "head reds: $(wc -l < "$W/head.fail")"
cp .github/workflows/cmux-next.yml "$W/head.yml"
if [ -f "$base" ]; then cp "$base" .github/workflows/cmux-next.yml; else git show "$base:.github/workflows/cmux-next.yml" > .github/workflows/cmux-next.yml || exit 3; fi
run "$W/base"
cp "$W/head.yml" .github/workflows/cmux-next.yml
echo "base reds: $(wc -l < "$W/base.fail")"
comm -23 "$W/head.fail" "$W/base.fail" > "$W/ours.fail"
echo "reds this change causes: $(wc -l < "$W/ours.fail")"
cat "$W/ours.fail"
grep -E "^E " "$W/head.out" | sort | uniq -c | sort -rn | head -10
test ! -s "$W/ours.fail"
