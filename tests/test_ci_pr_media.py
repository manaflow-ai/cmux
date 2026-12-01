#!/usr/bin/env python3
"""PR media: which tours a pull request gets, what the comment says, and the workflow's trust boundary."""
from __future__ import annotations

import importlib.util
import json
import os
from pathlib import Path
import sys
import unittest

import yaml

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts/ci/pr_media.py"
WORKFLOW = ROOT / ".github/workflows/pr-media.yml"
CI = ROOT / ".github/workflows/ci.yml"
SCENARIOS = ROOT / "dogfood/scenarios"

spec = importlib.util.spec_from_file_location("pr_media", SCRIPT)
assert spec and spec.loader
media = importlib.util.module_from_spec(spec)
sys.modules["pr_media"] = media
spec.loader.exec_module(media)

HEAD = "0123456789abcdef" * 2 + "01234567"
REPO = "manaflow-ai/cmux"


def scenarios(**paths: list[str]) -> dict[str, object]:
    return {name.replace("_", "-"): {"paths": globs, "steps": [{"wait": 1}]} for name, globs in paths.items()}


class SelectToursTests(unittest.TestCase):
    def test_matching_globs_rank_by_matched_files(self) -> None:
        tours = scenarios(browser_tour=["Sources/*Browser*"], sidebar_and_chrome_tour=["Sources/*Sidebar*"])
        picked, reason = media.select_tours(
            tours, ["Sources/Panels/BrowserPanel.swift", "Sources/BrowserOmnibar.swift", "Sources/Sidebar/Row.swift"],
            body="")
        self.assertEqual(picked, ["browser-tour"])
        self.assertIn("matched", reason)

    def test_no_match_takes_the_default_tour(self) -> None:
        tours = scenarios(browser_tour=["Sources/*Browser*"], sidebar_and_chrome_tour=["Sources/*Sidebar*"])
        picked, _ = media.select_tours(tours, ["Sources/TerminalController.swift"], body=None)
        self.assertEqual(picked, [media.DEFAULT_TOUR])

    def test_ui_surface_requires_a_scenario_path_match(self) -> None:
        tours = scenarios(browser_tour=["Sources/*Browser*"], sidebar_and_chrome_tour=["Sources/*Sidebar*"])
        self.assertTrue(media.has_ui_surface(tours, ["Sources/BrowserPanel.swift"]))
        self.assertFalse(media.has_ui_surface(tours, ["Sources/Model.swift"]))

    def test_editing_a_tour_shows_that_tour(self) -> None:
        tours = scenarios(browser_tour=[], sidebar_and_chrome_tour=[])
        picked, _ = media.select_tours(tours, ["dogfood/scenarios/browser-tour.json"], body=None)
        self.assertEqual(picked, ["browser-tour"])

    def test_body_override_wins_and_ignores_unknown_names(self) -> None:
        tours = scenarios(browser_tour=["Sources/*"], sidebar_and_chrome_tour=[])
        body = "Summary\n\nDogfood-tours: sidebar-and-chrome-tour.json, missing-tour\n"
        picked, reason = media.select_tours(tours, ["Sources/A.swift"], body=body)
        self.assertEqual(picked, ["sidebar-and-chrome-tour"])
        self.assertIn("missing-tour", reason)

    def test_body_override_none_turns_media_off(self) -> None:
        tours = scenarios(sidebar_and_chrome_tour=["Sources/*"])
        picked, _ = media.select_tours(tours, ["Sources/A.swift"], body="dogfood-tours: none")
        self.assertEqual(picked, [])

    def test_at_most_max_tours(self) -> None:
        tours = {f"tour-{index}": {"paths": ["Sources/*"]} for index in range(6)}
        picked, _ = media.select_tours(tours, ["Sources/A.swift"], body=None)
        self.assertEqual(len(picked), media.MAX_TOURS)

    def test_checked_in_tours_are_valid_and_the_default_exists(self) -> None:
        names = set()
        for path in sorted(SCENARIOS.glob("*.json")):
            scenario = json.loads(path.read_text())
            names.add(path.stem)
            self.assertRegex(path.stem, media.TOUR_NAME.pattern)
            # A tour without `paths` is still valid (a Dogfood-tours: line or an
            # edit to its own file picks it); a present one must be globs.
            if isinstance(scenario, dict) and "paths" in scenario:
                self.assertTrue(media.tour_globs(scenario), f"{path.name} has an empty or malformed paths list")
        self.assertIn(media.DEFAULT_TOUR, names)


class RenderingTests(unittest.TestCase):
    def test_key_shots_skip_bookkeeping_and_keep_failures(self) -> None:
        names = ["00-launched", "a", "b", "c", "d", "e", "f", "07-failed", "99-final", "99-final-screen"]
        picked = media.pick_key_shots(names, limit=4)
        self.assertIn("07-failed", picked)
        self.assertEqual(len(picked), 4)
        self.assertNotIn("00-launched", picked)
        self.assertNotIn("99-final-screen", picked)
        self.assertEqual(picked, [name for name in names if name in picked])  # tour order

    def test_a_tour_without_own_shots_shows_its_final_frame(self) -> None:
        self.assertEqual(media.pick_key_shots(["00-launched", "99-final", "99-final-screen"]), ["99-final"])

    def test_shot_titles_come_from_e2e_frames(self) -> None:
        self.assertEqual(media.shot_name("capture: split-right"), "split-right")
        self.assertIsNone(media.shot_name("Click Button"))

    def test_render_writes_small_pngs_and_a_gif(self) -> None:
        try:
            from PIL import Image
        except ImportError:
            # CI's guard lane installs it (ci-guards.yml), so there it must run.
            if os.environ.get("GITHUB_ACTIONS") == "true":
                raise
            self.skipTest("Pillow is not installed")
        import tempfile
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            shots = []
            for index, name in enumerate(["00-launched", "split", "palette", "99-final", "99-final-screen"]):
                path = root / f"{name}.jpg"
                Image.new("RGB", (960, 540), (index * 40, 90, 160)).save(path)
                shots.append((name, path))
            # A full-screen fallback shot is taller than the window shots around it.
            Image.new("RGB", (960, 700), (200, 30, 30)).save(root / "palette.jpg")
            result = media.render(shots, root / "out", "tour @ 01234567")
            self.assertEqual([shot["name"] for shot in result["shots"]], ["split", "palette"])
            self.assertEqual(result["gif"], "tour.gif")
            self.assertEqual(result["frames"], 4)
            with Image.open(root / "out/tour.gif") as gif:
                self.assertEqual(gif.n_frames, 4)
                sizes = set()
                for index in range(gif.n_frames):
                    gif.seek(index)
                    sizes.add(gif.size)
                self.assertEqual(sizes, {(720, round(700 * 720 / 960) + 28)})


class GitHubStub:
    """Answers gh_json by path prefix and records writes made through subprocess.run."""

    def __init__(self, answers: dict[str, object]) -> None:
        self.answers = answers
        self.calls: list[str] = []
        self.writes: list[list[str]] = []
        self.inputs: list[str | None] = []

    def __call__(self, args, **_):
        self.calls.append(args[0])
        for prefix, answer in self.answers.items():
            if args[0].startswith(prefix):
                return answer() if callable(answer) else answer
        return None


class StubbedTest(unittest.TestCase):
    def stub(self, answers: dict[str, object]) -> GitHubStub:
        stub = GitHubStub(answers)
        original_json, original_run = media.gh_json, media.subprocess.run
        media.gh_json = stub

        class Done:
            returncode, stdout, stderr = 0, "", ""

        def run(args, **kwargs):
            stub.writes.append(args)
            stub.inputs.append(kwargs.get("input"))
            return Done()

        media.subprocess.run = run
        self.addCleanup(setattr, media, "gh_json", original_json)
        self.addCleanup(setattr, media.subprocess, "run", original_run)
        return stub


class GateTests(StubbedTest):
    JOBS = "repos/o/r/actions/runs/9/attempts/1/jobs"

    def gate(self, jobs: list[dict], run_status: str = "in_progress") -> str:
        self.stub({self.JOBS: {"jobs": jobs}, "repos/o/r/actions/runs/9": {"status": run_status}})
        # Each poll moves the clock a minute, so a gate that keeps waiting times out.
        ticks = iter(range(0, 10_000_000, 60))
        return media.app_build_gate("o/r", "9", "1", 42, sleep=lambda _: None, clock=lambda: next(ticks))

    def test_an_app_pull_request_with_a_macos_build_passes(self) -> None:
        jobs = [{"name": "Dogfood build #42", "status": "completed", "conclusion": "success"},
                {"name": "macos / macOS compile admission", "status": "in_progress", "conclusion": None}]
        self.assertEqual(self.gate(jobs), media.BUILT)

    def test_media_waits_for_a_running_dogfood_job(self) -> None:
        admission = {"name": "macos / macOS compile admission", "status": "in_progress", "conclusion": None}
        # A failed dogfood job wrote no comment to protect; media posts its own.
        self.assertEqual(self.gate([{"name": "Dogfood build #42", "status": "completed", "conclusion": "failure"},
                                    admission]), media.BUILT)
        self.assertEqual(self.gate([{"name": "Dogfood build #42", "status": "in_progress", "conclusion": None},
                                    admission], run_status="completed"), media.NO_BUILD)

    def test_a_skipped_macos_caller_reuses_an_earlier_build(self) -> None:
        jobs = [{"name": "Dogfood build #42", "status": "completed", "conclusion": "success"},
                {"name": "macos", "status": "completed", "conclusion": "skipped"},
                {"name": "Fast static checks", "status": "completed", "conclusion": "success"}]
        self.assertEqual(self.gate(jobs), media.REUSED)  # at once, though the run is still going

    def test_failed_static_checks_are_no_build_to_reuse(self) -> None:
        jobs = [{"name": "Dogfood build #42", "status": "completed", "conclusion": "success"},
                {"name": "macos", "status": "completed", "conclusion": "skipped"},
                {"name": "Fast static checks", "status": "completed", "conclusion": "failure"}]
        self.assertEqual(self.gate(jobs), media.NO_BUILD)

    def test_without_the_dev_build_label_the_app_build_decides(self) -> None:
        skipped = {"name": "Dogfood build #42", "status": "completed", "conclusion": "skipped"}
        admission = {"name": "macos / macOS compile admission", "status": "in_progress", "conclusion": None}
        self.assertEqual(self.gate([skipped, admission]), media.BUILT)
        self.assertEqual(self.gate([admission]), media.BUILT)
        self.assertEqual(self.gate([skipped], run_status="completed"), media.NO_BUILD)

    def test_a_cli_only_pull_request_compiles_no_app(self) -> None:
        jobs = [{"name": "Dogfood build #42", "status": "completed", "conclusion": "success"}]
        self.assertEqual(self.gate(jobs, run_status="completed"), media.NO_BUILD)

    def test_a_skipped_admission_leaves_the_fingerprint_lookup_to_decide(self) -> None:
        jobs = [{"name": "Dogfood build #42", "status": "completed", "conclusion": "success"},
                {"name": "macos / macOS compile admission", "status": "completed", "conclusion": "skipped"}]
        self.assertEqual(self.gate(jobs), media.REUSED)


class AdmittedBuildTests(StubbedTest):
    def test_a_tour_only_push_loads_the_earlier_build_of_the_same_inputs(self) -> None:
        earlier = "c" * 40
        runs = {"workflow_runs": [
            {"id": 9, "head_repository": {"full_name": "o/r"}},
            {"id": 8, "head_repository": {"full_name": "o/r"}, "html_url": "https://github.com/o/r/actions/runs/8"}]}
        self.stub({
            "repos/o/r/actions/runs/9/artifacts?per_page": {"artifacts": [{"name": "build-inputs-fp1-1"}]},
            "repos/o/r/actions/workflows/ci.yml/runs": runs,
            "repos/o/r/actions/runs/8/jobs": {"jobs": [
                {"name": "macos / macOS compile admission", "run_attempt": 1, "status": "completed",
                 "conclusion": "success"}]},
            "repos/o/r/actions/runs/8/artifacts?name=build-inputs-fp1-1": {"total_count": 1},
            "repos/o/r/actions/runs/8": {"id": 8, "head_sha": earlier},
        })
        found = media.admitted_build_run("o/r", {"id": 9, "head_branch": "topic"}, "1")
        self.assertEqual(found.get("head_sha"), earlier)

    def test_no_fingerprint_means_no_earlier_build(self) -> None:
        self.stub({"repos/o/r/actions/runs/9/artifacts": {"artifacts": []}})
        self.assertEqual(media.admitted_build_run("o/r", {"id": 9, "head_branch": "topic"}, "1"), {})

    def test_only_this_attempts_fingerprint_counts(self) -> None:
        stub = self.stub({"repos/o/r/actions/runs/9/artifacts": {"artifacts": [{"name": "build-inputs-fp1-3"}]}})
        self.assertEqual(media.admitted_build_run("o/r", {"id": 9, "head_branch": "t"}, "2"), {})
        self.assertFalse([call for call in stub.calls if "workflows/ci.yml/runs" in call])

    def test_a_rerun_attempt_uses_the_fingerprint_changes_published_earlier(self) -> None:
        self.stub({"repos/o/r/actions/runs/9/artifacts": {"artifacts": [
            {"name": "build-inputs-new-2"}, {"name": "build-inputs-old-1"}, {"name": "build-inputs-later-4"}]}})
        asked = []
        import types
        finder = types.ModuleType("find_admitted_build")
        finder.admitted_run = lambda _read, _repo, _branch, fingerprint, _run: asked.append(fingerprint)

        class Loader:
            @staticmethod
            def exec_module(module):
                module.admitted_run = finder.admitted_run

        from unittest import mock
        with mock.patch.object(importlib.util, "spec_from_file_location", lambda *_: types.SimpleNamespace(
                                   name="find_admitted_build", loader=Loader)), \
                mock.patch.object(importlib.util, "module_from_spec", lambda _spec: types.ModuleType("f")):
            media.admitted_build_run("o/r", {"id": 9, "head_branch": "t"}, "3")
        self.assertEqual(asked, ["new"])

    def test_an_api_error_in_the_lookup_is_unknown(self) -> None:
        def refuse():
            raise RuntimeError("HTTP 403")

        self.stub({"repos/o/r/actions/runs/9/artifacts": {"artifacts": [{"name": "build-inputs-fp1-1"}]},
                   "repos/o/r/actions/workflows/ci.yml/runs": refuse})
        # Unknown, not "main's build": that would compile.
        self.assertEqual(media.admitted_build_run("o/r", {"id": 9, "head_branch": "topic"}, "1"), {"unknown": True})

    def test_the_section_names_the_build_the_tour_loaded(self) -> None:
        manifest = {"tour": "t", "result": "passed", "build_sha": "c" * 40, "run_url": "https://x"}
        self.assertIn(f"on the app CI built for `{'c' * 8}`", media.section("o/r", 1, HEAD, [manifest]))


class PlanTests(StubbedTest):
    EARLIER = "c" * 40

    def stub_calls(self) -> list[str]:
        return self._stub.calls

    def plan(self, answers: dict[str, object], env: dict[str, str], event: dict | None = None) -> dict[str, str]:
        import os
        import tempfile
        if event is not None:
            payload = tempfile.NamedTemporaryFile("w", suffix=".json", delete=False)
            json.dump(event, payload)
            payload.close()
            self.addCleanup(os.unlink, payload.name)
            env = {**env, "GITHUB_EVENT_PATH": payload.name}
        else:
            env = {"GITHUB_EVENT_PATH": "", **env}
        self._stub = self.stub({"repos/o/r/pulls/42/files": [[{"filename": "Sources/App.swift"}]],
                                "repos/o/r/pulls/42": {"head": {"sha": HEAD, "repo": {"full_name": "o/r"}}, "body": ""},
                                **answers})
        original = media.head_scenarios
        media.head_scenarios = lambda _sha: scenarios(sidebar_and_chrome_tour=["Sources/**"])
        self.addCleanup(setattr, media, "head_scenarios", original)
        with tempfile.NamedTemporaryFile("r", suffix=".out") as out:
            keys = {"GITHUB_OUTPUT": out.name, "PR": "42", "SOURCE_RUN_ID": "", **env}
            saved = {key: os.environ.get(key) for key in keys}
            os.environ.update(keys)
            try:
                media.plan("o/r")
            finally:
                for key, value in saved.items():
                    os.environ.pop(key, None) if value is None else os.environ.__setitem__(key, value)
            return dict(line.split("=", 1) for line in out.read().splitlines())

    def test_a_manual_dispatch_while_ci_runs_leaves_it_to_the_completed_run(self) -> None:
        running = {"id": 9, "run_attempt": 1, "head_sha": HEAD, "status": "in_progress", "created_at": "t"}
        outputs = self.plan({"repos/o/r/actions/workflows/ci.yml/runs": {"workflow_runs": [running]}}, {})
        self.assertEqual(json.loads(outputs["run"]), [])

    def test_a_draft_gets_no_tours_from_its_ci_run(self) -> None:
        run = {"id": 9, "run_attempt": 1, "head_sha": HEAD, "event": "pull_request",
               "path": media.CI_WORKFLOW_PATH, "head_repository": {"full_name": "o/r"},
               "pull_requests": [{"number": 42}], "status": "completed"}
        draft = {"head": {"sha": HEAD, "repo": {"full_name": "o/r"}}, "body": "", "draft": True}
        outputs = self.plan({"repos/o/r/actions/runs/9": run, "repos/o/r/pulls/42": draft},
                            {"SOURCE_RUN_ID": "9", "SOURCE_RUN_ATTEMPT": "1"})
        self.assertEqual(json.loads(outputs["run"]), [])
        self.assertNotIn("repos/o/r/pulls/42/files?per_page=100", self.stub_calls())

    def test_a_dispatch_still_tours_a_draft(self) -> None:
        draft = {"head": {"sha": HEAD, "repo": {"full_name": "o/r"}}, "body": "", "draft": True}
        outputs = self.plan({"repos/o/r/actions/workflows/ci.yml/runs": {"workflow_runs": []},
                             "repos/o/r/pulls/42": draft}, {})
        self.assertEqual(json.loads(outputs["run"]), ["sidebar-and-chrome-tour"])

    def test_a_manual_dispatch_without_a_ci_run_still_tours_the_head(self) -> None:
        outputs = self.plan({"repos/o/r/actions/workflows/ci.yml/runs": {"workflow_runs": []}}, {})
        self.assertEqual(outputs["build_sha"], HEAD)
        self.assertEqual(json.loads(outputs["run"]), ["sidebar-and-chrome-tour"])

    def test_a_tour_only_push_tours_the_earlier_build(self) -> None:
        run = {"id": 9, "run_attempt": 1, "head_sha": HEAD, "head_branch": "topic", "event": "pull_request",
               "path": media.CI_WORKFLOW_PATH, "head_repository": {"full_name": "o/r"},
               "pull_requests": [{"number": 42}], "status": "completed"}
        original = media.admitted_build_run
        media.admitted_build_run = lambda _repo, _run, _attempt: {"head_sha": self.EARLIER}
        self.addCleanup(setattr, media, "admitted_build_run", original)
        outputs = self.plan({
            "repos/o/r/actions/runs/9/attempts/1/jobs": {"jobs": [
                {"name": "Dogfood build #42", "status": "completed", "conclusion": "success"},
                {"name": "macos", "status": "completed", "conclusion": "skipped"},
                {"name": "Fast static checks", "status": "completed", "conclusion": "success"}]},
            "repos/o/r/actions/runs/9": run}, {"SOURCE_RUN_ID": "9", "SOURCE_RUN_ATTEMPT": "1"})
        self.assertEqual(outputs["build_sha"], self.EARLIER)

    def test_a_ci_retry_does_not_dispatch_duplicate_media(self) -> None:
        run = {"id": 9, "run_attempt": 2, "head_sha": HEAD, "event": "pull_request",
               "path": media.CI_WORKFLOW_PATH, "head_repository": {"full_name": "o/r"},
               "pull_requests": [{"number": 42}], "status": "completed"}
        outputs = self.plan({"repos/o/r/actions/runs/9": run},
                            {"SOURCE_RUN_ID": "9", "SOURCE_RUN_ATTEMPT": "2"})
        self.assertEqual(json.loads(outputs["run"]), [])

    def test_a_pull_request_on_mains_build_adopts_mains_build(self) -> None:
        merge = "c" * 40
        run = {"id": 9, "run_attempt": 1, "head_sha": HEAD, "head_branch": "topic", "event": "pull_request",
               "path": media.CI_WORKFLOW_PATH, "head_repository": {"full_name": "o/r"},
               "pull_requests": [{"number": 42}], "status": "completed",
               "referenced_workflows": [{"ref": "refs/pull/42/merge", "sha": merge}]}
        original = media.admitted_build_run
        media.admitted_build_run = lambda _repo, _run, _attempt: {}
        self.addCleanup(setattr, media, "admitted_build_run", original)
        outputs = self.plan({
            "repos/o/r/actions/runs/9/attempts/1/jobs": {"jobs": [
                {"name": "Dogfood build #42", "status": "completed", "conclusion": "success"},
                {"name": "macos", "status": "completed", "conclusion": "skipped"},
                {"name": "Fast static checks", "status": "completed", "conclusion": "success"}]},
            "repos/o/r/actions/runs/9": run}, {"SOURCE_RUN_ID": "9", "SOURCE_RUN_ATTEMPT": "1"})
        self.assertEqual((outputs["build_sha"], outputs["compile"]), (HEAD, media.ADOPT_MAIN))
        # The merge CI tested is what main's build stood in for.
        self.assertEqual(outputs["merge_sha"], merge)
        self.assertEqual(json.loads(outputs["run"]), ["sidebar-and-chrome-tour"])

    def test_app_changes_follow_cis_build_inputs(self) -> None:
        self.assertTrue(media.reaches_app("config/IrohRelayPolicyProduction.xcconfig"))
        self.assertTrue(media.reaches_app("Sources/ContentView.swift"))
        self.assertTrue(media.reaches_app("Packages/Shared/CmuxAuthRuntime/Sources/A.swift"))
        for path in ("CLI/cmux.swift", "cmuxTests/AppTests.swift", "docs/a.md", "web/app/page.tsx", "tests/test_x.py", "scripts/ci/pr_media.py"):
            with self.subTest(path=path):
                self.assertFalse(media.reaches_app(path))

    def test_a_pull_request_no_tour_shows_gets_no_media(self) -> None:
        outputs = self.plan({"repos/o/r/actions/workflows/ci.yml/runs": {"workflow_runs": []},
                             "repos/o/r/pulls/42/files": [[{"filename": "CLI/cmux.swift"}]]}, {})
        self.assertEqual(outputs["run"], "[]")

    def test_an_automatic_run_without_a_build_tours_nothing(self) -> None:
        run = {"id": 9, "run_attempt": 1, "head_sha": HEAD, "event": "pull_request", "status": "completed",
               "path": media.CI_WORKFLOW_PATH, "head_repository": {"full_name": "o/r"},
               "pull_requests": [{"number": 42}]}
        outputs = self.plan({
            "repos/o/r/actions/runs/9/attempts/1/jobs": {"jobs": [
                {"name": "Dogfood build #42", "status": "completed", "conclusion": "skipped"}]},
            "repos/o/r/actions/runs/9": run}, {"SOURCE_RUN_ID": "9", "SOURCE_RUN_ATTEMPT": "1"})
        self.assertEqual(outputs["run"], "[]")


    # 2026-11-25: plan ran on every finished PR CI run (about 313 an hour) and spent the route App's hour
    # (pr-media.yml's plan job went red 309 times an hour on its refusal); risk tier then grades on
    # GITHUB_TOKEN. Most plans end at "changes nothing a tour shows", after reading the build state first.
    SOURCE = {"id": 9, "run_attempt": 1, "head_sha": HEAD, "head_branch": "topic", "event": "pull_request",
              "path": media.CI_WORKFLOW_PATH, "head_repository": {"full_name": "o/r"},
              "pull_requests": [{"number": 42}], "status": "completed", "referenced_workflows": []}
    BUILT_JOBS = {"jobs": [{"name": "Dogfood build #42", "status": "completed", "conclusion": "skipped"},
                           {"name": "macos / macOS compile admission", "status": "completed", "conclusion": "success"}]}

    def test_a_ci_run_no_tour_shows_reads_only_the_pull_request_and_its_files(self) -> None:
        outputs = self.plan({"repos/o/r/actions/runs/9": self.SOURCE,
                             "repos/o/r/actions/runs/9/attempts/1/jobs": self.BUILT_JOBS,
                             "repos/o/r/pulls/42/files": [[{"filename": "CLI/cmux.swift"}]]},
                            {"SOURCE_RUN_ID": "9", "SOURCE_RUN_ATTEMPT": "1"}, event={"workflow_run": self.SOURCE})
        self.assertEqual(outputs["run"], "[]")
        self.assertEqual(self.stub_calls(), ["repos/o/r/pulls/42", "repos/o/r/pulls/42/files?per_page=100"])

    def test_the_event_payload_stands_in_for_the_source_run_read(self) -> None:
        outputs = self.plan({"repos/o/r/actions/runs/9/attempts/1/jobs": self.BUILT_JOBS},
                            {"SOURCE_RUN_ID": "9", "SOURCE_RUN_ATTEMPT": "1"}, event={"workflow_run": self.SOURCE})
        self.assertEqual((outputs["build_sha"], outputs["compile"]), (HEAD, media.ADOPT_CI))
        self.assertEqual(json.loads(outputs["run"]), ["sidebar-and-chrome-tour"])
        self.assertNotIn("repos/o/r/actions/runs/9", self.stub_calls())

    def test_a_payload_for_another_run_is_read_from_the_api(self) -> None:
        outputs = self.plan({"repos/o/r/actions/runs/9/attempts/1/jobs": self.BUILT_JOBS,
                             "repos/o/r/actions/runs/9": self.SOURCE},
                            {"SOURCE_RUN_ID": "9", "SOURCE_RUN_ATTEMPT": "1"},
                            event={"workflow_run": {**self.SOURCE, "id": 8}})
        self.assertEqual(json.loads(outputs["run"]), ["sidebar-and-chrome-tour"])
        self.assertIn("repos/o/r/actions/runs/9", self.stub_calls())


class CacheAndMergeTests(StubbedTest):
    def test_only_a_tour_that_ran_counts_as_published(self) -> None:
        import base64
        def content(manifest: dict) -> dict:
            return {"content": base64.b64encode(json.dumps(manifest).encode()).decode()}
        self.stub({"repos/o/r/contents/": content({"tour": "t", "result": "not run"})})
        self.assertIsNone(media.published("o/r", 1, HEAD, "t"))
        self.stub({"repos/o/r/contents/": content({"tour": "t", "run_url": "https://x"})})
        self.assertEqual(media.published("o/r", 1, HEAD, "t")["run_url"], "https://x")

    def test_built_merge_reads_the_merge_ci_checked_out(self) -> None:
        merge = "b" * 40
        run = {"referenced_workflows": [{"ref": "refs/pull/7/merge", "sha": merge},
                                        {"ref": "refs/heads/main", "sha": "c" * 40}]}
        self.assertEqual(media.built_merge(run), merge)
        self.assertEqual(media.built_merge({"referenced_workflows": []}), "")


class UploaderTests(unittest.TestCase):
    def test_uploads_go_through_the_pr_media_tool(self) -> None:
        import inspect
        tool = media.uploader()
        self.assertEqual(list(inspect.signature(tool.put_file).parameters)[:5],
                         ["repo", "branch", "path", "local", "message"])
        self.assertLess(media.GIF_MAX_BYTES, tool.INLINE_MAX_BYTES)


class RefusedTests(StubbedTest):
    def test_a_run_that_refused_to_compile_is_recognised(self) -> None:
        step = {"name": media.REFUSE_STEP, "conclusion": "failure"}
        self.stub({"repos/o/r/actions/runs/3/jobs": {"jobs": [{"name": "build", "steps": [step]}]}})
        self.assertTrue(media.refused_to_compile("o/r", "3"))
        self.stub({"repos/o/r/actions/runs/3/jobs": {"jobs": [{"name": "build", "steps": [{**step, "conclusion": "skipped"}]}]}})
        self.assertFalse(media.refused_to_compile("o/r", "3"))

    def test_the_step_name_matches_test_e2e(self) -> None:
        self.assertIn(f"- name: {media.REFUSE_STEP}", (ROOT / ".github/workflows/test-e2e.yml").read_text())


class ReadTokenTests(unittest.TestCase):
    def test_an_expired_read_token_falls_back_to_the_job_token(self) -> None:
        from unittest import mock
        seen = []

        def run(args, env=None, **_):
            seen.append((env or {}).get("GH_TOKEN"))
            import subprocess
            if env:
                return subprocess.CompletedProcess(args, 1, "", "HTTP 401: Bad credentials")
            return subprocess.CompletedProcess(args, 0, '{"ok": true}', "")

        with mock.patch.dict(os.environ, {"READ_TOKEN": "app"}), mock.patch.object(media.subprocess, "run", run):
            self.assertEqual(media.gh_json(["x"]), {"ok": True})
        self.assertEqual(seen, ["app", None])


class PaginateWithoutSlurpTests(unittest.TestCase):
    def test_pages_are_split_without_asking_gh_for_slurp(self) -> None:
        # The pool's JIT runners carry a gh older than 2.48, which has no
        # --slurp (main, 2026-11-28, run 46120643203: "unknown flag: --slurp").
        from unittest import mock
        import subprocess
        seen = []

        def run(args, env=None, **_):
            seen.append(args)
            if "--slurp" in args:
                return subprocess.CompletedProcess(args, 1, "", "unknown flag: --slurp")
            return subprocess.CompletedProcess(args, 0, '[{"filename": "a"}]\n[{"filename": "b"}][]', "")

        with mock.patch.dict(os.environ, {"READ_TOKEN": ""}), mock.patch.object(media.subprocess, "run", run):
            pages = media.gh_json(["repos/o/r/pulls/1/files?per_page=100", "--paginate", "--slurp"])
        self.assertEqual(pages, [[{"filename": "a"}], [{"filename": "b"}], []])
        self.assertNotIn("--slurp", seen[0])
        self.assertEqual(media.json_pages(""), [])

    def test_the_head_fetch_does_not_recurse_into_submodules(self) -> None:
        source = (ROOT / "scripts/ci/pr_media.py").read_text()
        self.assertIn('"fetch", "--no-tags", "--recurse-submodules=no"', source)


class UploadRetryTests(unittest.TestCase):
    def test_a_lost_race_is_retried(self) -> None:
        calls = []

        class Tool:
            MediaError = RuntimeError

            @staticmethod
            def put_file(*args):
                calls.append(args)
                if len(calls) < 3:
                    raise RuntimeError("409")

        media.upload(Tool, "o/r", "1/x/t/a.png", Path("a.png"), "m", sleep=lambda _: None)
        self.assertEqual(len(calls), 3)

    def test_a_privacy_refusal_is_never_retried(self) -> None:
        tool = media.uploader()
        calls, sleeps = [], []

        def refuse(*args):
            calls.append(args)
            raise tool.PrivacyError("refused 1 file(s) that show private names: 1/x/t/a.png")

        tool.put_file = refuse
        with self.assertRaises(tool.PrivacyError):
            media.upload(tool, "o/r", "1/x/t/a.png", Path("a.png"), "m", sleep=sleeps.append)
        self.assertEqual((len(calls), sleeps), (1, []))


class TourCacheTests(StubbedTest):
    merge_sha = ""

    def run_tour(self, conclusion: str, media_made: dict, compile_mode: str = "ci",
                 adopt_status: int = 0, refused: bool = False) -> dict:
        import tempfile
        self.stub({})
        commands = self.commands = []
        self.stopped = self.waits = 0
        test = self

        class FakeDispatch:
            def __init__(self, repository):
                self.run_id, self.tested, self.completed = None, None, None

            def start(self, command):
                commands.append(command)
                adopting = self.adopting = "--adopt-only" in command
                self.run_id = None if adopting and adopt_status else "7"
                return adopt_status if adopting else 0

            def cancel(self, *_):
                pass

            def stop(self):
                test.stopped += 1

            def wait(self):
                test.waits += 1
                return {"conclusion": "failure" if refused and self.adopting else conclusion}

        originals = (media.Dispatch, media.refused_to_compile, media.tour_media)
        media.Dispatch = FakeDispatch
        media.refused_to_compile = lambda *_: refused
        media.tour_media = lambda *_: media_made
        self.addCleanup(lambda: (setattr(media, "Dispatch", originals[0]),
                                 setattr(media, "refused_to_compile", originals[1]),
                                 setattr(media, "tour_media", originals[2])))
        import signal
        for signum in (signal.SIGINT, signal.SIGTERM):
            self.addCleanup(signal.signal, signum, signal.getsignal(signum))
        with tempfile.TemporaryDirectory() as tmp:
            media.tour("o/r", "t", Path(tmp) / "s.json", HEAD, Path(tmp) / "out", compile_mode,
                       merge_sha=self.merge_sha)
            return json.loads((Path(tmp) / "out/manifest.json").read_text())

    def test_only_a_verdict_with_media_is_cached(self) -> None:
        made = {"gif": "tour.gif", "shots": [], "failures": []}
        self.assertIn("run_url", self.run_tour("success", made))
        self.assertIn("run_url", self.run_tour("failure", made))
        for conclusion, found in (("cancelled", made), ("success", {"shots": [], "note": "no frames"})):
            with self.subTest(conclusion=conclusion):
                manifest = self.run_tour(conclusion, found)
                self.assertNotIn("run_url", manifest)
                self.assertIn("log_url", manifest)

    def test_no_loadable_ci_build_is_skipped_not_compiled(self) -> None:
        for mode in (media.ADOPT_CI, media.ADOPT_MAIN):
            for adopt_status, refused in ((media.UNLOADABLE_PRODUCT_EXIT, False), (0, True)):
                with self.subTest(mode=mode, adopt_status=adopt_status, refused=refused):
                    manifest = self.run_tour("success", {"gif": "tour.gif", "shots": []}, mode, adopt_status, refused)
                    self.assertEqual(["--adopt-only" in command for command in self.commands], [True])
                    self.assertNotIn("compiled", manifest)
                    self.assertEqual(manifest["result"], "not run")
                    self.assertTrue(manifest["note"].startswith("skipped:"))

    def test_mains_build_is_adopted_through_the_dispatcher(self) -> None:
        self.run_tour("success", {"gif": "tour.gif", "shots": []}, media.ADOPT_MAIN)
        self.assertIn("--adopt-main", self.commands[0])
        self.assertEqual(self.commands[0][self.commands[0].index("--ref") + 1], HEAD)
        self.merge_sha = "c" * 40
        manifest = self.run_tour("success", {"gif": "tour.gif", "shots": []}, media.ADOPT_MAIN)
        self.assertEqual(self.commands[0][self.commands[0].index("--ref") + 1], self.merge_sha)
        self.assertEqual(manifest["tested_sha"], self.merge_sha)
        manifest = self.run_tour("success", {}, media.ADOPT_MAIN, refused=True)
        self.assertIn("main's build", manifest["note"])
        self.merge_sha = ""
        self.run_tour("success", {"gif": "tour.gif", "shots": []}, media.ADOPT_CI)
        self.assertNotIn("--adopt-main", self.commands[0])

    def test_no_ci_build_yet_never_compiles(self) -> None:
        manifest = self.run_tour("success", {}, media.ADOPT_CI, media.NO_PRODUCT_EXIT)
        self.assertEqual(len(self.commands), 1)
        self.assertNotIn("compiled", manifest)
        self.assertTrue(manifest["note"].startswith("skipped: CI left no app build"))

    def test_a_reuse_error_is_not_a_refusal(self) -> None:
        original = media.failed_steps
        media.failed_steps = lambda *_: {media.REUSE_ERROR_STEP}
        self.addCleanup(setattr, media, "failed_steps", original)
        manifest = self.run_tour("failure", {"gif": "tour.gif", "shots": []})
        self.assertEqual(len(self.commands), 1)
        self.assertEqual(manifest["result"], "not run")
        self.assertIn("reuse error", manifest["note"])

    def test_the_reuse_error_step_tells_errors_from_misses(self) -> None:
        import subprocess
        workflow = yaml.safe_load((ROOT / ".github/workflows/test-e2e.yml").read_text())
        step = next(step for job in workflow["jobs"].values() for step in job.get("steps", [])
                    if step.get("name") == media.REUSE_ERROR_STEP)
        cases = [("success", "miss", "no_matching_contract_artifact,artifact_expired", 0),
                 ("success", "miss", "", 0),
                 ("success", "miss", "artifact_expired,artifact_listing_unavailable", 1),
                 ("success", "miss", "fingerprint_unavailable", 1),
                 ("success", "fallback", "reuse_api_or_validation_error", 1),
                 ("failure", "", "", 1)]
        for outcome, reason, misses, expected in cases:
            with self.subTest(outcome=outcome, reason=reason, misses=misses):
                done = subprocess.run(["bash", "-eo", "pipefail", "-c", step["run"]], capture_output=True, text=True,
                                      env={"PATH": os.environ["PATH"], "OUTCOME": outcome, "REASON": reason,
                                           "MISSES": misses})
                self.assertEqual(done.returncode, expected, done.stdout + done.stderr)

    def test_the_reuse_error_step_is_named_as_in_test_e2e(self) -> None:
        workflow = (ROOT / ".github/workflows/test-e2e.yml").read_text()
        self.assertIn(f"- name: {media.REUSE_ERROR_STEP}", workflow)

    def test_the_adopt_run_is_waited_for_once(self) -> None:
        self.run_tour("success", {"gif": "tour.gif", "shots": []})
        self.assertEqual(self.waits, 1)

    def test_a_compiled_verdict_is_cached_even_without_media(self) -> None:
        manifest = self.run_tour("failure", {"shots": [], "note": "no frames"}, "now")
        self.assertIn("run_url", manifest)

    def test_losing_track_of_the_adopt_run_stops_it(self) -> None:
        def boom(*_):
            raise RuntimeError("HTTP 401")

        original = media.refused_after
        media.refused_after = boom
        self.addCleanup(setattr, media, "refused_after", original)
        manifest = self.run_tour("success", {})
        self.assertEqual(len(self.commands), 1)
        self.assertEqual(self.stopped, 1)
        self.assertTrue(manifest["note"].startswith("skipped: could not follow"))

    def test_compile_now_skips_the_adopt_attempt(self) -> None:
        self.run_tour("success", {"gif": "tour.gif", "shots": []}, "now")
        self.assertEqual(["--adopt-only" in command for command in self.commands], [False])


class PublishTests(StubbedTest):
    def comment(self, body: str) -> list[list[dict]]:
        return [[{"id": 5, "user": {"login": "github-actions[bot]"}, "body": body}]]

    def publish(self, tmp: Path, head: str, comments, **extra) -> GitHubStub:
        folder = tmp / "sidebar-and-chrome-tour"
        folder.mkdir()
        (folder / "tour.gif").write_bytes(b"GIF89a")
        (folder / "manifest.json").write_text(json.dumps(
            {"tour": "sidebar-and-chrome-tour", "result": "not run", "note": "skipped", "gif": "tour.gif", "shots": [],
             **extra}))
        stub = self.stub({"repos/o/r/pulls/1": {"head": {"sha": head}}, "repos/o/r/issues/1/comments": comments})
        stub.uploads = []

        class Tool:
            MediaError = RuntimeError

            @staticmethod
            def put_file(repo, branch, path, local, message):
                stub.uploads.append((repo, branch, path, local.read_bytes(), message))

        original = media.uploader
        media.uploader = lambda: Tool
        self.addCleanup(setattr, media, "uploader", original)
        media.publish("o/r", 1, HEAD, ["sidebar-and-chrome-tour"], tmp)
        return stub

    def test_a_tour_that_did_not_run_uploads_no_manifest_but_still_shows_its_note(self) -> None:
        import tempfile
        with tempfile.TemporaryDirectory() as tmp:
            stub = self.publish(Path(tmp), HEAD, self.comment(f"{media.DOGFOOD_MARKER}\nof `{HEAD}`"),
                                log_url="https://x/runs/1")
        uploaded = [path for _, _, path, _, _ in stub.uploads]
        self.assertEqual(uploaded, [f"1/{HEAD[:8]}/sidebar-and-chrome-tour/tour.gif"])
        self.assertEqual({branch for _, branch, _, _, _ in stub.uploads}, {"pr-media"})
        self.assertEqual(stub.uploads[0][4], f"pr-media: sidebar-and-chrome-tour at {HEAD[:8]}")
        self.assertNotIn("PR #1", stub.uploads[0][4])
        self.assertTrue(any(w[:4] == ["gh", "api", "-X", "PATCH"] for w in stub.writes))

    @staticmethod
    def patched_body(stub: GitHubStub) -> str:
        return next(body for args, body in zip(stub.writes, stub.inputs) if args[:4] == ["gh", "api", "-X", "PATCH"])

    def test_a_tour_that_never_dispatched_still_says_why(self) -> None:
        import tempfile
        with tempfile.TemporaryDirectory() as tmp:
            stub = self.publish(Path(tmp), HEAD, self.comment(f"{media.DOGFOOD_MARKER}\nof `{HEAD}`"),
                                note="skipped: because")
        self.assertIn("<br>skipped: because", self.patched_body(stub))

    def test_a_tour_job_that_left_nothing_gets_a_skip_line(self) -> None:
        import tempfile
        with tempfile.TemporaryDirectory() as tmp:
            stub = self.stub({"repos/o/r/pulls/1": {"head": {"sha": HEAD}},
                              "repos/o/r/issues/1/comments": self.comment(f"{media.DOGFOOD_MARKER}\nof `{HEAD}`")})
            original = media.uploader
            media.uploader = lambda: None
            self.addCleanup(setattr, media, "uploader", original)
            media.publish("o/r", 1, HEAD, ["sidebar-and-chrome-tour"], Path(tmp))
        self.assertIn("<br>skipped: the tour job left no result", self.patched_body(stub))

    def test_a_media_only_comment_is_updated_for_a_new_head(self) -> None:
        import tempfile
        old = media.section("o/r", 1, "e" * 40, [{"tour": "t", "result": "passed"}])
        with tempfile.TemporaryDirectory() as tmp:
            stub = self.publish(Path(tmp), HEAD, self.comment(f"{media.DOGFOOD_MARKER}\n{old}"),
                                note="skipped: because")
        body = self.patched_body(stub)
        self.assertIn(f"Dogfood tours of `{HEAD[:8]}`", body)
        self.assertNotIn("e" * 8, body)

    def test_a_moved_head_is_left_alone(self) -> None:
        import tempfile
        with tempfile.TemporaryDirectory() as tmp:
            stub = self.publish(Path(tmp), "f" * 40, self.comment(f"{media.DOGFOOD_MARKER}\n**Dogfood build** of `{HEAD}`"))
        self.assertFalse(any(w[:4] == ["gh", "api", "-X", "PATCH"] for w in stub.writes))
        self.assertFalse(any(w[:4] == ["gh", "api", "-X", "POST"] for w in stub.writes))

    def test_a_dogfood_build_of_an_older_head_does_not_hold_media_back(self) -> None:
        # The dogfood build is opt-in (the dev-build label); a comment left by
        # an older labelled push, or a failed dogfood job, must not block media.
        import tempfile
        with tempfile.TemporaryDirectory() as tmp:
            stub = self.publish(Path(tmp), HEAD, self.comment(f"{media.DOGFOOD_MARKER}\n**Dogfood build** of `{'e' * 40}`"))
        self.assertIn(f"Dogfood tours of `{HEAD[:8]}`", self.patched_body(stub))


class CommentTests(unittest.TestCase):
    def manifest(self) -> dict:
        return {"tour": "sidebar-and-chrome-tour", "head_sha": HEAD, "result": "passed",
                "run_url": "https://github.com/manaflow-ai/cmux/actions/runs/1", "gif": "tour.gif",
                "shots": [{"name": "split-right", "file": "split-right.png"}]}

    def test_section_embeds_raw_urls_labelled_with_tour_and_sha(self) -> None:
        text = media.section(REPO, 42, HEAD, [self.manifest()])
        base = f"https://raw.githubusercontent.com/{REPO}/pr-media/42/{HEAD[:8]}/sidebar-and-chrome-tour"
        self.assertIn(f'src="{base}/tour.gif"', text)
        self.assertIn(f'src="{base}/split-right.png"', text)
        self.assertIn(f"sidebar-and-chrome-tour split-right at {HEAD[:8]}", text)
        self.assertTrue(text.startswith(media.SECTION_START) and text.endswith(media.SECTION_END))
        self.assertNotIn("—", text)

    def test_merge_section_replaces_in_place_and_keeps_the_dogfood_link(self) -> None:
        body = f"{media.DOGFOOD_MARKER}\n**Dogfood build** of `x`\n"
        once = media.merge_section(body, media.section(REPO, 42, HEAD, [self.manifest()]))
        twice = media.merge_section(once, media.section(REPO, 42, HEAD, [{**self.manifest(), "result": "failure"}]))
        self.assertTrue(twice.startswith(body.rstrip()))
        self.assertEqual(twice.count(media.SECTION_START), 1)
        self.assertIn("failure", twice)

    def test_override_line_parsing(self) -> None:
        self.assertIsNone(media.parse_override("no line here"))
        self.assertEqual(media.parse_override("Dogfood-tours: a b,c"), ["a", "b", "c"])
        self.assertEqual(media.parse_override("DOGFOOD-TOURS: None"), [])


class WorkflowTests(unittest.TestCase):
    def test_trust_boundary(self) -> None:
        document = yaml.safe_load(WORKFLOW.read_text())
        self.assertEqual(document["permissions"], {})
        self.assertEqual(document[True]["workflow_run"]["workflows"], ["CI"])
        jobs = document["jobs"]
        for job in jobs.values():
            for step in job["steps"]:
                checkout = step.get("uses", "").startswith("actions/checkout@")
                if checkout:
                    self.assertEqual(step["with"]["ref"], "${{ github.event.repository.default_branch }}")
                    self.assertIs(step["with"]["persist-credentials"], False)
                # Values from the pull request reach scripts only through the environment.
                self.assertNotIn("needs.plan.outputs", str(step.get("run", "")))
                self.assertNotIn("matrix.tour", str(step.get("run", "")))
        self.assertNotIn("contents", {k for k, v in jobs["tour"]["permissions"].items() if v == "write"})
        self.assertEqual(jobs["publish"]["permissions"], {"contents": "write", "pull-requests": "write"})
        self.assertIn("head_repository.full_name == github.repository", jobs["plan"]["if"])
        tour_step = next(step for step in jobs["tour"]["steps"] if "pr_media.py tour" in step.get("run", ""))
        self.assertTrue(tour_step["run"].startswith("exec "), tour_step["run"])

    def test_feat_cmux_next_ci_runs_start_no_plan(self) -> None:
        # feat-cmux-next has no tours, so its CI runs never ask for a planner runner.
        jobs = yaml.safe_load(WORKFLOW.read_text())["jobs"]
        condition = jobs["plan"]["if"]
        self.assertIn("github.event.workflow_run.pull_requests[0].base.ref != 'feat-cmux-next'", condition)
        # The git-only gate in front of plan takes no runner for them either.
        self.assertIn("github.event.workflow_run.pull_requests[0].base.ref != 'feat-cmux-next'", jobs["gate"]["if"])
        self.assertIn("github.event_name == 'workflow_dispatch' ||", condition)

    def test_gate_names_the_dogfood_job(self) -> None:
        name = yaml.safe_load(CI.read_text())["jobs"]["dogfood-build"]["name"]
        self.assertTrue(name.startswith(media.DOGFOOD_JOB_PREFIX), name)
        self.assertIn(media.DOGFOOD_MARKER, CI.read_text())

    def test_the_guard_lane_renders_with_the_workflows_pillow(self) -> None:
        import re
        pins = [re.findall(r"pillow==[0-9.]+", path.read_text())
                for path in (WORKFLOW, ROOT / ".github/workflows/ci-guards.yml")]
        self.assertEqual(len(set(pins[0] + pins[1])), 1, pins)
        self.assertTrue(pins[0] and pins[1])

    def test_each_tours_folder_survives_the_artifact_hand_off(self) -> None:
        # A download of one artifact lands without a per-artifact folder, so the
        # archive itself must hold <tour>/ (seen on a single-tour run).
        workflow = yaml.safe_load(WORKFLOW.read_text())
        keep = next(step for step in workflow["jobs"]["tour"]["steps"] if "upload-artifact" in str(step.get("uses")))
        fetch = next(step for step in workflow["jobs"]["publish"]["steps"]
                     if "download-artifact" in str(step.get("uses")))
        self.assertEqual(keep["with"]["path"], "${{ runner.temp }}/media")
        self.assertIs(fetch["with"]["merge-multiple"], True)
        self.assertEqual(fetch["with"]["path"], "${{ runner.temp }}/media")

    def test_label_event_ci_runs_plan_nothing_and_ready_dispatches(self) -> None:
        # A label-event CI run re-tests a tested head: ci.yml marks its run-name, and the plan job skips it.
        ci_run_name = yaml.safe_load(CI.read_text())["run-name"]
        self.assertIn("';trigger=label'", ci_run_name)
        self.assertIn("github.event.label.name != 'dev-build'", ci_run_name)
        plan_if = yaml.safe_load(WORKFLOW.read_text())["jobs"]["plan"]["if"]
        self.assertIn("!endsWith(github.event.workflow_run.display_title, ';trigger=label')", plan_if)
        # A draft marked ready (CI starts no run) is planned by a dispatch instead.
        ready = yaml.safe_load((WORKFLOW.parent / "pr-media-ready.yml").read_text())
        self.assertEqual(ready[True]["pull_request_target"]["types"], ["ready_for_review"])
        job = ready["jobs"]["dispatch"]
        self.assertEqual(job["permissions"], {"actions": "write"})
        self.assertIn("head.repo.full_name == github.repository", job["if"])
        self.assertTrue(all("uses" not in step for step in job["steps"]))
        self.assertIn("gh workflow run pr-media.yml", job["steps"][0]["run"])

    def test_media_is_never_part_of_the_ci_verdict(self) -> None:
        self.assertNotIn("pr-media", CI.read_text())


class AdoptOnlyTests(unittest.TestCase):
    def test_adopts_on_matches_the_product_family(self) -> None:
        spec = importlib.util.spec_from_file_location("focused_dispatch_for_media", ROOT / "scripts/ci/dispatch-focused-test.py")
        assert spec and spec.loader
        sys.path.insert(0, str(ROOT / "scripts/ci"))
        dispatch = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(dispatch)
        self.assertTrue(dispatch.adopts_on("blacksmith-12vcpu-macos-26", "blacksmith-6vcpu-macos-26"))
        self.assertFalse(dispatch.adopts_on("glaeda-std-xcode-26.6", "blacksmith-6vcpu-macos-26"))
        self.assertTrue(dispatch.adopts_on("glaeda-std-xcode-26.6", "glaeda-std-xcode-26.6"))
        self.assertFalse(dispatch.adopts_on(None, "glaeda-std-xcode-26.6"))
        self.assertEqual(dispatch.NO_PRODUCT_EXIT, media.NO_PRODUCT_EXIT)


if __name__ == "__main__":
    unittest.main(buffer=True)
