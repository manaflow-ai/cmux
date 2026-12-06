for t in test_ci_api_call_log_bootstrap test_ci_cargo_delta_matched_entry test_ci_change_areas test_ci_checkout_lean test_ci_cmux_ci_client_guarded test_base_red_excuse test_run_checks_concurrently; do
  echo "=== $t"; timeout 600 python3 tests/$t.py > /tmp/bwt.log 2>&1; echo "exit $?"
  grep -E "^(FAIL|ERROR):|Error|^Ran|^OK|^FAILED|^  " /tmp/bwt.log | head -40
done
