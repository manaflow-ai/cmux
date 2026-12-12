set -o pipefail
python3 -m pytest -q -p no:cacheprovider -x -n auto tests/test_ci_pr_reads_pool.py tests/test_ci_same_tree_status_pool_tokens.py tests/test_cmux_next_same_tree_status_never_silent.py tests/test_cmux_next_checkout_retry.py tests/test_cancel_superseded_pr_runs.py tests/test_ci_pr_dispatch_pool.py tests/test_gh_budget_wait.py 2>&1 | tail -40
