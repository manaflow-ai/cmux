set -o pipefail
python3 -m pytest -q tests/test_ci_fast_gates_runner.py tests/test_ci_linux_runs_on_no_variable.py tests/test_ci_same_repo_linux_owned_first.py tests/test_runs_on_labels.py tests/test_ci_single_host_fallbacks.py tests/test_cmux_next_fast_gates.py tests/test_fast_gates_sparse_covers_check_inputs.py 2>&1 | tail -40
python3 scripts/ci/one_linux_label.py --check; echo one_linux=$?
python3 scripts/ci/pr_router.py check; echo router_check=$?
python3 -I scripts/ci/check_reusable_workflow_permissions.py --workflows-dir .github/workflows; echo perms=$?
