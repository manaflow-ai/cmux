"""cmux-next-ios-sim.sh overlaps UI simulator create+boot with launch/kit checks (hermetic)."""
import os
from pathlib import Path
import subprocess
import tempfile
import unittest

SCRIPT = Path(__file__).resolve().parents[1] / "scripts/ci/cmux-next-ios-sim.sh"


def extract_sim_preboot_ui_start(src: str) -> str:
    start = src.index("sim_preboot_ui_start() {")
    end = src.index("\n}\n", start) + 3
    return src[start:end]


class UiSimPrebootTests(unittest.TestCase):
    def test_wiring_order_and_cleanup_before_delete_loop(self):
        src = SCRIPT.read_text(encoding="utf-8")
        launch_join = src.index('if [[ -n "${launch_boot_pid:-}" ]]; then', src.index("# --- Simulator ---"))
        preboot_call = src.index('sim_preboot_ui_start "cmux-next-ios-sim-ui-', launch_join)
        launch_install = src.index('simctl install "$udid" "$app"', launch_join)
        ui_section = src.index("# --- UI tests (test ui=...) ---")
        ui_join = src.index('if [[ -n "${ui_boot_pid:-}" ]]; then', ui_section)
        ui_prime = src.index('sim_boot_appearance "$ui_udid" "UI test"', ui_join)
        self.assertLess(launch_join, preboot_call)
        self.assertLess(preboot_call, launch_install)
        self.assertLess(launch_install, ui_section)
        self.assertLess(ui_section, ui_join)
        self.assertLess(ui_join, ui_prime)

        cleanup_start = src.index("cleanup() {")
        cleanup_end = src.index("\n}\n", cleanup_start)
        cleanup_body = src[cleanup_start:cleanup_end]
        stop_ui = cleanup_body.index('if [[ -n "${ui_boot_pid:-}" ]]; then')
        delete_loop = cleanup_body.index('for d in "${test_udid:-}" "${ui_udid:-}" "${perf_udid:-}"; do')
        self.assertLess(stop_ui, delete_loop)

    def test_listperf_ffi_copy_uses_apfs_clone_with_fallback(self):
        src = SCRIPT.read_text(encoding="utf-8")
        self.assertIn('cp -c -R "$ffi_xcf" "$base_src/$ffi_xcf"', src)

    def _run_harness(self, mode: str) -> subprocess.CompletedProcess:
        src = SCRIPT.read_text(encoding="utf-8")
        fn = extract_sim_preboot_ui_start(src)
        with tempfile.TemporaryDirectory(prefix="ios-sim-ui-preboot-") as tmp:
            root = Path(tmp)
            harness = root / "harness.sh"
            harness.write_text(
                f"""#!/usr/bin/env bash
set -euo pipefail
work="{root}"
mode="{mode}"
calls="$work/calls.log"
ui_boot_pid=""
ui_udid=""
CMUX_CI_STEP_KEY="step-42"

sim_create() {{
  printf 'sim_create:%s:%s:%s:warm=%s\\n' "$1" "$2" "$3" "${{CMUX_CI_SIM_WARM_OK:-}}" >>"$calls"
  if [[ "$mode" == create_fail ]]; then
    echo "SIMWARM_MISS simulated create error" >&2
    return 1
  fi
  if [[ "$mode" == slow_cancel ]]; then
    sleep 5
    echo "UI-NEVER"
    return 0
  fi
  echo "UI-SIM-1234"
}}

sim_boot_and_wait() {{
  printf 'sim_boot_and_wait:%s\\n' "$1" >>"$calls"
  if [[ "$mode" == boot_fail ]]; then
    echo "simulated boot failure" >&2
    return 1
  fi
  if [[ "$mode" == cancel_after_create ]]; then
    sleep 5
  fi
}}

sim_delete_named() {{
  printf 'sim_delete_named:%s\\n' "$1" >>"$calls"
}}

{fn}

if [[ "$mode" == ok || "$mode" == create_fail || "$mode" == boot_fail ]]; then
  sim_preboot_ui_start "cmux-next-ios-sim-ui-step-42" "iPhone-17" "iOS-26-5" "$work"
  ui_boot_rc=0
  wait "$ui_boot_pid" || ui_boot_rc=$?
  ui_boot_pid=""
  [[ ! -s "$work/ui-sim-boot.log" ]] || cat "$work/ui-sim-boot.log" >&2
  if [[ -z "${{ui_udid:-}}" && -s "$work/ui-sim-udid" ]]; then
    ui_udid="$(cat "$work/ui-sim-udid")"
  fi
  if [[ -z "${{ui_udid:-}}" ]]; then
    mode=fallback_ok
    ui_udid="$(CMUX_CI_SIM_WARM_OK=1 sim_create "cmux-next-ios-sim-ui-step-42" "iPhone-17" "iOS-26-5")"
  fi
  printf 'RESULT udid=%s rc=%s\\n' "$ui_udid" "$ui_boot_rc"
elif [[ "$mode" == cancel_after_create || "$mode" == slow_cancel ]]; then
  sim_preboot_ui_start "cmux-next-ios-sim-ui-step-42" "iPhone-17" "iOS-26-5" "$work"
  if [[ "$mode" == cancel_after_create ]]; then
    for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
      [[ -s "$work/ui-sim-udid" ]] && break
      sleep 0.05
    done
  else
    sleep 0.1
  fi
  pkill -P "$ui_boot_pid" 2>/dev/null || true
  kill "$ui_boot_pid" 2>/dev/null || true
  wait "$ui_boot_pid" 2>/dev/null || true
  ui_boot_pid=""
  if [[ -z "${{ui_udid:-}}" && -s "$work/ui-sim-udid" ]]; then
    ui_udid="$(cat "$work/ui-sim-udid")"
  elif [[ -z "${{ui_udid:-}}" && -n "${{CMUX_CI_STEP_KEY:-}}" ]]; then
    sim_delete_named "cmux-next-ios-sim-ui-${{CMUX_CI_STEP_KEY}}"
  fi
  printf 'CLEANUP ui_udid=%s\\n' "$ui_udid"
fi
cat "$calls"
""",
                encoding="utf-8",
            )
            return subprocess.run(
                ["bash", str(harness)],
                text=True,
                capture_output=True,
                timeout=15,
            )

    def test_preboot_succeeds_without_duplicate_create(self):
        run = self._run_harness("ok")
        self.assertEqual(run.returncode, 0, run.stderr)
        self.assertIn("RESULT udid=UI-SIM-1234 rc=0", run.stdout)
        self.assertEqual(run.stdout.count("sim_create:"), 1)
        self.assertIn("warm=1", run.stdout)
        self.assertIn("sim_boot_and_wait:UI-SIM-1234", run.stdout)

    def test_preboot_create_failure_falls_back_cleanly(self):
        run = self._run_harness("create_fail")
        self.assertEqual(run.returncode, 0, run.stderr)
        self.assertIn("RESULT udid=UI-SIM-1234 rc=1", run.stdout)
        self.assertEqual(run.stdout.count("sim_create:"), 2)
        self.assertIn("SIMWARM_MISS simulated create error", run.stderr)

    def test_preboot_boot_failure_preserves_udid_for_sync_boot(self):
        run = self._run_harness("boot_fail")
        self.assertEqual(run.returncode, 0, run.stderr)
        self.assertIn("RESULT udid=UI-SIM-1234 rc=1", run.stdout)
        self.assertEqual(run.stdout.count("sim_create:"), 1)
        self.assertIn("simulated boot failure", run.stderr)

    def test_cleanup_recovers_udid_when_cancelled_during_boot(self):
        run = self._run_harness("cancel_after_create")
        self.assertEqual(run.returncode, 0, run.stderr)
        self.assertIn("CLEANUP ui_udid=UI-SIM-1234", run.stdout)

    def test_cleanup_deletes_by_step_name_when_cancelled_mid_create(self):
        run = self._run_harness("slow_cancel")
        self.assertEqual(run.returncode, 0, run.stderr)
        self.assertIn("CLEANUP ui_udid=", run.stdout)
        self.assertIn("sim_delete_named:cmux-next-ios-sim-ui-step-42", run.stdout)

    def test_kit_run_defers_ui_preboot_until_after_kit_simulator_deleted(self):
        src = SCRIPT.read_text(encoding="utf-8")
        launch_join = src.index('if [[ -n "${launch_boot_pid:-}" ]]; then', src.index("# --- Simulator ---"))
        launch_install = src.index('simctl install "$udid" "$app"', launch_join)
        launch_block = src[launch_join:launch_install]
        self.assertIn("if [[ $run_kit -eq 0 && $((${#ui_suites[@]} + ${#ui_cold[@]})) -gt 0", launch_block)

        kit_section = src.index("# --- Tests ---")
        ui_section = src.index("# --- UI tests (test ui=...) ---")
        kit_block = src[kit_section:ui_section]
        del_kit = kit_block.index('xcrun simctl delete "$test_udid"')
        deferred_preboot = kit_block.index('sim_preboot_ui_start "cmux-next-ios-sim-ui-', del_kit)
        kit_logs = kit_block.index('keep_test_logs "$work/test.log" "$work/kit.xcresult" kit', deferred_preboot)
        self.assertLess(del_kit, deferred_preboot)
        self.assertLess(deferred_preboot, kit_logs)

    def test_keep_test_logs_runs_xcresulttool_queries_concurrently(self):
        src = SCRIPT.read_text(encoding="utf-8")
        start = src.index("keep_test_logs() {")
        end = src.index("\n}\n", start) + 3
        fn_src = src[start:end]

        with tempfile.TemporaryDirectory(prefix="ios-sim-keep-logs-") as td:
            root = Path(td)
            bin_dir = root / "bin"
            bin_dir.mkdir()
            out_dir = root / "out"
            out_dir.mkdir()
            barrier_dir = root / "barrier"
            barrier_dir.mkdir()
            summary = root / "summary.md"
            summary.write_text("", encoding="utf-8")
            log_file = root / "test.log"
            log_file.write_text("attach first frame: 12ms\n", encoding="utf-8")

            # Deterministic 4-way barrier: all 4 xcresulttool subcommands must enter before any exits.
            fake_xcrun = bin_dir / "xcrun"
            fake_xcrun.write_text(
                f"""#!/usr/bin/env python3
import json, os, pathlib, sys, time
args = sys.argv[1:]
kind = args[2] if len(args) > 2 else "unknown"
if kind == "test-results" and len(args) > 3:
    kind = args[3]
bdir = pathlib.Path({str(barrier_dir)!r})
(bdir / f"{{kind}}.entered").write_text("1", encoding="utf-8")
deadline = time.monotonic() + 8.0
while len(list(bdir.glob("*.entered"))) < 4 and time.monotonic() < deadline:
    time.sleep(0.02)
if len(list(bdir.glob("*.entered"))) < 4:
    sys.stderr.write(f"barrier timeout for {{kind}}: {{sorted(p.name for p in bdir.glob('*.entered'))}}\\n")
    sys.exit(2)
if kind == "log":
    print("attach first frame: 12ms")
elif kind == "tests":
    print(json.dumps({{"testNodes": [{{"name": "Suite", "nodeType": "Test Suite", "children": [
        {{"name": "testBoom", "nodeType": "Test Case", "result": "Failed", "children": [
            {{"nodeType": "Failure Message", "name": "boom"}}
        ]}}
    ]}}]}}))
elif kind == "summary":
    print(json.dumps({{"passedTests": 3, "failedTests": 1, "skippedTests": 0}}))
elif kind == "attachments":
    idx = args.index("--output-path") + 1
    pathlib.Path(args[idx]).joinpath("manifest.json").write_text("[]", encoding="utf-8")
""",
                encoding="utf-8",
            )
            fake_xcrun.chmod(0o755)
            harness = (
                "set -euo pipefail\n"
                f"out={str(out_dir)!r}\n"
                f"summary={str(summary)!r}\n"
                + fn_src
                + f"\nkeep_test_logs {str(log_file)!r} {str(root / 'fake.xcresult')!r} kit\n"
            )
            env = {**os.environ, "PATH": f"{bin_dir}{os.pathsep}{os.environ.get('PATH', '')}"}
            res = subprocess.run(["bash", "-c", harness], env=env, capture_output=True, text=True, timeout=15, check=False)
            self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
            self.assertEqual(len(list(barrier_dir.glob("*.entered"))), 4)
            self.assertEqual((out_dir / "kit-tests-counts.txt").read_text(encoding="utf-8").strip(), "passed 3, failed 1, skipped 0")
            self.assertIn("FAILED: Suite / testBoom", (out_dir / "kit-tests-failures.txt").read_text(encoding="utf-8"))
            self.assertTrue((out_dir / "kit-attachments" / "manifest.json").is_file())


if __name__ == "__main__":
    unittest.main()
