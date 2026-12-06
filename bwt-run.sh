rc=0
for t in test_ci_api_call_log_bootstrap test_ci_cargo_delta_matched_entry test_ci_checkout_lean test_ci_cmux_ci_client_guarded test_run_checks_concurrently test_ci_change_areas test_base_red_excuse test_app_ffi_release_workflow; do
  echo "=== $t"; s=$(date +%s); timeout 1500 python3 tests/$t.py > /tmp/bwt.log 2>&1; e=$?; echo "exit $e in $(( $(date +%s)-s ))s"; [ $e = 0 ] || rc=1
  grep -E "^(FAIL|ERROR)|Error|^Ran|^OK|^FAILED|tests failed|^  \.github|^  [a-z]" /tmp/bwt.log | head -40
done
exit $rc
