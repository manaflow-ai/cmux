set -o pipefail
bash tests/test_ci_self_hosted_guard.sh > /tmp/guard.log 2>&1; echo "guard exit $?"; grep -E "FAIL" /tmp/guard.log | head -20
python3 -m pytest -q -p no:cacheprovider tests/test_ci_*.py tests/test_owned_label_checkouts_use_mirror.py tests/test_runner_label_policy.py 2>&1 | tail -40
