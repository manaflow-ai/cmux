"""cmux-next-ios-sim.sh puts the simulator device set on the boot volume when the step's checkout is not on it.

A cloud Mac, 2026-11-17..21: its job root is the NVMe instance store /Volumes/ephemeral0. TCC refuses
CoreSimulatorService there (even root gets "Operation not permitted" listing the volume), so every
`simctl --set <checkout>/.build/ios-sim/sims create` failed EINVAL (NSPOSIXErrorDomain 22) and the host was
excluded while 23 simulator steps queued up to 14.6 h. A set under $TMPDIR (the boot volume) creates fine there.
"""
import os
from pathlib import Path
import subprocess
import tempfile
import unittest

SCRIPT = Path(__file__).resolve().parents[1] / "scripts/ci/cmux-next-ios-sim.sh"


def block():
    script = SCRIPT.read_text()
    start = script.index("# sim_create NAME DEVICE_TYPE RUNTIME [SET]")
    return script[start:script.index("# --- end sim_create", start)]


class SimSetVolumeTests(unittest.TestCase):
    def set_dir(self, work, mount):
        tmp = tempfile.mkdtemp(prefix="cmux-sim-set-")
        self.addCleanup(__import__("shutil").rmtree, tmp, True)
        harness = Path(tmp) / "h.sh"
        harness.write_text("set -euo pipefail\n" + block() + '\nsim_set_dir "$1" "$2"\n')
        env = {**os.environ, "CMUX_CI_SIM_SET_ROOT": tmp}
        r = subprocess.run(["bash", str(harness), work, mount], env=env, text=True, capture_output=True, timeout=20)
        self.assertEqual(r.returncode, 0, r.stderr)
        return r.stdout.strip(), tmp

    def test_a_checkout_on_the_boot_volume_keeps_its_set(self):
        work = tempfile.mkdtemp(prefix="cmux-sim-work-")
        self.addCleanup(__import__("shutil").rmtree, work, True)
        for mount in ("/", "/System/Volumes/Data"):
            got, _ = self.set_dir(work, mount)
            self.assertEqual(got, work + "/sims", mount)
            self.assertTrue(Path(got).is_dir())

    def test_a_checkout_on_another_volume_gets_a_set_on_the_boot_volume(self):
        got, root = self.set_dir("/Volumes/ephemeral0/cmux-ci/steps/x/src/.build/ios-sim", "/Volumes/ephemeral0")
        self.assertTrue(got.startswith(root + "/cmux-ios-sim-sims."), got)
        self.assertTrue(Path(got).is_dir(), "the set directory is made")
        other, _ = self.set_dir("/Volumes/ephemeral0/a/.build/ios-sim", "/Volumes/ephemeral0")
        self.assertNotEqual(got, other, "two steps never share one set")

    def test_the_step_uses_it_and_its_cleanup_removes_it(self):
        script = SCRIPT.read_text()
        self.assertIn('sims="$(sim_set_dir "$work" "$(df -P "$work" | awk \'NR==2 {print $6}\')")"', script)
        self.assertNotIn('sims="$work/sims"', script)
        self.assertIn('rm -rf "$sims"', script[script.index("cleanup() {"):])




def io_stage_block() -> str:
    text = SCRIPT.read_text(encoding="utf-8")
    return text[text.index("# --- sim_io_stage"):text.index("# --- end sim_io_stage")]


class SimIOStageTests(unittest.TestCase):
    def run_simctl_io(self, dest_mount, tmpdir_mount="/System/Volumes/Data", set_root_env=True, extra_flags=""):
        tmp = tempfile.mkdtemp(prefix="cmux-sim-io-test-")
        self.addCleanup(__import__("shutil").rmtree, tmp, True)
        fake_bin = Path(tmp) / "bin"
        fake_bin.mkdir()
        boot_stage = Path(tmp) / "boot-stage"
        boot_stage.mkdir()
        ext_out = Path(tmp) / "ext-out"
        ext_out.mkdir()
        dest = ext_out / "screens" / "launch.png"
        xcrun_log = Path(tmp) / "xcrun.log"

        dest.parent.mkdir(parents=True, exist_ok=True)
        fake_df = fake_bin / "df"
        fake_df.write_text(
            "#!/usr/bin/env bash\n"
            "p=\"${@: -1}\"\n"
            "echo 'Filesystem 512-blocks Used Available Capacity Mounted on'\n"
            "case \"$p\" in\n"
            f"  \"{ext_out}\"*)\n"
            f"    echo '/dev/disk5s1 100 50 50 50% {dest_mount}' ;;\n"
            f"  \"{boot_stage}\"*)\n"
            "    echo '/dev/disk3s5 100 50 50 50% /System/Volumes/Data' ;;\n"
            f"  \"{Path(tmp) / 'fake-tmp'}\"*)\n"
            f"    echo '/dev/disk5s1 100 50 50 50% {tmpdir_mount}' ;;\n"
            "  /tmp|/tmp/*|/private/tmp|/private/tmp/*)\n"
            "    echo '/dev/disk3s5 100 50 50 50% /System/Volumes/Data' ;;\n"
            "  *)\n"
            f"    echo '/dev/disk5s1 100 50 50 50% {tmpdir_mount}' ;;\n"
            "esac\n",
            encoding="utf-8",
        )
        fake_df.chmod(0o755)

        fake_xcrun = fake_bin / "xcrun"
        fake_xcrun.write_text(
            "#!/usr/bin/env bash\n"
            f"echo \"$*\" >> \"{xcrun_log}\"\n"
            "out=\"${@: -1}\"\n"
            "case \"$out\" in\n"
            f"  \"{ext_out}\"*)\n"
            f"    if [[ \"{dest_mount}\" != \"/\" && \"{dest_mount}\" != \"/System/Volumes/Data\" ]]; then\n"
            "      echo 'Underlying error (domain=NSPOSIXErrorDomain, code=1): Operation not permitted' >&2\n"
            "      exit 1\n"
            "    fi\n"
            "    ;;\n"
            "esac\n"
            "python3 -c 'import sys; open(sys.argv[1], \"wb\").write(b\"\\x89PNG\\r\\n\\x1a\\nFAKE\")' \"$out\"\n",
            encoding="utf-8",
        )
        fake_xcrun.chmod(0o755)

        fake_tmp = Path(tmp) / "fake-tmp"
        fake_tmp.mkdir()
        harness = Path(tmp) / "h.sh"
        harness.write_text(
            "set -euo pipefail\n"
            'sims="/tmp/fake-sims"\n'
            + io_stage_block()
            + f'\nsimctl io TEST-UDID screenshot {extra_flags}"$1"\n',
            encoding="utf-8",
        )
        env = {
            **os.environ,
            "PATH": f"{fake_bin}:{os.environ.get('PATH', '')}",
            "TMPDIR": str(fake_tmp),
        }
        if set_root_env:
            env["CMUX_CI_SIM_SET_ROOT"] = str(boot_stage)
        else:
            env.pop("CMUX_CI_SIM_SET_ROOT", None)
        r = subprocess.run(["bash", str(harness), str(dest)], env=env, text=True, capture_output=True, timeout=20)
        return r, dest, boot_stage, xcrun_log.read_text(encoding="utf-8") if xcrun_log.exists() else ""

    def test_off_boot_screenshot_stages_on_boot_volume_and_moves(self):
        r, dest, boot_stage, calls = self.run_simctl_io("/Volumes/ephemeral0", tmpdir_mount="/Volumes/ephemeral0")
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertTrue(dest.is_file(), "staged screenshot must be moved to dest")
        self.assertTrue(dest.read_bytes().startswith(b"\x89PNG\r\n\x1a\n"))
        self.assertIn(str(boot_stage) + "/cmux-sim-io.", calls)
        self.assertIn("capture.png", calls)
        self.assertNotIn(str(dest), calls, "xcrun simctl must never receive off-boot dest path")
        # Both sim_display probe and screenshot staging dir must be cleaned up.
        self.assertEqual(list(boot_stage.iterdir()), [])

    def test_boot_volume_screenshot_writes_directly(self):
        r, dest, boot_stage, calls = self.run_simctl_io("/System/Volumes/Data")
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertTrue(dest.is_file())
        self.assertIn(str(dest), calls)
        self.assertNotIn("cmux-sim-io.", calls)

    def test_record_video_sites_stage_on_off_boot_and_cleanup_removes_stage_dirs(self):
        script = SCRIPT.read_text(encoding="utf-8")
        self.assertIn("rec_stage_dir", script)
        self.assertIn("ui_video_stage_dir", script)
        cleanup = script[script.index("cleanup() {"):]
        self.assertIn('rm -rf "$rec_stage_dir"', cleanup)
        self.assertIn('rm -rf "$ui_video_stage_dir"', cleanup)

    def test_python_sim_io_stage_screenshot_and_record_video(self):
        import sys
        if str(SCRIPT.parent) not in sys.path:
            sys.path.insert(0, str(SCRIPT.parent))
        import sim_io_stage

        tmp = tempfile.mkdtemp(prefix="cmux-py-sim-io-")
        self.addCleanup(__import__("shutil").rmtree, tmp, True)
        boot_stage = Path(tmp) / "boot-stage"
        boot_stage.mkdir()
        shot_dest = Path(tmp) / "ext" / "shot.png"
        vid_dest = Path(tmp) / "ext" / "rec.mp4"
        seen = []

        orig_boot = sim_io_stage.path_on_boot_volume
        orig_popen = sim_io_stage.subprocess.Popen
        orig_env = os.environ.get("CMUX_CI_SIM_SET_ROOT")
        os.environ["CMUX_CI_SIM_SET_ROOT"] = str(boot_stage)
        try:
            sim_io_stage.path_on_boot_volume = lambda p: str(p).startswith(str(boot_stage))

            def fake_run(cmd):
                seen.append(cmd)
                Path(cmd[-1]).write_bytes(b"\x89PNG\r\n\x1a\nPAIR")
                return subprocess.CompletedProcess(cmd, 0, b"", b"")

            res = sim_io_stage.screenshot(["xcrun", "simctl", "--set", "/s"], "UDID1", shot_dest, run_fn=fake_run)
            self.assertEqual(res.returncode, 0)
            self.assertEqual(shot_dest.read_bytes(), b"\x89PNG\r\n\x1a\nPAIR")
            self.assertEqual(len(seen), 1)
            self.assertTrue(seen[0][-1].startswith(str(boot_stage) + "/cmux-sim-io-"), seen[0])
            self.assertTrue(seen[0][-1].endswith(".png"), seen[0])
            self.assertEqual(list(boot_stage.iterdir()), [])

            rec_cmds = []

            class FakeProc:
                def __init__(self, cmd, **kwargs):
                    rec_cmds.append(cmd)
                    Path(cmd[-1]).write_bytes(b"ftypmp42FAKE")

            sim_io_stage.subprocess.Popen = FakeProc
            proc, stage_dir, stage_path = sim_io_stage.record_start(
                ["xcrun", "simctl", "--set", "/s"], "UDID1", vid_dest, ("--codec", "h264", "--force")
            )
            self.assertIsNotNone(stage_dir)
            self.assertTrue(stage_path.startswith(str(boot_stage) + "/cmux-sim-rec-"), stage_path)
            self.assertTrue(rec_cmds[0][-1] == stage_path)
            sim_io_stage.record_finish(vid_dest, stage_dir, stage_path)
            self.assertEqual(vid_dest.read_bytes(), b"ftypmp42FAKE")
            self.assertEqual(list(boot_stage.iterdir()), [])
        finally:
            sim_io_stage.path_on_boot_volume = orig_boot
            sim_io_stage.subprocess.Popen = orig_popen
            if orig_env is None:
                os.environ.pop("CMUX_CI_SIM_SET_ROOT", None)
            else:
                os.environ["CMUX_CI_SIM_SET_ROOT"] = orig_env

    def test_all_ci_python_simctl_io_callers_use_sim_io_stage(self):
        for name in (
            "cmux_next_pair_e2e.py",
            "cmux_next_pair_start_on_send.py",
            "cmux_next_nightly_attach.py",
            "cmux_next_screen_sharing_proof.py",
        ):
            src = (SCRIPT.parent / name).read_text(encoding="utf-8")
            self.assertIn("import sim_io_stage", src, name)
            self.assertNotIn('"recordVideo"', src, f"{name} should route recordVideo through sim_io_stage")
            self.assertNotIn('"screenshot"', src, f"{name} should route screenshot through sim_io_stage")




def _run_one_parallel_case(item):
    cls_name, method_name = item
    case = globals()[cls_name](method_name)
    result = unittest.TestResult()
    case.run(result)
    return (
        result.testsRun,
        [(str(t), err) for t, err in result.failures],
        [(str(t), err) for t, err in result.errors],
        len(result.skipped),
        len(result.expectedFailures),
        len(result.unexpectedSuccesses),
    )


def _maybe_run_parallel() -> None:
    import concurrent.futures as _cf
    import multiprocessing as _mp
    import os as _os
    import sys as _sys
    import threading as _th
    import time as _time

    if (
        len(_sys.argv) != 1
        or _os.environ.get("CMUX_TEST_IOS_SIM_SET_VOLUME_SERIAL") == "1"
        or _th.active_count() != 1
        or _mp.current_process().daemon
        or not hasattr(_os, "fork")
    ):
        return
    loader = unittest.defaultTestLoader
    work = []
    for name, obj in list(globals().items()):
        if isinstance(obj, type) and issubclass(obj, unittest.TestCase) and obj is not unittest.TestCase:
            if obj.__module__ != __name__:
                continue
            for method in loader.getTestCaseNames(obj):
                work.append((name, method))
    workers = min(_os.cpu_count() or 1, 8, len(work))
    if workers <= 1 or len(work) < 4:
        return
    started = _time.monotonic()
    total_run = 0
    all_failures = []
    all_errors = []
    total_skipped = total_xfail = total_xpass = 0
    ctx = _mp.get_context("fork")
    with _cf.ProcessPoolExecutor(max_workers=workers, mp_context=ctx) as pool:
        for ran, fails, errs, sk, xf, xp in pool.map(_run_one_parallel_case, work):
            total_run += ran
            all_failures.extend(fails)
            all_errors.extend(errs)
            total_skipped += sk
            total_xfail += xf
            total_xpass += xp
    elapsed = _time.monotonic() - started
    out = _sys.stderr
    for desc, err in sorted(all_errors, key=lambda kv: kv[0]):
        out.write("=" * 70 + "\nERROR: " + desc + "\n" + "-" * 70 + "\n")
        out.write(err + ("" if err.endswith("\n") else "\n"))
    for desc, err in sorted(all_failures, key=lambda kv: kv[0]):
        out.write("=" * 70 + "\nFAIL: " + desc + "\n" + "-" * 70 + "\n")
        out.write(err + ("" if err.endswith("\n") else "\n"))
    out.write("-" * 70 + "\n")
    out.write(f"Ran {total_run} test{'' if total_run == 1 else 's'} in {elapsed:.3f}s\n\n")
    infos = []
    ok = not all_failures and not all_errors and not total_xpass
    out.write("OK" if ok else "FAILED")
    if all_failures:
        infos.append(f"failures={len(all_failures)}")
    if all_errors:
        infos.append(f"errors={len(all_errors)}")
    if total_skipped:
        infos.append(f"skipped={total_skipped}")
    if total_xfail:
        infos.append(f"expected failures={total_xfail}")
    if total_xpass:
        infos.append(f"unexpected successes={total_xpass}")
    if infos:
        out.write(f" ({', '.join(infos)})")
    out.write("\n")
    out.flush()
    _sys.exit(0 if ok else 1)


if __name__ == "__main__":
    _maybe_run_parallel()
    unittest.main()
