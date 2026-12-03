#!/usr/bin/env python3
"""The nightly's macOS VM matrix gate (scripts/ci/nightly-steps/macos-matrix-gate.sh) holds a build that fails on
any supported macOS, and never one the infrastructure could not check.

NIGHTLY 4690968277401 stopped in dyld before main on every macOS 15 Mac; the fresh-home launch smoke ran on the
nightly Mac's macOS 27 and passed it. The gate runs scripts/fuzz/macos-matrix/vm.sh --suite basics on the DMG in a
VM per major before publish. These cases run its decisions (scripts/ci/macos_matrix_gate.py) on the matrix.json
files vm.sh writes, and check that both pre-publish verify paths of nightly.yml run it before the build goes up.
"""
from __future__ import annotations

import json
import re
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
TOOL = ROOT / "scripts/ci/macos_matrix_gate.py"
GATE = ROOT / "scripts/ci/nightly-steps/macos-matrix-gate.sh"
IMAGES = ROOT / "scripts/fuzz/macos-matrix/images.json"
NIGHTLY = ROOT / ".github/workflows/nightly.yml"
STEP = "macOS matrix from the DMG (VMs of each supported macOS)"


def tool(*args: str) -> str:
    run = subprocess.run([sys.executable, "-I", str(TOOL), *args], capture_output=True, text=True, check=True)
    return run.stdout.strip()


def row(verdict: str, failed: list[str] | None = None, crashes: int = 0) -> dict:
    return {"verdict": verdict, "os": "15.7.7", "failed_steps": failed or [], "crashes": crashes, "suite": "basics"}


class GateDecisionsTest(unittest.TestCase):
    def setUp(self) -> None:
        self.dir = Path(self.enterContext(tempfile.TemporaryDirectory()))

    def attempt(self, n: int, rows: dict) -> None:
        (self.dir / f"attempt-{n}").mkdir()
        (self.dir / f"attempt-{n}/matrix.json").write_text(json.dumps(rows))

    def verdict(self, majors: str) -> str:
        return tool("verdict", "--dir", str(self.dir), "--majors", majors, "--summary", str(self.dir / "summary.md"))

    def test_a_major_that_fails_twice_holds_the_build_and_is_named(self) -> None:
        self.attempt(1, {"14": row("PASS"), "15": row("FAIL", ["launch"], crashes=1)})
        self.attempt(2, {"15": row("FAIL", ["launch"], crashes=1)})
        self.assertEqual(self.verdict("14,15"), "fail")
        first = (self.dir / "summary.md").read_text().splitlines()[0]
        self.assertIn("macOS 15", first)
        self.assertIn("launch", first)

    def test_a_major_that_passes_its_second_attempt_passes(self) -> None:
        self.attempt(1, {"14": row("PASS"), "15": row("FAIL", ["omnibar"])})
        self.attempt(2, {"15": row("PASS")})
        self.assertEqual(self.verdict("14,15"), "pass")

    def test_no_verdict_is_cannot_run_but_a_fail_still_holds(self) -> None:
        self.attempt(1, {"14": row("PASS"), "15": row("NO-VERDICT")})
        self.assertEqual(self.verdict("14,15"), "cannot-run")
        self.attempt(2, {"26": row("FAIL", ["split"])})
        self.assertEqual(self.verdict("14,15,26"), "fail")

    def test_a_major_that_never_ran_is_cannot_run(self) -> None:
        self.attempt(1, {"14": row("PASS")})
        self.assertEqual(self.verdict("14,27"), "cannot-run")

    def test_failed_lists_only_the_failing_majors(self) -> None:
        self.attempt(1, {"14": row("PASS"), "15": row("FAIL"), "26": row("NO-VERDICT"), "27": row("FAIL")})
        self.assertEqual(tool("failed", "--matrix", str(self.dir / "attempt-1/matrix.json")), "15,27")
        self.attempt(2, {"15": row("PASS")})
        self.assertEqual(tool("failed", "--matrix", str(self.dir / "attempt-2/matrix.json")), "-")

    def test_a_lane_without_a_verdict_never_hides_the_other_lanes_fail(self) -> None:
        """Lane b left no matrix.json (cut, or vm.sh died): its majors are NO-VERDICT, and lane a's FAIL holds."""
        (self.dir / "attempt-1").mkdir()
        (self.dir / "attempt-1/matrix-a.json").write_text(json.dumps({"14": row("PASS"), "15": row("FAIL", ["launch"], 1)}))
        (self.dir / "attempt-1/matrix-b.json").write_text(tool("no-verdict", "--majors", "26,27", "--reason", "cut"))
        tool("merge", "--out", str(self.dir / "attempt-1/matrix.json"),
             str(self.dir / "attempt-1/matrix-a.json"), str(self.dir / "attempt-1/matrix-b.json"))
        self.assertEqual(self.verdict("14,15,26,27"), "fail")
        rows = json.loads((self.dir / "attempt-1/matrix.json").read_text())
        self.assertEqual(rows["27"]["verdict"], "NO-VERDICT")

    def test_majors_are_the_cached_pins_the_host_can_run(self) -> None:
        images = json.loads(IMAGES.read_text())["images"]
        by_major = {i["major"]: i for i in images}
        self.assertTrue({"14", "14.0", "15", "26", "27"} <= set(by_major), "every supported major and the 14.0 floor have a pinned image")
        self.assertEqual(by_major["14.0"]["guest_os"], "14.0", "the floor is the 14.0 release itself (its AppKit differs from 14.8's)")
        cached = self.dir / "cached.txt"
        cached.write_text("\n".join(f"{by_major[m]['ref']}@{by_major[m]['digest']}" for m in ("14", "27")) + "\n")
        self.assertEqual(tool("majors", "--images", str(IMAGES), "--host-os", "27.0.1", "--cached-file", str(cached)),
                         "14,27 14.0,15,26")
        # A macOS 27 guest needs a macOS 27 host.
        self.assertEqual(tool("majors", "--images", str(IMAGES), "--host-os", "26.6", "--cached-file", str(cached)),
                         "14 14.0,15,26,27")
        cached.write_text("")
        self.assertEqual(tool("majors", "--images", str(IMAGES), "--host-os", "27.0.1", "--cached-file", str(cached)),
                         "- 14,14.0,15,26,27")


class GateHostTest(unittest.TestCase):
    """The gate blocks on a gate host (one that holds the Tart home) and only warns elsewhere (Lawrence, 2026-12-03:
    "a blocking check, not a warning"). Runs the real script with a stand-in Tart and sw_vers; it ends before any VM."""

    def setUp(self) -> None:
        self.dir = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.bin = self.dir / "bin"
        self.bin.mkdir()
        (self.bin / "sw_vers").write_text("#!/bin/sh\necho 27.0.1\n")
        (self.bin / "sw_vers").chmod(0o755)
        self.listed = self.dir / "listed.txt"
        self.listed.write_text("")
        self.tart = self.dir / "tart"
        self.tart.write_text(f"#!/bin/sh\n[ \"$1\" = list ] && cat {self.listed}\nexit 0\n")
        self.tart.chmod(0o755)
        self.home = self.dir / "tart-home"
        self.dmg = self.dir / "app.dmg"
        self.dmg.write_bytes(b"not a real image")

    def run_gate(self, dmg: Path | None = None) -> subprocess.CompletedProcess:
        runner_temp = self.dir / "runner-temp"
        runner_temp.mkdir(exist_ok=True)
        env = {"PATH": f"{self.bin}:/usr/bin:/bin", "RUNNER_TEMP": str(runner_temp),
               "GITHUB_STEP_SUMMARY": str(self.dir / "summary.md"), "NIGHTLY_MATRIX_TART_HOME": str(self.home),
               "NIGHTLY_MATRIX_TART_BIN": str(self.tart), "NIGHTLY_MATRIX_ROOT": str(self.dir / "root")}
        return subprocess.run(["bash", str(GATE), str(dmg or self.dmg)], env=env, capture_output=True, text=True, timeout=120)

    def test_a_host_without_the_tart_home_warns_and_holds_nothing(self) -> None:
        run = self.run_gate()
        self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
        self.assertIn("::warning", run.stdout)

    def test_a_gate_host_without_a_pinned_image_holds_the_build_and_names_it(self) -> None:
        self.home.mkdir()
        images = json.loads(IMAGES.read_text())["images"]
        self.listed.write_text("".join(f"{i['ref']}@{i['digest']}\n" for i in images if i["major"] != "14.0"))
        run = self.run_gate()
        self.assertEqual(run.returncode, 1, run.stdout + run.stderr)
        self.assertIn("::error", run.stdout)
        self.assertIn("macOS 14.0", run.stdout)

    def test_a_gate_host_with_no_dmg_or_no_tart_holds_the_build(self) -> None:
        self.home.mkdir()
        self.assertEqual(self.run_gate(dmg=self.dir / "missing.dmg").returncode, 1)
        self.tart.unlink()
        self.assertEqual(self.run_gate().returncode, 1)


class GateWiringTest(unittest.TestCase):
    """Both verify paths run the gate on the DMG they publish, after the launch smoke and before publish."""

    @classmethod
    def setUpClass(cls) -> None:
        cls.jobs = yaml.safe_load(NIGHTLY.read_text(encoding="utf-8"))["jobs"]

    def gate(self, job: str, dmg: str) -> None:
        steps = self.jobs[job]["steps"]
        names = [s.get("name") for s in steps]
        self.assertEqual(names.count(STEP), 1, job)
        index = names.index(STEP)
        step = steps[index]
        self.assertIn("scripts/ci/nightly-steps/macos-matrix-gate.sh", step["run"])
        self.assertIn(dmg, step["run"])
        self.assertNotIn("continue-on-error", step, "a failing macOS must fail the job")
        self.assertLess(names.index("Launch smoke from a fresh home"), index, job)
        return steps, names, index

    def test_the_one_job_gates_before_the_sparkle_key(self) -> None:
        steps, names, index = self.gate("nightly-next-one", "final-dmg/${CHANNEL_DMG_PREFIX}-arm64.dmg")
        self.assertLess(index, names.index("Refuse stray processes before the Sparkle key"))

    def test_the_recovered_build_is_gated_before_its_tested_digests(self) -> None:
        steps, names, index = self.gate("verify-recovered-nightly-next", "recovered/${CHANNEL_DMG_PREFIX}-arm64.dmg")
        self.assertLess(index, names.index("Upload tested DMG digests"))
        self.assertIn("verify-recovered-nightly-next", self.jobs["publish-nightly"]["needs"])

    def test_the_evidence_is_uploaded_whatever_the_verdict(self) -> None:
        for job in ("nightly-next-one", "verify-final-dmg-nightly", "verify-recovered-nightly-next"):
            steps = self.jobs[job]["steps"]
            names = [s.get("name") for s in steps]
            upload = steps[names.index("Upload macOS matrix evidence")]
            self.assertIn("always()", upload["if"], job)
            self.assertIn("macos-matrix", upload["with"]["path"], job)
            self.assertLess(names.index(STEP), names.index("Upload macOS matrix evidence"), job)

    def test_the_gate_fits_inside_its_step(self) -> None:
        """The gate's own bound ends before the step's timeout, so a slow VM is a cannot-run, never a cut step;
        with CI_NIGHTLY_MINI set and without it (the verify jobs' timeouts depend on it)."""
        def both(value) -> tuple[int, int]:  # (with the variable set, without it)
            text = str(value)
            if text.isdigit():
                return int(text), int(text)
            set_, unset = re.search(r"&&\s*(\d+)\s*\|\|\s*(\d+)", text).groups()
            return int(set_), int(unset)
        for job in ("nightly-next-one", "verify-final-dmg-nightly", "verify-recovered-nightly-next"):
            step = next(s for s in self.jobs[job]["steps"] if s.get("name") == STEP)
            for seconds, minutes in zip(both(step["env"]["NIGHTLY_MATRIX_SECONDS"]), both(step["timeout-minutes"])):
                self.assertLessEqual(seconds + 300, minutes * 60, job)
            # A gate host needs the whole bound whichever runner the job has (five VMs take about 25 minutes in two
            # lanes): the step's own limit stays inside the job's, with CI_NIGHTLY_MINI set and without it.
            for step_minutes, job_minutes in zip(both(step["timeout-minutes"]), both(self.jobs[job]["timeout-minutes"])):
                self.assertLessEqual(step_minutes + 15, job_minutes, job)
            self.assertGreaterEqual(min(both(step["env"]["NIGHTLY_MATRIX_SECONDS"])), 2400, job)

    def test_the_verify_job_gates_before_the_tested_digests(self) -> None:
        steps, names, index = self.gate("verify-final-dmg-nightly", "final-dmg/${CHANNEL_DMG_PREFIX}-arm64.dmg")
        self.assertLess(index, names.index("Upload tested DMG digests"))
        self.assertIn("matrix.variant == 'arm64'", steps[index]["if"])
        self.assertIn("verify-final-dmg-nightly", self.jobs["publish-nightly"]["needs"])

    def test_the_gate_is_a_shell_script_that_parses(self) -> None:
        subprocess.run(["bash", "-n", str(GATE)], check=True)

    def test_the_gate_reaps_the_clone_of_every_pinned_image(self) -> None:
        """vm.sh names a clone fuzz-<major>-<pid>; the 14.0 floor's name has a dot, and a clone left behind holds
        about 50 GB of the nightly Mac's disk."""
        pattern = re.search(r"grep -E '(\^fuzz-[^']+)'", GATE.read_text(encoding="utf-8")).group(1)
        for image in json.loads(IMAGES.read_text())["images"]:
            self.assertRegex(f"fuzz-{image['major']}-48213", pattern)
        self.assertNotRegex("fuzz-14-48213-copy", pattern)


if __name__ == "__main__":
    unittest.main()
