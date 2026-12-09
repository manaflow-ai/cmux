set -eu
payload=$1
cp "$payload/fork_runner_routing.py" tests/
for guard in test_nightly_owned_minis_only.py test_publish_app_token_workflow.py; do
    cp "$payload/guards/$guard" tests/
done
result=0
for layout in candidate base; do
    if [ "$layout" = base ]; then
        cp "$payload/base/nightly.yml" .github/workflows/nightly.yml
        cp "$payload/base/runners.json" .github/runners.json
        cp "$payload/base/test_nightly_trusted_routing.py" tests/
    fi
    for guard in test_nightly_owned_minis_only.py test_publish_app_token_workflow.py; do
        echo "--- $layout: $guard ---"
        python3 -B "tests/$guard" || result=1
    done
done
exit "$result"
