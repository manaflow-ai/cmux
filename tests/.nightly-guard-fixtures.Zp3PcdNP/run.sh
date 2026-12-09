set -eu
payload=$1
cp "$payload"/guards/*.py tests/
run_guards() {
    result=0
    for guard in "$payload"/guards/*.py; do
        echo "--- $1: ${guard##*/} ---"
        python3 -IB "tests/${guard##*/}" || result=1
    done
    return "$result"
}
candidate_result=0
run_guards candidate || candidate_result=$?
cp "$payload/base/nightly.yml" .github/workflows/nightly.yml
cp "$payload/base/runners.json" .github/runners.json
cp "$payload/base/test_nightly_trusted_routing.py" tests/
base_result=0
run_guards base || base_result=$?
exit "$((candidate_result || base_result))"
