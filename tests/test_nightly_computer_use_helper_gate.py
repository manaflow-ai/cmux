#!/usr/bin/env python3
"""The nightly-next final publication gate refuses an app without the Computer Use helper.

2026-12-16: cmux#85807 broke the macOS-only cmux-computer-use crate. Nightly run 49876653763 logged
"screen-sharing-helper failed (status 101)" and only warned ("uses the app's in-process Screen Sharing
fallback"), and seven NIGHTLY builds (4983966561801..4987665376301, f5a96d9..f0fc2b5) shipped without
Contents/Library/cmux NIGHTLY Helper.app. Computer Use has no in-process fallback, so every display look on them
failed with computer_use_unavailable.

The helper BUILD stays non-blocking (cmux#59422, tests/test_nightly_component_fallbacks.py); publishing an app
without the helper is refused (scripts/ci/nightly-steps/publish-require-computer-use-helper.sh). refusal_reason is
what report-nightly-failure turns into the nightly failure issue.

Review follow-up to cmux-infra#9707: the check fails closed (a DMG that does not mount, no hdiutil, or nothing to
read refuses; it used to warn and publish), and the reason blames the helper build step only when this job
recorded that the build failed; otherwise it names what is known (the build exited 0, the app was recovered from
another run, or no build ran here).
"""
from __future__ import annotations

import hashlib
import os
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path
import multiprocessing
import sys
import threading
import time

ROOT = Path(__file__).resolve().parents[1]
CHECK = ROOT / "scripts/ci/nightly-steps/publish-require-computer-use-helper.sh"
GATE = ROOT / "scripts/ci/nightly-steps/publish-final-gate.sh"
STEP = "Bundle the OptChat Chief and the iPhone host"
JOB_URL = "https://github.com/o/r/actions/runs/7/job/11"


def make_app(root: Path, helper: bool, name: str = "cmux NIGHTLY") -> Path:
    app = root / "signed" / f"{name}.app"
    (app / "Contents/MacOS").mkdir(parents=True)
    if helper:
        exe = app / f"Contents/Library/{name} Helper.app/Contents/MacOS/cmux-screen-sharing"
        exe.parent.mkdir(parents=True)
        exe.write_bytes(b"\0")
        exe.chmod(0o755)
    return app


class ComputerUseHelperGate(unittest.TestCase):
    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory()
        self.tmp = Path(self._tmp.name)
        bin_dir = self.tmp / "bin"
        bin_dir.mkdir()
        # gh: the writer variable reads "mac"; the run's jobs list answers the helper build step's job url.
        gh = bin_dir / "gh"
        gh.write_text(
            "#!/usr/bin/env bash\n"
            'case "$*" in\n'
            f'  *actions/runs/7/jobs*) echo "{JOB_URL}#step:41:1" ;;\n'
            "  *actions/variables/NIGHTLY_NEXT_WRITER*) echo mac ;;\n"
            "  *) exit 1 ;;\n"
            "esac\n")
        gh.chmod(0o755)
        self.bin = bin_dir
        self.env = dict(os.environ, PATH=f"{bin_dir}:{os.environ['PATH']}", TRACK="nightly-next", WRITER_TOKEN="t",
                        RUNNER_TEMP=str(self.tmp), GITHUB_REPOSITORY="o/r", GITHUB_RUN_ID="7",
                        GITHUB_OUTPUT=str(self.tmp / "out"), GITHUB_STEP_SUMMARY=str(self.tmp / "sum"),
                        SOURCE="own", NIGHTLY_BUILD="4987665376301", BUILD_SHA="f0fc2b5",
                        WRITER_READ_BACKOFF_SECONDS="0", PUBLISH_TOOLING=str(ROOT / "scripts"),
                        NIGHTLY_OUT=str(self.tmp / "nightly-out"))
        self.env.pop("NIGHTLY_NEXT_SWITCH_READER", None)

    def tearDown(self) -> None:
        self._tmp.cleanup()

    def check(self, app: Path | None) -> subprocess.CompletedProcess:
        env = dict(self.env)
        if app is None:
            env.pop("CHANNEL_APP_PATH", None)
        else:
            env["CHANNEL_APP_PATH"] = str(app)
        return subprocess.run(["bash", str(CHECK)], env=env, cwd=self.tmp, capture_output=True, text=True,
                              stdin=subprocess.DEVNULL, timeout=60)

    def test_an_app_without_the_helper_is_refused_naming_the_build_step_and_its_log(self) -> None:
        (self.tmp / "nightly-stale-parts").write_text(
            "cmux-screen-sharing\tthe Screen Sharing helper failed to build; the nightly uses the app's in-process "
            "Screen Sharing fallback\n")
        out = self.check(make_app(self.tmp, helper=False))
        self.assertEqual(out.returncode, 3, out.stdout + out.stderr)
        self.assertIn("the Computer Use helper is missing: cmux NIGHTLY.app", out.stdout)
        self.assertIn("computer_use_unavailable", out.stdout)
        self.assertIn(f"step '{STEP}'", out.stdout)
        self.assertIn(f"{JOB_URL}#step:41:1", out.stdout)
        self.assertIn("nightly-helper-builds/screen-sharing-helper.log", out.stdout)
        self.assertIn("the Screen Sharing helper failed to build", out.stdout)

    def test_an_app_with_the_helper_passes(self) -> None:
        out = self.check(make_app(self.tmp, helper=True))
        self.assertEqual(out.returncode, 0, out.stdout + out.stderr)
        self.assertIn("carries it", out.stdout)

    def test_a_helper_without_its_executable_is_refused(self) -> None:
        app = make_app(self.tmp, helper=False)
        (app / "Contents/Library/cmux NIGHTLY Helper.app/Contents/MacOS").mkdir(parents=True)
        self.assertEqual(self.check(app).returncode, 3)

    def test_nothing_to_read_is_refused(self) -> None:
        out = self.check(None)
        self.assertEqual(out.returncode, 3, out.stdout + out.stderr)
        self.assertIn("no DMG", out.stdout)
        self.assertIn("is not published", out.stdout)

    def fake_dmg(self, attach_status: int) -> None:
        dmg_dir = self.tmp / "nightly-out"
        dmg_dir.mkdir(exist_ok=True)
        (dmg_dir / "cmux-nightly-macos.dmg").write_bytes(b"not a disk image")
        hdiutil = self.bin / "hdiutil"
        hdiutil.write_text(
            "#!/usr/bin/env bash\n"
            f'[ "$1" = attach ] && {{ echo "hdiutil: attach failed - image not recognized" >&2; exit {attach_status}; }}\n'
            "exit 0\n")
        hdiutil.chmod(0o755)

    def test_a_dmg_that_does_not_mount_is_refused(self) -> None:
        self.fake_dmg(attach_status=1)
        out = self.check(None)
        self.assertEqual(out.returncode, 3, out.stdout + out.stderr)
        self.assertIn("cmux-nightly-macos.dmg did not mount", out.stdout)
        self.assertIn("image not recognized", out.stdout)

    @unittest.skipIf(shutil.which("hdiutil"), "this host has hdiutil")
    def test_no_hdiutil_is_refused(self) -> None:
        (self.tmp / "nightly-out").mkdir()
        (self.tmp / "nightly-out/cmux-nightly-macos.dmg").write_bytes(b"x")
        out = self.check(None)
        self.assertEqual(out.returncode, 3, out.stdout + out.stderr)
        self.assertIn("no hdiutil", out.stdout)

    def status_file(self, status: str) -> None:
        state = self.tmp / "nightly-helper-builds"
        state.mkdir(exist_ok=True)
        (state / "screen-sharing-helper.status").write_text(status + "\n")

    def test_a_failed_build_status_alone_names_the_build_step(self) -> None:
        self.status_file("101")
        out = self.check(make_app(self.tmp, helper=False))
        self.assertEqual(out.returncode, 3, out.stdout + out.stderr)
        self.assertIn(f"the helper build failed in step '{STEP}'", out.stdout)
        self.assertIn("exit status 101", out.stdout)

    def test_a_build_that_succeeded_is_not_blamed(self) -> None:
        self.status_file("0")
        out = self.check(make_app(self.tmp, helper=False))
        self.assertEqual(out.returncode, 3, out.stdout + out.stderr)
        self.assertNotIn("the helper build failed", out.stdout)
        self.assertIn("the helper build succeeded", out.stdout)
        self.assertIn("bundle-screen-sharing-helper.sh", out.stdout)

    def test_no_build_record_is_not_blamed_on_the_build(self) -> None:
        out = self.check(make_app(self.tmp, helper=False))
        self.assertEqual(out.returncode, 3, out.stdout + out.stderr)
        self.assertNotIn("the helper build failed", out.stdout)
        self.assertIn("no helper build ran in this job", out.stdout)

    def test_a_recovered_app_names_the_run_it_came_from(self) -> None:
        self.env.update(SOURCE="recovered", RECOVERED_RUN_ID="9")
        out = self.check(make_app(self.tmp, helper=False))
        self.assertEqual(out.returncode, 3, out.stdout + out.stderr)
        self.assertNotIn("the helper build failed", out.stdout)
        self.assertIn("recovered from run 9", out.stdout)

    def gate(self, app: Path | None) -> tuple[subprocess.CompletedProcess, str]:
        env = dict(self.env)
        if app is None:
            env.pop("CHANNEL_APP_PATH", None)
        else:
            env["CHANNEL_APP_PATH"] = str(app)
        out = subprocess.run(["bash", str(GATE)], env=env, cwd=self.tmp, capture_output=True, text=True,
                             stdin=subprocess.DEVNULL, timeout=120)
        output = self.tmp / "out"
        return out, output.read_text() if output.exists() else ""

    def test_the_final_gate_refuses_a_bundle_without_the_helper(self) -> None:
        self.status_file("101")
        out, outputs = self.gate(make_app(self.tmp, helper=False))
        self.assertEqual(out.returncode, 0, out.stderr)
        self.assertIn("refused=true\n", outputs)
        self.assertIn("refusal_reason=the Computer Use helper is missing", outputs)
        self.assertIn(f"step '{STEP}'", outputs)
        self.assertIn("::error title=Publication refused::", out.stdout)

    def test_the_final_gate_refuses_a_dmg_that_does_not_mount(self) -> None:
        self.fake_dmg(attach_status=1)
        out, outputs = self.gate(None)
        self.assertEqual(out.returncode, 0, out.stderr)
        self.assertIn("refused=true\n", outputs)
        self.assertIn("did not mount", outputs)
        self.assertNotIn("Computer Use helper not checked", out.stdout)

    def test_the_final_gate_publishes_a_bundle_with_the_helper(self) -> None:
        out, outputs = self.gate(make_app(self.tmp, helper=True))
        self.assertIn("Computer Use helper: cmux NIGHTLY.app carries it", out.stdout)
        self.assertNotIn("Computer Use helper is missing", outputs)
        self.assertNotIn("Computer Use helper is missing", out.stdout)
        self.assertNotIn("refused=true", outputs)

    def test_the_gate_runs_the_check_from_a_path_that_exists(self) -> None:
        # Router follow-up F2 on cmux-infra#9720: the gate resolved the check only under $PUBLISH_TOOLING; a path
        # that is not there exits 127 and, failing closed, refuses every nightly. It reads the check beside itself
        # first (both ship in one overlay), then under $PUBLISH_TOOLING.
        text = GATE.read_text()
        self.assertIn('cu_check="$(dirname "${BASH_SOURCE[0]:-.}")/publish-require-computer-use-helper.sh"', text)
        self.assertTrue((GATE.parent / "publish-require-computer-use-helper.sh").is_file())
        self.assertEqual(GATE.parent, CHECK.parent)
        # nightly.yml sets PUBLISH_TOOLING to .publish-tooling/scripts and runs the gate from
        # .publish-tooling/scripts/ci/nightly-steps, so $PUBLISH_TOOLING/ci/nightly-steps is the gate's directory too.
        self.assertTrue((ROOT / "scripts/ci/nightly-steps/publish-require-computer-use-helper.sh").is_file())

    def tooling_without_the_check(self) -> Path:
        """A PUBLISH_TOOLING that has every scripts/ci entry but publish-require-computer-use-helper.sh."""
        tooling = self.tmp / "tooling"
        (tooling / "ci/nightly-steps").mkdir(parents=True)
        for entry in (ROOT / "scripts/ci").iterdir():
            if entry.name != "nightly-steps":
                (tooling / "ci" / entry.name).symlink_to(entry)
        for entry in (ROOT / "scripts/ci/nightly-steps").iterdir():
            if entry.name != "publish-require-computer-use-helper.sh":
                (tooling / "ci/nightly-steps" / entry.name).symlink_to(entry)
        return tooling

    def test_the_final_gate_finds_the_check_beside_it_when_publish_tooling_lacks_it(self) -> None:
        self.env["PUBLISH_TOOLING"] = str(self.tooling_without_the_check())
        out, outputs = self.gate(make_app(self.tmp, helper=True))
        self.assertIn("Computer Use helper: cmux NIGHTLY.app carries it", out.stdout)
        self.assertNotIn("exited 127", outputs)
        self.assertNotIn("refusal_reason=could not check", outputs)

    def test_a_gate_with_no_check_anywhere_refuses_naming_the_path(self) -> None:
        tooling = self.tooling_without_the_check()
        gate = tooling / "ci/nightly-steps/publish-final-gate.sh"
        gate.unlink()
        shutil.copy(GATE, gate)
        self.env["PUBLISH_TOOLING"] = str(tooling)
        env = dict(self.env, CHANNEL_APP_PATH=str(make_app(self.tmp, helper=True)))
        out = subprocess.run(["bash", str(gate)], env=env, cwd=self.tmp, capture_output=True, text=True,
                             stdin=subprocess.DEVNULL, timeout=120)
        outputs = (self.tmp / "out").read_text() if (self.tmp / "out").exists() else ""
        self.assertEqual(out.returncode, 0, out.stderr)
        self.assertIn("refused=true\n", outputs)
        self.assertIn("publish-require-computer-use-helper.sh is neither beside publish-final-gate.sh nor at", outputs)

    # cmux#82466 (RFD 0217, "signer only signs"): nightly-next-one-publish publishes on a Linux pool runner from the
    # signer's hand-off. There is no signed app and no hdiutil there, so the helper check runs on the macOS signer
    # (one-job.sh source), which records it with each DMG's sha256 in publish-handoff/computer-use-helper.facts; the
    # publisher's gate verifies that record against the DMGs it is about to publish and refuses when it is missing,
    # says the signer refused, or names other bytes.
    def signer_attests(self, helper: bool) -> subprocess.CompletedProcess:
        out_dir = self.tmp / "nightly-out"
        out_dir.mkdir(exist_ok=True)
        (out_dir / "cmux-nightly-next-macos-arm64.dmg").write_bytes(b"signed dmg bytes")
        env = dict(self.env, CHANNEL_APP_PATH=str(make_app(self.tmp, helper=helper)))
        return subprocess.run(["bash", str(CHECK), "attest"], env=env, cwd=self.tmp, capture_output=True, text=True,
                              stdin=subprocess.DEVNULL, timeout=60)

    def linux_gate(self) -> tuple[subprocess.CompletedProcess, str]:
        """The publisher: no CHANNEL_APP_PATH (publish.env drops it) and no hdiutil on PATH."""
        env = dict(self.env)
        env.pop("CHANNEL_APP_PATH", None)
        env["CU_HELPER_NO_HDIUTIL"] = "1"
        out = subprocess.run(["bash", str(GATE)], env=env, cwd=self.tmp, capture_output=True, text=True,
                             stdin=subprocess.DEVNULL, timeout=120)
        output = self.tmp / "out"
        return out, output.read_text() if output.exists() else ""

    def test_the_signer_records_the_helper_with_each_dmg_sha256(self) -> None:
        out = self.signer_attests(helper=True)
        self.assertEqual(out.returncode, 0, out.stdout + out.stderr)
        facts = (self.tmp / "publish-handoff/computer-use-helper.facts").read_text()
        digest = hashlib.sha256(b"signed dmg bytes").hexdigest()
        self.assertIn("computer-use-helper=present\n", facts)
        self.assertIn(f"build={self.env['NIGHTLY_BUILD']}\n", facts)
        self.assertIn(f"dmg {digest} cmux-nightly-next-macos-arm64.dmg\n", facts)

    def test_a_linux_publisher_with_a_valid_signer_fact_publishes(self) -> None:
        self.assertEqual(self.signer_attests(helper=True).returncode, 0)
        # Assemble legacy nightly names copies a DMG byte for byte; a copy matches by its sha256.
        shutil.copy(self.tmp / "nightly-out/cmux-nightly-next-macos-arm64.dmg", self.tmp / "nightly-out/legacy.dmg")
        out, outputs = self.linux_gate()
        self.assertEqual(out.returncode, 0, out.stderr)
        self.assertNotIn("refused=true", outputs)
        self.assertIn("the signer checked the app in each of 2 DMG(s)", out.stdout)

    def test_a_linux_publisher_with_no_signer_fact_refuses(self) -> None:
        (self.tmp / "nightly-out").mkdir()
        (self.tmp / "nightly-out/cmux-nightly-next-macos-arm64.dmg").write_bytes(b"signed dmg bytes")
        out, outputs = self.linux_gate()
        self.assertEqual(out.returncode, 0, out.stderr)
        self.assertIn("refused=true\n", outputs)
        self.assertIn("could not check for the Computer Use helper", outputs)
        self.assertIn("no record from the signer", outputs)

    def test_a_linux_publisher_with_a_sha_mismatch_refuses(self) -> None:
        self.assertEqual(self.signer_attests(helper=True).returncode, 0)
        (self.tmp / "nightly-out/cmux-nightly-next-macos-arm64.dmg").write_bytes(b"other bytes")
        out, outputs = self.linux_gate()
        self.assertEqual(out.returncode, 0, out.stderr)
        self.assertIn("refused=true\n", outputs)
        self.assertIn("matches no DMG the signer checked", outputs)

    def test_a_linux_publisher_refuses_a_fact_for_another_build(self) -> None:
        self.assertEqual(self.signer_attests(helper=True).returncode, 0)
        self.env["NIGHTLY_BUILD"] = "4987665376399"
        out, outputs = self.linux_gate()
        self.assertIn("refused=true\n", outputs)
        self.assertIn("for build 4987665376301, not 4987665376399", outputs)

    def test_a_linux_publisher_refuses_when_the_signer_found_no_helper(self) -> None:
        out = self.signer_attests(helper=False)
        self.assertEqual(out.returncode, 0, out.stdout + out.stderr)
        facts = (self.tmp / "publish-handoff/computer-use-helper.facts").read_text()
        self.assertIn("computer-use-helper=refused\n", facts)
        self.assertNotIn("\ndmg ", facts)
        out, outputs = self.linux_gate()
        self.assertIn("refused=true\n", outputs)
        self.assertIn("the Computer Use helper is missing", outputs)

    def test_the_signer_hand_off_runs_the_attestation(self) -> None:
        text = (ROOT / "scripts/ci/nightly-steps/one-job.sh").read_text()
        self.assertIn('publish-require-computer-use-helper.sh" attest', text)

    def test_the_helper_build_stays_non_blocking(self) -> None:
        bundle = (ROOT / "scripts/ci/nightly-steps/app-bundle-chief-and-mobile-host.sh").read_text()
        self.assertIn("stale-part.sh cmux-screen-sharing", bundle)



def _available_cpus():
    try:
        cpus = len(os.sched_getaffinity(0))
    except (AttributeError, OSError):
        cpus = os.cpu_count() or 1
    try:
        raw = Path("/sys/fs/cgroup/cpu.max").read_text(encoding="utf-8").strip().split()
        if len(raw) == 2 and raw[0] != "max":
            quota, period = int(raw[0]), int(raw[1])
            if quota > 0 and period > 0:
                cpus = min(cpus, max(1, (quota + period - 1) // period))
    except (OSError, ValueError):
        pass
    return max(1, cpus)


def _run_one_parallel_test(item):
    cls_name, method_name = item
    cls = globals()[cls_name]
    suite = unittest.TestSuite([cls(method_name)])
    result = unittest.TestResult()
    suite.run(result)
    return (
        result.testsRun,
        [(str(t), err) for t, err in result.failures],
        [(str(t), err) for t, err in result.errors],
        len(result.skipped),
        len(result.expectedFailures),
        len(result.unexpectedSuccesses),
    )


def _run_parallel_main():
    t0 = time.monotonic()
    loader = unittest.defaultTestLoader
    work = []
    seen = set()
    for obj in list(globals().values()):
        if (
            isinstance(obj, type)
            and issubclass(obj, unittest.TestCase)
            and obj is not unittest.TestCase
            and obj.__module__ == __name__
            and globals().get(obj.__name__) is obj
            and obj not in seen
        ):
            seen.add(obj)
            for method in loader.getTestCaseNames(obj):
                work.append((obj.__name__, method))
    work.sort()
    workers = min(len(work), min(_available_cpus(), 8))
    if workers < 2:
        unittest.main()
        return 0

    total_run = 0
    all_failures = []
    all_errors = []
    total_skipped = 0
    total_xfail = 0
    total_xpass = 0

    ctx = multiprocessing.get_context("fork")
    pool = ctx.Pool(processes=workers)
    try:
        for ran, fails, errs, sk, xf, xp in pool.imap_unordered(_run_one_parallel_test, work, chunksize=1):
            total_run += ran
            all_failures.extend(fails)
            all_errors.extend(errs)
            total_skipped += sk
            total_xfail += xf
            total_xpass += xp
    except BaseException:
        pool.terminate()
        pool.join()  # bounded: fork workers run finite test methods
        raise
    else:
        pool.close()
        pool.join()  # bounded: fork workers run finite test methods

    elapsed = time.monotonic() - t0
    out = sys.stderr
    for desc, err in sorted(all_errors, key=lambda kv: kv[0]):
        out.write("=" * 70 + "\n")
        out.write(f"ERROR: {desc}\n")
        out.write("-" * 70 + "\n")
        out.write(err)
        if not err.endswith("\n"):
            out.write("\n")
    for desc, err in sorted(all_failures, key=lambda kv: kv[0]):
        out.write("=" * 70 + "\n")
        out.write(f"FAIL: {desc}\n")
        out.write("-" * 70 + "\n")
        out.write(err)
        if not err.endswith("\n"):
            out.write("\n")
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
    return 0 if ok else 1


if __name__ == "__main__":
    if (
        unittest.main is unittest.TestProgram
        and set(sys.argv[1:]).issubset({"-v", "--verbose"})
        and os.environ.get('TEST_NIGHTLY_COMPUTER_USE_HELPER_GATE_SERIAL') != "1"
        and _available_cpus() > 1
        and threading.active_count() == 1
        and not multiprocessing.current_process().daemon
        and "fork" in multiprocessing.get_all_start_methods()
    ):
        sys.exit(_run_parallel_main())
    unittest.main()
