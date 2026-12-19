import subprocess, sys, yaml
for p in (".github/workflows/cmux-next.yml", ".github/workflows/cmux-next-dev-landing.yml"):
    yaml.safe_load(open(p))
print("yaml ok", flush=True)
r = subprocess.run(["bash", "-c", "command -v actionlint && actionlint .github/workflows/cmux-next.yml .github/workflows/cmux-next-dev-landing.yml"], capture_output=True, text=True)
print("actionlint rc", r.returncode, (r.stdout + r.stderr)[-1500:], flush=True)
tests = """test_ci_no_github_token_polling test_ci_routers_ratchet test_ci_runner_set test_cmux_next_checkout_retry
test_cmux_next_checks_workflow test_cmux_next_dev_cas_seed test_cmux_next_dev_landing_workflow
test_cmux_next_dev_release_import_out test_cmux_next_push_roots_on_nightly_jit test_cmux_next_route
test_dev_release_product_reuse test_workflow_file_size test_ci_workflow_file_size""".split()
fails = []
for t in tests:
    p = subprocess.run([sys.executable, f"tests/{t}.py"], capture_output=True, text=True)
    print(("PASS " if p.returncode == 0 else "FAIL ") + t, flush=True)
    if p.returncode:
        fails.append(t); print("\n".join((p.stdout + p.stderr).splitlines()[-8:]), flush=True)
print("fails:", fails)
sys.exit(1 if fails else 0)
