#!/usr/bin/env python3
"""The iPhone app's source scanners run on every pull request head that touches cmux-next-ios/, and gate nothing yet.

#72470 took CmuxMobileKit's tests off pull requests, so #74050 (merged 2026-12-04, a64cb14d) merged a gallery fixture
saying "Studio Mac didn't answer, so your message wasn't sent." and NoRawTimeoutCopyTests went red on feat-cmux-next.
ios-source-scanners-linux.yml compiles the kit's pure scanners (Foundation and Testing only) alone on Linux. This
keeps it routed on the cheap tier (a draft, a ready head before land, a heavy-at-land head) as well as at land, off a
change outside cmux-next-ios/, advisory by name, and its scanner list on files that still import nothing else.
"""
from __future__ import annotations

import re
import shutil
import subprocess
import tempfile
import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts" / "ci"))

import pr_router  # noqa: E402

try:
    import yaml
except ImportError:  # the repository's vendored copy
    sys.path.insert(0, str(ROOT / "scripts/ci/_vendor"))
    import yaml

NAME = "ios-source-scanners-linux.yml"
WORKFLOW = ROOT / ".github/workflows" / NAME
SCANNER_DIR = ROOT / "cmux-next-ios/CmuxMobileKit/Tests/CmuxMobileModelTests"
# #74050's offending file.
FIXTURE = "cmux-next-ios/CmuxMobileKit/Sources/CmuxMobileAgentChat/AgentChatGalleryFixtures.swift"


def event(action: str = "synchronize", draft: bool = False, labels: tuple[str, ...] = (), added: str = "") -> dict:
    repo = {"full_name": "manaflow-ai/cmux"}
    pr = {"draft": draft, "user": {"login": "cmux-agent[bot]", "type": "Bot"}, "head": {"repo": repo, "ref": "x"},
          "base": {"ref": "feat-cmux-next", "repo": repo}, "labels": [{"name": n} for n in labels]}
    out = {"action": action, "pull_request": pr}
    if added:
        out["label"] = {"name": added}
    return out


class Route(unittest.TestCase):
    def setUp(self) -> None:
        self.callees = pr_router.load_manifest()

    def starts(self, ev: dict, files: list[str], decided: tuple[str, str] | None = None) -> tuple[bool, str]:
        start, why = pr_router.route(ev, self.callees, files, decided=decided)
        return NAME in start, why[NAME]

    def test_an_ios_change_starts_it_on_the_cheap_tier(self) -> None:
        cheap = [
            ("draft", event(draft=True), None),
            ("not handed off", event(), ("cheap", f"{pr_router.NOT_HANDED_OFF}: land asks for the full tier")),
            ("heavy at land", event(), ("cheap", f"{pr_router.head_tier.HEAVY_AT_LAND_REASON}: later")),
        ]
        for label, ev, decided in cheap:
            with self.subTest(label):
                ok, why = self.starts(ev, [FIXTURE], decided)
                self.assertTrue(ok, why)

    def test_an_ios_change_starts_it_at_land(self) -> None:
        ev = event("labeled", labels=("ready-to-land",), added="ready-to-land")
        for decided in (("full", "land handoff"), ("cheap", f"{pr_router.head_tier.LAND_AFFECTED_REASON}: land asks")):
            with self.subTest(decided=decided):
                ok, why = self.starts(ev, [FIXTURE], decided)
                self.assertTrue(ok, why)

    def test_a_change_outside_the_iphone_app_skips_it(self) -> None:
        for files in (["webviews/src/main.ts"], ["Packages/macOS/CmuxNext/Sources/CmuxNextApp/App.swift"],
                      ["cmux-next-ios/PLAN.md"]):
            with self.subTest(files=files):
                ok, why = self.starts(event(), files, ("full", "ready"))
                self.assertFalse(ok, why)

    def test_editing_the_workflow_starts_it(self) -> None:
        ok, why = self.starts(event(), [f".github/workflows/{NAME}"], ("full", "ready"))
        self.assertTrue(ok, why)

    def test_the_router_check_passes(self) -> None:
        problems = pr_router.check(self.callees, pr_router.ENTRY.read_text(), pr_router.ENTRY.parent)
        self.assertEqual(problems, [])


class Advisory(unittest.TestCase):
    """Not required yet: land-judge and head fail-fast read a job name ending "(advisory)" as gating nothing."""

    def test_the_job_name_says_advisory(self) -> None:
        doc = yaml.safe_load(WORKFLOW.read_text(encoding="utf-8"))
        names = [job["name"] for job in doc["jobs"].values()]
        self.assertTrue(names and all(re.search(r"\badvisory\)\s*$", n) for n in names), names)

    def test_a_red_job_fails_no_run(self) -> None:
        # A failed callee job fails pr-router.yml's whole run, and land-judge refuses a red run its rollup does not
        # list: the job's own continue-on-error keeps the run green while its check shows red.
        doc = yaml.safe_load(WORKFLOW.read_text(encoding="utf-8"))
        for job_id, job in doc["jobs"].items():
            self.assertIs(job.get("continue-on-error"), True, job_id)

    def test_the_caller_does_not_wait_for_fast_gates_or_feed_them(self) -> None:
        router = yaml.safe_load(pr_router.ENTRY.read_text(encoding="utf-8"))
        job = router["jobs"]["ios-source-scanners-linux"]
        self.assertEqual(job["needs"], "route")
        for other, body in router["jobs"].items():
            needs = body.get("needs") or []
            needs = [needs] if isinstance(needs, str) else needs
            self.assertNotIn("ios-source-scanners-linux", needs, other)


class Scanners(unittest.TestCase):
    def scanners(self) -> list[str]:
        doc = yaml.safe_load(WORKFLOW.read_text(encoding="utf-8"))
        step = next(s for s in doc["jobs"]["scanners"]["steps"] if "SCANNERS" in (s.get("env") or {}))
        return step["env"]["SCANNERS"].split()

    def test_each_scanner_exists_and_imports_only_foundation_and_testing(self) -> None:
        names = self.scanners()
        self.assertIn("NoRawTimeoutCopyTests.swift", names)
        for name in names:
            with self.subTest(name=name):
                text = (SCANNER_DIR / name).read_text(encoding="utf-8")
                imports = set(re.findall(r"^[ \t]*(?:@\w+[ \t]+)*import[ \t]+"
                                         r"(?:(?:struct|class|enum|protocol|func|var|let|typealias)[ \t]+)?(\w+)",
                                         text, re.M))
                self.assertLessEqual(imports, {"Foundation", "Testing"}, imports)
                self.assertIn("@Test", text)

    def test_a_scanner_uses_only_scanners_of_the_list(self) -> None:
        # The scanners compile alone: a type one reads from another test file must be in the list too.
        names = self.scanners()
        suites = {Path(n).stem for n in names}
        others = {p.stem for p in SCANNER_DIR.glob("*.swift")} - suites
        for name in names:
            text = (SCANNER_DIR / name).read_text(encoding="utf-8")
            used = {o for o in others if re.search(rf"\b{re.escape(o)}\b", text)}
            self.assertEqual(used, set(), f"{name} reads {used}: add them to SCANNERS or keep it standalone")



class FastPythonScanners(unittest.TestCase):
    """Verify cmux-next-ios/scripts/ios_source_scanners.py matches the Swift scanner rules."""

    def setUp(self) -> None:
        scripts_dir = str(ROOT / "cmux-next-ios" / "scripts")
        if scripts_dir not in sys.path:
            sys.path.insert(0, scripts_dir)
        import ios_source_scanners  # noqa: E402
        self.scanners = ios_source_scanners

    def test_real_ios_tree_passes_fast(self) -> None:
        self.assertEqual(self.scanners.main(["--ios-root", str(ROOT / "cmux-next-ios")]), 0)

    def test_catches_raw_timeout_copy_and_removed_chief_states(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            ios = Path(tmp) / "cmux-next-ios"
            src = ios / "CmuxMobileKit" / "Sources" / "CmuxMobileShell"
            app = ios / "App"
            tests_dir = ios / "CmuxMobileKit" / "Tests" / "CmuxMobileModelTests"
            src.mkdir(parents=True)
            app.mkdir(parents=True)
            tests_dir.mkdir(parents=True)
            for name in ("NoRawTimeoutCopyTests.swift", "RemovedChiefStatesTests.swift"):
                shutil.copy2(SCANNER_DIR / name, tests_dir / name)
            (src / "RootView.swift").write_text("struct RootView {}\n", encoding="utf-8")
            (src / "ShellModel.swift").write_text(
                "func messageChief(about subject: ChiefMessageAbout) {}\nfunc messageChief(text: String) {}\n",
                encoding="utf-8",
            )
            for i in range(105):
                (src / f"Clean{i}.swift").write_text(f'let v{i} = "ok"\n', encoding="utf-8")

            self.assertEqual(self.scanners.main(["--ios-root", str(ios)]), 0)

            (src / "BadTimeout.swift").write_text(
                'let msg = "Studio Mac didn\'t answer, so your message wasn\'t sent."\n',
                encoding="utf-8",
            )
            (app / "BadChief.swift").write_text(
                'let t = "Chief Is Off"\nlet x = offCard\n',
                encoding="utf-8",
            )
            hits_timeout = self.scanners.run_no_raw_timeout_copy(ios, tests_dir / "NoRawTimeoutCopyTests.swift")
            self.assertEqual(len(hits_timeout), 1)
            self.assertIn("BadTimeout.swift:1:", hits_timeout[0])

            hits_chief = self.scanners.run_removed_chief_states(ios, tests_dir / "RemovedChiefStatesTests.swift")
            self.assertEqual(len(hits_chief), 2)
            self.assertTrue(any('BadChief.swift:1: "Chief Is Off"' in h for h in hits_chief), hits_chief)
            self.assertTrue(any("BadChief.swift:2: offCard" in h for h in hits_chief), hits_chief)

    def test_unknown_scanner_requests_swift_fallback(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            ios = Path(tmp) / "cmux-next-ios"
            tests_dir = ios / "CmuxMobileKit" / "Tests" / "CmuxMobileModelTests"
            tests_dir.mkdir(parents=True)
            (tests_dir / "NoRawTimeoutCopyTests.swift").write_text("", encoding="utf-8")
            (tests_dir / "FutureScannerTests.swift").write_text("", encoding="utf-8")
            proc = subprocess.run(
                [
                    sys.executable,
                    str(ROOT / "cmux-next-ios/scripts/ios_source_scanners.py"),
                    "--ios-root",
                    str(ios),
                    "--scanners",
                    "NoRawTimeoutCopyTests.swift",
                    "FutureScannerTests.swift",
                    "--swift-needed",
                ],
                capture_output=True,
                text=True,
                check=True,
            )
            self.assertEqual(proc.stdout.strip().splitlines(), ["FutureScannerTests.swift"])

    def test_workflow_has_no_inline_swift_download(self) -> None:
        text = WORKFLOW.read_text(encoding="utf-8")
        self.assertNotIn("download.swift.org", text)
        self.assertIn("cmux-next-ios/scripts/ios_source_scanners.py", text)
        self.assertIn("--find-swift", text)

    def test_step_table_covers_feat_cmux_next_pull_requests(self) -> None:
        import ci_steps

        table = ci_steps.load()
        self.assertIn("ios-source-scanners", table.steps)
        step = table.steps["ios-source-scanners"]
        self.assertEqual(step.job, "linux")
        self.assertTrue(step.land_gate)
        self.assertFalse(step.pr_scope)
        self.assertEqual(step.needs, ())
        self.assertIn("cmux-next-ios/scripts/ios_source_scanners.py", step.run)
        self.assertIn("ios-source-scanners", ci_steps.nightly_gate_steps(table, [FIXTURE], ["linux"]))
        self.assertNotIn("ios-source-scanners", ci_steps.nightly_gate_steps(table, ["docs/x.md"], ["linux"]))
        doc = yaml.safe_load(WORKFLOW.read_text(encoding="utf-8"))
        self.assertIn("github.event_name != 'pull_request' || github.base_ref != 'feat-cmux-next'", doc["jobs"]["scanners"]["if"])


if __name__ == "__main__":
    unittest.main()
