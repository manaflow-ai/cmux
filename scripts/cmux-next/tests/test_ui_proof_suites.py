#!/usr/bin/env python3
"""Unit and real-PR replay tests for Host-World scenario-driven PR UI-proof selection and fixture loading."""
from __future__ import annotations

import json
import multiprocessing
import os
import subprocess
import sys
import tempfile
import threading
import unittest
from pathlib import Path

SCRIPTS_DIR = Path(__file__).resolve().parents[1]
REPO_ROOT = SCRIPTS_DIR.parents[1]
sys.path.insert(0, str(SCRIPTS_DIR))

import ui_proof_suites as ups  # noqa: E402


_FORK_CLASSES = {}
_FORK_METHODS = []
_FORK_RESULTS = {}
_FORK_STARTED = False


def _usable_cpus():
    try:
        return max(1, len(os.sched_getaffinity(0)))
    except (AttributeError, OSError):
        return max(1, os.cpu_count() or 1)


def _fork_case(cls_name):
    def decorator(fn):
        _FORK_METHODS.append((cls_name, fn.__name__))

        def wrapper(self):
            if not getattr(self, "_running_in_pool", False):
                key = (cls_name, fn.__name__)
                if key in _FORK_RESULTS:
                    outcome = _FORK_RESULTS[key]
                    if outcome is None:
                        return
                    kind, detail = outcome
                    if kind == "skip":
                        self.skipTest(detail)
                    self.fail(detail)
            return fn(self)

        wrapper.__name__ = fn.__name__
        wrapper.__qualname__ = fn.__qualname__
        wrapper.__doc__ = fn.__doc__
        return wrapper

    return decorator


def _run_fork_case(item):
    cls_name, method_name = item
    cls = _FORK_CLASSES[cls_name]
    inst = cls(methodName=method_name)
    inst._running_in_pool = True
    res = unittest.TestResult()
    inst.run(res)
    if res.skipped:
        return item, ("skip", res.skipped[0][1])
    problems = [f"{test}\n{tb}" for test, tb in (*res.failures, *res.errors)]
    if problems:
        return item, ("fail", "\n".join(problems))
    return item, None


def _ensure_fork_pool():
    global _FORK_STARTED
    if _FORK_STARTED or not _FORK_METHODS or sys.platform == "win32" or threading.active_count() != 1:
        return
    workers = min(len(_FORK_METHODS), _usable_cpus())
    if workers <= 1:
        return
    _FORK_STARTED = True
    suites = ups.load_suites()
    TestSemanticPRSelection.suites = suites
    TestWarmWebSelectionAndRecommendedBackend.suites = suites
    try:
        ctx = multiprocessing.get_context("fork")
        pool = ctx.Pool(processes=workers)
        try:
            results = pool.map(_run_fork_case, _FORK_METHODS)
        except BaseException:
            pool.terminate()
            pool.join()
            raise
        else:
            pool.close()
            pool.join()
    except (OSError, ValueError):
        return
    for key, outcome in results:
        _FORK_RESULTS[key] = outcome


class TestRegistryValidation(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        if cls is TestRegistryValidation:
            _ensure_fork_pool()

    @_fork_case("TestRegistryValidation")
    def test_shipped_suites_all_valid(self) -> None:
        suites = ups.load_suites()
        names = {s["name"] for s in suites}
        expected = {
            "transcript-scroll-120hz",
            "annotation-composer",
            "sidebar-rail",
            "appearance-glass",
            "onboarding-replay",
            "model-picker-auth",
            "terminal-input-120hz",
            "composer-menus",
            "session-info-move",
            "session-info-source",
            "composer-tables-markdown",
            "thread-minimap-rail",
            "newtab-composer",
            "webtheme-glass-fonts",
            "settings-panel",
            "diff-review",
            "media-player",
            "agent-session-shell",
        }
        self.assertTrue(expected.issubset(names), f"missing expected suites: {expected - names}")
        for s in suites:
            self.assertEqual(ups.problems(s), [], f"suite {s['name']} failed validation")

    @_fork_case("TestRegistryValidation")
    def test_rejects_click_without_readback(self) -> None:
        suites = ups.load_suites()
        bad = json.loads(json.dumps(suites[0]))
        bad["steps"] = [
            {"name": "click without look", "click": {"element": {"role": "AXButton", "labelContains": "Remove"}}},
            {"name": "shot immediately", "shot": "after"},
        ]
        errs = ups.problems(bad)
        self.assertTrue(any("preceded by a matching look" in e for e in errs))
        self.assertTrue(any("verified by a look" in e for e in errs))

    @_fork_case("TestRegistryValidation")
    def test_rejects_invalid_fps_and_backend(self) -> None:
        suites = ups.load_suites()
        bad = json.loads(json.dumps(suites[0]))
        bad["capture"]["fps"] = 24
        bad["backend"] = "magic-cloud"
        errs = ups.problems(bad)
        self.assertTrue(any("capture.fps" in e for e in errs))
        self.assertTrue(any("backend" in e for e in errs))


class TestSemanticPRSelection(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        if cls is TestSemanticPRSelection:
            _ensure_fork_pool()
        if not getattr(cls, "suites", None):
            cls.suites = ups.load_suites()

    @_fork_case("TestSemanticPRSelection")
    def test_real_pr_81433_transcript_and_composer_shifts(self) -> None:
        # Real changed paths from cmux#81433 (commit 757b5492c20)
        files = [
            "webviews/src/agent-session/acpmux/VirtualTranscript.tsx",
            "webviews/src/agent-session/acpmux/conversation/AgentMessageRow.tsx",
            "webviews/src/agent-session/acpmux/conversation/fold.ts",
            "webviews/src/agent-session/acpmux/conversation/noMultiShift.test.tsx",
            "webviews/src/agent-session/acpmux/conversation/roomUnder.test.ts",
            "webviews/src/agent-session/acpmux/conversation/roomUnder.ts",
            "webviews/src/agent-session/acpmux/conversation/rowFlip.test.ts",
            "webviews/src/agent-session/acpmux/conversation/rowFlip.ts",
        ]
        diff = """+++ b/webviews/src/agent-session/acpmux/VirtualTranscript.tsx
+function VirtualTranscript() { return rowFlip(roomUnder()); }
"""
        plan = ups.plan_suites(
            self.suites,
            files,
            diff_text=diff,
            pr_title="fix(webviews): eliminate multi-movement transcript and composer shifts (#81433)",
        )
        self.assertEqual(plan["status"], "run")
        self.assertEqual(plan["selection_mode"], "semantic")
        selected = [s["name"] for s in plan["selected"]]
        self.assertEqual(selected[0], "transcript-scroll-120hz")
        # Test files must be filtered out as non-visual
        self.assertEqual(len(plan["ignored_non_visual_files"]), 3)
        self.assertIn("VirtualTranscript", plan["selected"][0]["matched_symbols"])

    @_fork_case("TestSemanticPRSelection")
    def test_real_pr_81373_onboarding_and_settings(self) -> None:
        # Real changed paths from cmux#81373 (commit 614e702d712)
        files = [
            "tests/test_cmux_next_tool_packs.py",
            "webviews/src/pages/onboarding/immersive/ImmersiveOnboarding.tsx",
            "webviews/src/pages/onboarding/immersive/WorkflowPreviewImage.tsx",
            "webviews/src/pages/onboarding/main.tsx",
            "webviews/src/pages/onboarding/mountClassicOnboarding.tsx",
            "webviews/src/pages/settings/components/BackgroundShelf.tsx",
            "webviews/src/pages/settings/look.css",
        ]
        plan = ups.plan_suites(
            self.suites,
            files,
            pr_title="Fix onboarding startup, light wallpaper contrast, Settings captions, and RC size (#81373)",
        )
        self.assertEqual(plan["status"], "run")
        names = [s["name"] for s in plan["selected"]]
        self.assertIn("onboarding-replay", names)
        self.assertIn("appearance-glass", names)
        self.assertNotIn("terminal-input-120hz", names)

    @_fork_case("TestSemanticPRSelection")
    def test_annotation_and_composer_selection(self) -> None:
        files = [
            "webviews/src/annotations/AnnotationOverlay.tsx",
            "webviews/src/annotations/ViewerSendDock.tsx",
        ]
        plan = ups.plan_suites(self.suites, files, pr_title="Polish annotation box anchor")
        self.assertEqual(plan["status"], "run")
        self.assertEqual([s["name"] for s in plan["selected"]], ["annotation-composer"])

    @_fork_case("TestSemanticPRSelection")
    def test_terminal_and_sidebar_and_model_picker_selection(self) -> None:
        term = ups.plan_suites(
            self.suites,
            ["Packages/macOS/CmuxNext/Sources/CmuxNextTerminal/TerminalSurface+Renderer.swift"],
            pr_title="Improve terminal key latency at 120Hz",
        )
        self.assertEqual([s["name"] for s in term["selected"]], ["terminal-input-120hz"])

        side = ups.plan_suites(
            self.suites,
            ["Packages/macOS/CmuxNext/Sources/CmuxNextSidebar/Views/WorkspaceHoverCard.swift"],
        )
        self.assertEqual([s["name"] for s in side["selected"]], ["sidebar-rail"])

        auth = ups.plan_suites(
            self.suites,
            ["webviews/src/agent-session/acpmux/ComposerPickers.tsx"],
            pr_title="Fix model picker sign-in prompt",
        )
        self.assertIn("model-picker-auth", [s["name"] for s in auth["selected"]])

    @_fork_case("TestSemanticPRSelection")
    def test_zero_false_triggers_on_backend_ci_docs_and_tests(self) -> None:
        cases = [
            # Real cmux#82085 Rust test-only PR
            (["cmux-tui/crates/cmux-tui/tests/terminal_resources.rs"], "terminal sidebar composer test"),
            # Real cmux#82090 CI-only PR
            ([".github/workflows/nightly-pr-build.yml", "tests/test_nightly_pr_build.py"], "nightly ci onboarding"),
            # Real cmux#80954 schema/docs PR
            (["docs/mdm/com.manaflow.cmux.plist", "schemas/settings/settings-schema.json"], "Settings exports"),
            # Unit tests & localization strings under visual root
            (
                [
                    "webviews/src/annotations/markerLayout.test.ts",
                    "webviews/src/agent-session/acpmux/Localizable.xcstrings.d/annotation.add.xcstrings",
                    "Packages/macOS/CmuxNext/Tests/CmuxNextAppTests/SidebarTests.swift",
                ],
                "annotation sidebar tests",
            ),
        ]
        for files, title in cases:
            plan = ups.plan_suites(self.suites, files, pr_title=title)
            self.assertEqual(plan["status"], "skipped", f"unexpected trigger for {files}: {plan}")
            self.assertFalse(plan["visual_required"])
            self.assertEqual(plan["selected"], [])

    @_fork_case("TestSemanticPRSelection")
    def test_visual_none_in_pr_body_skips_cleanly(self) -> None:
        plan = ups.plan_suites(
            self.suites,
            ["webviews/src/annotations/AnnotationOverlay.tsx"],
            pr_body="Refactor internal helper.\n\nVisual: none\n",
        )
        self.assertEqual(plan["status"], "skipped")
        self.assertIn("Visual: none", plan["skip_reason"])

    @_fork_case("TestSemanticPRSelection")
    def test_explicit_suite_picker_cli_body_and_labels(self) -> None:
        # PR body explicit pick overrides non-visual skip
        plan_body = ups.plan_suites(
            self.suites,
            ["scripts/ci/foo.py"],
            pr_body="Please verify both:\nUI-Proof-Suites: transcript-scroll-120hz, annotation-composer\n",
        )
        self.assertEqual(plan_body["status"], "run")
        self.assertEqual(plan_body["selection_mode"], "explicit")
        self.assertEqual(
            [s["name"] for s in plan_body["selected"]],
            ["annotation-composer", "transcript-scroll-120hz"],
        )

        # Label pick + unknown detection
        plan_label = ups.plan_suites(
            self.suites,
            [],
            pr_labels=["ui-proof:suite/sidebar-rail"],
            cli_suites=["nonexistent-suite"],
        )
        self.assertEqual([s["name"] for s in plan_label["selected"]], ["sidebar-rail"])
        self.assertEqual(plan_label["unknown_suites"], ["nonexistent-suite"])


class TestHostWorldFixtureMaterializer(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        if cls is TestHostWorldFixtureMaterializer:
            _ensure_fork_pool()

    @_fork_case("TestHostWorldFixtureMaterializer")
    def test_deterministic_digest_and_token_substitution(self) -> None:
        suites = {s["name"]: s for s in ups.load_suites()}
        suite = suites["annotation-composer"]
        with tempfile.TemporaryDirectory() as d1, tempfile.TemporaryDirectory() as d2:
            m1 = ups.materialize_fixture(suite, Path(d1))
            m2 = ups.materialize_fixture(suite, Path(d2))
            self.assertEqual(m1["digest_sha256"], m2["digest_sha256"])
            self.assertTrue(Path(m1["files"]["fixture_png"]).is_file())
            self.assertTrue(Path(m1["files"]["world_state"]).is_file())
            self.assertTrue(Path(m1["files"]["cmux_config"]).is_file())
            # Ensure ${host_world:fixture_png} token was substituted
            dumped_steps = json.dumps(m1["steps"])
            self.assertNotIn("${host_world:", dumped_steps)
            self.assertIn("fixture.png", dumped_steps)


class TestCLISubcommands(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        if cls is TestCLISubcommands:
            _ensure_fork_pool()

    @_fork_case("TestCLISubcommands")
    def test_cli_validate_list_plan_and_run_dry(self) -> None:
        script = str(SCRIPTS_DIR / "ui_proof_suites.py")
        val = subprocess.run([sys.executable, "-I", script, "validate", "--json"], check=True, capture_output=True, text=True)
        self.assertTrue(json.loads(val.stdout)["ok"])

        plan = subprocess.run(
            [
                sys.executable, "-I", script, "plan",
                "--files", "webviews/src/annotations/AnnotationOverlay.tsx",
                "--pr-title", "Improve annotation overlay",
                "--json",
            ],
            check=True, capture_output=True, text=True,
        )
        data = json.loads(plan.stdout)
        self.assertEqual(data["status"], "run")
        self.assertEqual(data["selected"][0]["name"], "annotation-composer")

        with tempfile.TemporaryDirectory() as tmp:
            run_out = subprocess.run(
                [
                    sys.executable, "-I", script, "run",
                    "--suite", "transcript-scroll-120hz",
                    "--out", tmp,
                    "--dry-run", "--json",
                ],
                check=True, capture_output=True, text=True,
            )
            rep = json.loads(run_out.stdout)
            self.assertEqual(len(rep["runs"]), 1)
            self.assertTrue(Path(rep["runs"][0]["fixture_manifest"]).is_file())



class TestHostWorldFlowExecution(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        if cls is TestHostWorldFlowExecution:
            _ensure_fork_pool()

    @staticmethod
    def _load_hot_verify():
        import importlib.util
        spec = importlib.util.spec_from_file_location("hv_contract_mod", SCRIPTS_DIR / "hot-verify.py")
        assert spec and spec.loader
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)
        return mod

    @_fork_case("TestHostWorldFlowExecution")
    def test_suite_to_flow_compiles_and_validates_all_seven_suites(self) -> None:
        hv = self._load_hot_verify()
        suites = ups.load_suites()
        self.assertEqual(len(suites), 18)
        kit_valid_kinds = set(hv.STEP_KINDS) | {"click", "look", "scroll"}
        with tempfile.TemporaryDirectory() as tmp:
            for suite in suites:
                suite_dir = Path(tmp) / suite["name"]
                manifest = ups.materialize_fixture(suite, suite_dir / "fixture")
                flow = ups.suite_to_flow(suite, manifest)
                self.assertEqual(flow["schema"], "cmux.host-world-flow.v1")
                self.assertEqual(flow["suite"], suite["name"])
                self.assertGreater(len(flow["steps"]), 0)
                dumped = json.dumps(flow)
                self.assertNotIn("${host_world:", dumped)
                flow_path = suite_dir / "flow.json"
                flow_path.write_text(dumped, encoding="utf-8")
                if not flow["kit_step_kinds"]:
                    loaded = hv.load_steps(str(flow_path), kit=None)
                    self.assertEqual(len(loaded), len(flow["steps"]))
                else:
                    for step in flow["steps"]:
                        kinds = [k for k in kit_valid_kinds if k in step]
                        self.assertEqual(len(kinds), 1, f"{suite['name']} invalid step: {step}")
                        if "scroll" in step:
                            sc = step["scroll"]
                            self.assertIn("element", sc)
                            self.assertIn(sc["direction"], ("up", "down", "left", "right"))
                            self.assertGreaterEqual(sc["pages"], 1)

    @_fork_case("TestHostWorldFlowExecution")
    def test_build_look_command_and_host_world_launch_args_match_real_hot_verify(self) -> None:
        import ui_proof_exec
        hv = self._load_hot_verify()
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            flow_path = root / "flow.json"
            flow_path.write_text(
                json.dumps({
                    "host_world_env": {
                        "CMUX_HOST_WORLD_FIXTURE": "f.json",
                        "CMUX_UI_PROOF_SUITE": "sidebar-rail",
                        "UNSAFE_VAR": "ignored",
                    },
                    "steps": [{"wait": 0.1}],
                }),
                encoding="utf-8",
            )
            argv = ui_proof_exec.build_look_command(
                flow_path,
                root / "look",
                app_path=root / "Base.app",
                head_app=root / "Head.app",
                kit_dir=root / "kit",
                pr="86791",
                readback=True,
            )
            self.assertNotIn("--head", argv)
            self.assertEqual(argv[argv.index("--source") + 1], "pr:86791")
            pinned_argv = ui_proof_exec.build_look_command(
                flow_path,
                root / "look",
                app_path=root / "Base.app",
                pr="86791",
                head="abcdef123456",
            )
            self.assertEqual(pinned_argv[pinned_argv.index("--source") + 1], "sha:abcdef123456")
            self.assertEqual(pinned_argv[pinned_argv.index("--pr") + 1], "86791")
            self.assertNotIn("--head", pinned_argv)
            hv_args = argv[3:]
            captured = {}
            orig = hv.command_look_recorded
            def fake_cmd(parsed):
                captured["args"] = parsed
                return 0
            hv.command_look_recorded = fake_cmd
            try:
                rc = hv.main(hv_args)
            finally:
                hv.command_look_recorded = orig
            self.assertEqual(rc, 0)
            self.assertEqual(captured["args"].source, "pr:86791")
            self.assertEqual(captured["args"].app, str(root / "Base.app"))
            self.assertEqual(captured["args"].head_app, str(root / "Head.app"))
            self.assertEqual(captured["args"].kit, str(root / "kit"))
            self.assertTrue(captured["args"].readback)

            hw_args = hv.host_world_launch_args(str(flow_path))
            self.assertEqual(
                hw_args,
                [
                    "--env", "CMUX_HOST_WORLD_FIXTURE=f.json",
                    "--env", "CMUX_UI_PROOF_SUITE=sidebar-rail",
                ],
            )

    @_fork_case("TestHostWorldFlowExecution")
    def test_run_execute_drives_hot_verify_packages_clip_and_fails_on_bad_receipt_or_missing_clip(self) -> None:
        script = str(SCRIPTS_DIR / "ui_proof_suites.py")
        with tempfile.TemporaryDirectory() as tmp:
            root_dir = Path(tmp)
            fake_app = root_dir / "Nightly.app"
            fake_app.mkdir()
            fake_kit = root_dir / "kit"
            fake_kit.mkdir()
            fake_hv = root_dir / "fake-hot-verify.py"
            fake_hv.write_text(
                "import json, os, sys\n"
                "from pathlib import Path\n"
                "args = sys.argv[1:]\n"
                "assert args[0] == 'look'\n"
                "assert '--source' in args and '--app' in args and '--head' not in args\n"
                "out = Path(args[args.index('--out') + 1])\n"
                "state = Path(args[args.index('--state') + 1])\n"
                "(out / 'flow').mkdir(parents=True, exist_ok=True)\n"
                "mode = os.environ.get('FAKE_HV_MODE', 'ok')\n"
                "if mode == 'ok':\n"
                "    (out / 'flow' / 'after.mp4').write_bytes(b'\\x00\\x00\\x00\\x18ftypmp42FAKE')\n"
                "    (out / 'receipt.json').write_text(json.dumps({'errors': [], 'steps': [{'index': 0, 'ok': True}]}))\n"
                "elif mode == 'receipt_err':\n"
                "    (out / 'flow' / 'after.mp4').write_bytes(b'\\x00\\x00\\x00\\x18ftypmp42FAKE')\n"
                "    (out / 'receipt.json').write_text(json.dumps({'errors': [], 'steps': [{'index': 0, 'kind': 'shot', 'ok': False}]}))\n"
                "elif mode == 'no_clip':\n"
                "    (out / 'receipt.json').write_text(json.dumps({'errors': [], 'steps': [{'index': 0, 'ok': True}]}))\n"
                "(out / 'seen-env.json').write_text(json.dumps({k: v for k, v in os.environ.items() if k.startswith('CMUX_HOST_WORLD_')}))\n"
                "(out / 'seen-state.json').write_text(state.read_text())\n"
                "print(json.dumps({'ok': True}))\n",
                encoding="utf-8",
            )
            fake_clip = root_dir / "fake-clip.py"
            fake_clip.write_text(
                "import json, sys\n"
                "from pathlib import Path\n"
                "args = sys.argv[1:]\n"
                "out = Path(args[args.index('--out') + 1])\n"
                "out.mkdir(parents=True, exist_ok=True)\n"
                "(out / 'clip-proof.json').write_text(json.dumps({'ok': True, 'clip': args[args.index('--clip') + 1]}))\n"
                "print(json.dumps({'ok': True}))\n",
                encoding="utf-8",
            )
            base_cmd = [
                sys.executable, "-I", script, "run",
                "--suite", "annotation-composer",
                "--execute",
                "--app", str(fake_app),
                "--kit", str(fake_kit),
                "--hot-verify", str(fake_hv),
                "--clip-tool", str(fake_clip),
                "--json",
            ]
            ok_run = subprocess.run([*base_cmd, "--out", str(root_dir / "out-ok")], check=False, capture_output=True, text=True)
            self.assertEqual(ok_run.returncode, 0, ok_run.stderr or ok_run.stdout)
            rep = json.loads(ok_run.stdout)
            run = rep["runs"][0]
            self.assertEqual(run["status"], "executed")
            self.assertTrue(Path(run["proof_dir"]).joinpath("clip-proof.json").is_file())
            seen_env = json.loads(Path(run["look_out"]).joinpath("seen-env.json").read_text())
            self.assertIn("CMUX_HOST_WORLD_FIXTURE", seen_env)

            env_err = {**os.environ, "FAKE_HV_MODE": "receipt_err"}
            bad_rec = subprocess.run([*base_cmd, "--out", str(root_dir / "out-rec")], env=env_err, check=False, capture_output=True, text=True)
            self.assertNotEqual(bad_rec.returncode, 0)
            self.assertEqual(json.loads(bad_rec.stdout)["runs"][0]["status"], "look_failed")

            env_noclip = {**os.environ, "FAKE_HV_MODE": "no_clip"}
            no_clip = subprocess.run([*base_cmd, "--out", str(root_dir / "out-noclip")], env=env_noclip, check=False, capture_output=True, text=True)
            self.assertNotEqual(no_clip.returncode, 0)
            self.assertEqual(json.loads(no_clip.stdout)["runs"][0]["status"], "missing_clip")



class TestWarmWebValidationAndGalleryRefs(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        if cls is TestWarmWebValidationAndGalleryRefs:
            _ensure_fork_pool()

    @_fork_case("TestWarmWebValidationAndGalleryRefs")
    def test_every_web_shot_gallery_entry_exists_uniquely_in_webviews(self) -> None:
        import re as _re

        suites = ups.load_suites()
        self.assertEqual(len(suites), 18)
        gallery_root = REPO_ROOT / "webviews" / "src"
        gallery_texts = {
            p: p.read_text(encoding="utf-8", errors="ignore")
            for p in gallery_root.rglob("*.gallery.ts*")
        }

        checked = 0
        for suite in suites:
            if suite["backend"] in ("warm-web-daemon", "dual"):
                web_shots = suite.get("web_shots") or []
                self.assertGreater(len(web_shots), 0, f"{suite['name']} ({suite['backend']}) must declare web_shots")
                for shot in web_shots:
                    spec = shot["gallery"]
                    entry, variant = spec.split("/", 1) if "/" in spec else (spec, None)
                    matcher = _re.compile(rf'^\s*id:\s*"{_re.escape(entry)}",?\s*$', _re.M)
                    hits = [p for p, txt in gallery_texts.items() if matcher.search(txt)]
                    self.assertEqual(
                        len(hits),
                        1,
                        f"{suite['name']}/{shot['name']}: gallery entry {entry!r} matched {len(hits)} files: {hits}",
                    )
                    if variant:
                        v_pat = _re.compile(rf'^\s*(?:"{_re.escape(variant)}"|{_re.escape(variant)})\s*:', _re.M)
                        self.assertRegex(
                            gallery_texts[hits[0]],
                            v_pat,
                            f"{suite['name']}/{shot['name']}: variant {variant!r} missing in {hits[0]}",
                        )
                    checked += 1
        self.assertGreaterEqual(checked, 45)

    @_fork_case("TestWarmWebValidationAndGalleryRefs")
    def test_rejects_invalid_web_shots(self) -> None:
        suites = {s["name"]: s for s in ups.load_suites()}
        bad = json.loads(json.dumps(suites["composer-menus"]))
        bad.pop("web_shots", None)
        errs = ups.problems(bad)
        self.assertTrue(any("warm-web-daemon" in e and "web_shots" in e for e in errs))

        bad2 = json.loads(json.dumps(suites["composer-menus"]))
        bad2["web_shots"] = [
            {"name": "dup", "gallery": "agent-pane.composer-send-menu/idle", "theme": "neon"},
            {"name": "dup", "actions": [{"type": "teleport"}], "viewport": {"width": 0, "height": 100}},
        ]
        errs2 = ups.problems(bad2)
        self.assertTrue(any("theme" in e for e in errs2))
        self.assertTrue(any("duplicate" in e for e in errs2))
        self.assertTrue(any("gallery" in e and "url" in e for e in errs2))
        self.assertTrue(any("actions[0].type" in e for e in errs2))
        self.assertTrue(any("viewport" in e for e in errs2))


class TestWarmWebSelectionAndRecommendedBackend(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        if cls is TestWarmWebSelectionAndRecommendedBackend:
            _ensure_fork_pool()
        if not getattr(cls, "suites", None):
            cls.suites = ups.load_suites()

    @_fork_case("TestWarmWebSelectionAndRecommendedBackend")
    def test_pure_webview_prs_select_new_suites_and_recommend_warm_web_daemon(self) -> None:
        # Session Info has independent move and source interactions on each surface.
        for feature, paths in (
            ("move", ["machine/MachineRowMenu.tsx", "session-info/native/NativeSessionInfo.tsx"]),
            ("source", ["session-info/SourcesSection.tsx", "session-info/native/useNativeSourceFiles.ts"]),
        ):
            for path in paths:
                plan = ups.plan_suites(self.suites, ["webviews/src/agent-session/acpmux/" + path])
                self.assertEqual([suite["name"] for suite in plan["selected"]], ["session-info-" + feature])
                self.assertEqual(plan["recommended_backend"], "warm-web-daemon")

        # Pure-webview composer menus PR (e.g. SendMenu / followUpMode / ComposerQueue)
        menus = ups.plan_suites(
            self.suites,
            [
                "webviews/src/agent-session/acpmux/composer/SendMenu.tsx",
                "webviews/src/agent-session/acpmux/composer/sendMenuModel.ts",
                "webviews/src/agent-session/acpmux/followUpMode.ts",
            ],
            pr_title="fix(composer): polish send menu and follow-up mode options (#87253)",
        )
        self.assertEqual(menus["status"], "run")
        self.assertEqual(menus["selected"][0]["name"], "composer-menus")
        self.assertEqual(menus["recommended_backend"], "warm-web-daemon")

        # Pure-webview markdown tables & diagrams PR
        tables = ups.plan_suites(
            self.suites,
            [
                "webviews/src/agent-session/acpmux/MarkdownField.tsx",
                "webviews/src/pages/markdown/tables.ts",
                "webviews/src/agent-session/acpmux/conversation/DiagramBlock.tsx",
                "webviews/src/pages/markdown/DiagramLightbox.tsx",
            ],
            pr_title="fix(markdown): preserve wide table alignment and diagram lightbox (#87257)",
        )
        self.assertEqual(tables["status"], "run")
        self.assertEqual(tables["selected"][0]["name"], "composer-tables-markdown")
        self.assertEqual(tables["recommended_backend"], "warm-web-daemon")

        # Pure-webview thread minimap scroll rail PR
        rail = ups.plan_suites(
            self.suites,
            [
                "webviews/src/agent-session/acpmux/threadMinimap/ThreadMinimap.tsx",
                "webviews/src/agent-session/acpmux/threadMinimap/PreviewCard.tsx",
                "webviews/src/agent-session/acpmux/threadMinimap/listOrigin.ts",
            ],
            pr_title="perf(webviews): stabilize thread minimap scroll rail at 120Hz (#87261)",
        )
        self.assertEqual(rail["status"], "run")
        self.assertEqual([s["name"] for s in rail["selected"]], ["thread-minimap-rail"])
        self.assertEqual(rail["recommended_backend"], "warm-web-daemon")

        # Pure-webview dual suite PR also recommends warm-web-daemon
        dual_web = ups.plan_suites(
            self.suites,
            ["webviews/src/annotations/AnnotationOverlay.tsx"],
            pr_title="Fix annotation overlay positioning",
        )
        self.assertEqual(dual_web["status"], "run")
        self.assertEqual([s["name"] for s in dual_web["selected"]], ["annotation-composer"])
        self.assertEqual(dual_web["recommended_backend"], "warm-web-daemon")

        # Real PR #87524: New Tab composer keystroke lag (mixed newtab + composer + MarkdownField)
        newtab_87524 = ups.plan_suites(
            self.suites,
            [
                "webviews/src/agent-session/acpmux/MarkdownField.tsx",
                "webviews/src/agent-session/acpmux/composer/plainDocAgentText.ts",
                "webviews/src/agent-session/acpmux/newtab/NewTabScreen.tsx",
                "webviews/src/agent-session/acpmux/newtab/boot.ts",
                "webviews/src/agent-session/acpmux/newtab/useComposerLift.ts",
                "webviews/src/agent-session/acpmux/newtab/useNewTabCommand.tsx",
                "webviews/src/agent-session/acpmux/newtab/useSteadyRows.ts",
            ],
            pr_title="perf(webviews): eliminate New Tab composer keystroke lag (#87524)",
        )
        self.assertEqual(newtab_87524["status"], "run")
        self.assertEqual(newtab_87524["selected"][0]["name"], "newtab-composer")
        self.assertEqual(newtab_87524["recommended_backend"], "warm-web-daemon")

        # WebTheme / glass / fonts PR
        glass = ups.plan_suites(
            self.suites,
            [
                "webviews/src/ui/glass/Glass.tsx",
                "webviews/src/ui/glass/glass.css",
                "webviews/src/theme/appTheme.ts",
                "webviews/src/agent-session/acpmux/chatFonts/fontPack.ts",
            ],
            pr_title="fix(glass): sharpen WebTheme glass borders and font smoothing",
        )
        self.assertEqual(glass["status"], "run")
        self.assertEqual(glass["selected"][0]["name"], "webtheme-glass-fonts")
        self.assertEqual(glass["recommended_backend"], "warm-web-daemon")

        # Settings & Keybindings panel PR
        settings = ups.plan_suites(
            self.suites,
            [
                "webviews/src/pages/keybindings/KeybindingsPage.tsx",
                "webviews/src/pages/debug-settings/DebugSettingsPage.tsx",
            ],
            pr_title="fix(settings): refine keybindings filter and debug settings controls",
        )
        self.assertEqual(settings["status"], "run")
        self.assertEqual(settings["selected"][0]["name"], "settings-panel")
        self.assertEqual(settings["recommended_backend"], "warm-web-daemon")

        # Diff viewer / review PR
        diff_pr = ups.plan_suites(
            self.suites,
            [
                "webviews/src/diff/pageBoot.ts",
                "webviews/src/pages/diff/main.tsx",
                "webviews/src/diff-viewer/useRenderDiff.ts",
            ],
            pr_title="fix(diff): eliminate split diff horizontal overflow",
        )
        self.assertEqual(diff_pr["status"], "run")
        self.assertEqual(diff_pr["selected"][0]["name"], "diff-review")
        self.assertEqual(diff_pr["recommended_backend"], "warm-web-daemon")

        # Media player PR (webviews files from #87215)
        media = ups.plan_suites(
            self.suites,
            [
                "webviews/src/agent-session/acpmux/chips/ReplyMedia.tsx",
                "webviews/src/agent-session/acpmux/chips/chips.css",
            ],
            pr_title="fix(media): crisp Retina video posters and external scrubber",
        )
        self.assertEqual(media["status"], "run")
        self.assertIn("media-player", [s["name"] for s in media["selected"]])
        self.assertEqual(media["recommended_backend"], "warm-web-daemon")

        # Agent session shell / toast PR (#87214) + transcript list PR (#87488)
        toast = ups.plan_suites(
            self.suites,
            ["webviews/src/ui/notice.css"],
            pr_title="fix(ui): keep single-line toasts with actions on one compact row (#87214)",
        )
        self.assertEqual(toast["status"], "run")
        self.assertEqual(toast["selected"][0]["name"], "agent-session-shell")
        self.assertEqual(toast["recommended_backend"], "warm-web-daemon")

        transcript_87488 = ups.plan_suites(
            self.suites,
            [
                "webviews/src/agent-session/acpmux/conversation/conversation.css",
                "webviews/src/agent-session/acpmux/list/TanStackTranscript.tsx",
                "webviews/src/agent-session/acpmux/list/tanStackRooms.ts",
                "webviews/src/agent-session/acpmux/transcript/rowFrames.tsx",
                "webviews/src/ui/useChatVirtualizer.ts",
            ],
            pr_title="fix(transcript): eliminate sent-message fade delay and room gaps (#87488)",
        )
        self.assertEqual(transcript_87488["status"], "run")
        self.assertEqual(transcript_87488["selected"][0]["name"], "transcript-scroll-120hz")
        self.assertEqual(transcript_87488["recommended_backend"], "warm-web-daemon")

    @_fork_case("TestWarmWebSelectionAndRecommendedBackend")
    def test_native_and_mixed_prs_recommend_native_or_dual(self) -> None:
        swift_sidebar = ups.plan_suites(
            self.suites,
            ["Packages/macOS/CmuxNext/Sources/CmuxNextSidebar/Views/WorkspaceHoverCard.swift"],
        )
        self.assertEqual(swift_sidebar["recommended_backend"], "host-world-native")

        swift_agent_pane = ups.plan_suites(
            self.suites,
            ["Packages/macOS/CmuxNext/Sources/CmuxNextAgentPane/AgentPaneHostView.swift"],
        )
        self.assertEqual([s["name"] for s in swift_agent_pane["selected"]], ["transcript-scroll-120hz"])
        self.assertEqual(swift_agent_pane["recommended_backend"], "host-world-native")

        mixed = ups.plan_suites(
            self.suites,
            [
                "Packages/macOS/CmuxNext/Sources/CmuxNextSidebar/Views/WorkspaceHoverCard.swift",
                "webviews/src/agent-session/acpmux/threadMinimap/ThreadMinimap.tsx",
            ],
        )
        self.assertEqual(mixed["recommended_backend"], "dual")

        skipped = ups.plan_suites(self.suites, ["docs/README.md"])
        self.assertEqual(skipped["status"], "skipped")
        self.assertIsNone(skipped["recommended_backend"])


class TestWarmWebDaemonExecution(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        if cls is TestWarmWebDaemonExecution:
            _ensure_fork_pool()

    def _write_fake_daemon(self, path: Path) -> None:
        # Standalone Python script emulating `bun webviews/scripts/visual-proof-daemon.ts shot ... --json`
        path.write_text(
            "import json, os, struct, sys, zlib\n"
            "from pathlib import Path\n"
            "\n"
            "def write_png(dest: Path, rgb: tuple[int, int, int]) -> None:\n"
            "    w, h = 64, 40\n"
            "    rows = bytearray()\n"
            "    for _ in range(h):\n"
            "        rows.append(0)\n"
            "        rows.extend(bytes(rgb) * w)\n"
            "    def chunk(kind: bytes, body: bytes) -> bytes:\n"
            "        return struct.pack('>I', len(body)) + kind + body + struct.pack('>I', zlib.crc32(kind + body) & 0xFFFFFFFF)\n"
            "    ihdr = struct.pack('>IIBBBBB', w, h, 8, 2, 0, 0, 0)\n"
            "    dest.parent.mkdir(parents=True, exist_ok=True)\n"
            "    dest.write_bytes(bytes.fromhex('89504e470d0a1a0a') + chunk(b'IHDR', ihdr) + chunk(b'IDAT', zlib.compress(bytes(rows), 6)) + chunk(b'IEND', b''))\n"
            "\n"
            "args = sys.argv[1:]\n"
            "cmd = args[0]\n"
            "log_file = os.environ.get('FAKE_DAEMON_LOG')\n"
            "if log_file:\n"
            "    with open(log_file, 'a', encoding='utf-8') as fh:\n"
            "        print(json.dumps(args), file=fh)\n"
            "if cmd != 'shot':\n"
            "    print(json.dumps({'ok': True, 'cmd': cmd}))\n"
            "    sys.exit(0)\n"
            "def arg_val(flag: str):\n"
            "    return args[args.index(flag) + 1] if flag in args else None\n"
            "out_png = Path(arg_val('--out'))\n"
            "theme = arg_val('--theme') or 'dark'\n"
            "gallery = arg_val('--gallery') or ''\n"
            "before = arg_val('--before')\n"
            "diff_out = arg_val('--diff-out')\n"
            "write_png(out_png, (240, 240, 245) if theme == 'light' else (28, 32, 42))\n"
            "if diff_out:\n"
            "    write_png(Path(diff_out), (220, 60, 60))\n"
            "mode = os.environ.get('FAKE_DAEMON_MODE', 'ok')\n"
            "violations = []\n"
            "p95 = 4.2\n"
            "if mode == 'violation' and 'idle' in gallery:\n"
            "    violations = [{'kind': 'clipped-text', 'selector': '.send-menu', 'message': 'Send menu label clipped'}]\n"
            "elif mode == 'slow_frames':\n"
            "    p95 = 14.8\n"
            "ok = len(violations) == 0\n"
            "report = {\n"
            "    'ok': ok,\n"
            "    'target': f'gallery:{gallery}',\n"
            "    'resolvedUrl': f'http://127.0.0.1:4210/gallery/frame.html?entry={gallery}',\n"
            "    'viewport': {'width': int(arg_val('--width') or 1280), 'height': int(arg_val('--height') or 800), 'deviceScaleFactor': float(arg_val('--scale') or 2)},\n"
            "    'theme': theme,\n"
            "    'screenshot': {'outPath': str(out_png), 'width': 64, 'height': 40, 'bytes': out_png.stat().st_size, 'sha256': 'deadbeef'},\n"
            "    'geometry': {'documentWidth': 1280, 'documentHeight': 800, 'viewportWidth': 1280, 'viewportHeight': 800, 'horizontalOverflowPx': 0, 'selectors': [], 'cssVars': {}},\n"
            "    'violations': violations,\n"
            "    'telemetry': {'frameCount': 24, 'frameDeltaP50Ms': 3.5, 'frameDeltaP95Ms': p95, 'frameDeltaMaxMs': p95 + 1.1, 'framesOver8_33ms': 0, 'framesOver16_67ms': 0, 'forcedSyncLayouts': 0, 'clsScore': 0.0},\n"
            "    'timings': {'contextCreateMs': 12, 'navigateMs': 85, 'interactMs': 0, 'screenshotMs': 40, 'geometryMs': 8, 'telemetryMs': 10, 'diffMs': 5 if before else 0, 'totalMs': 160},\n"
            "    'daemon': {'pid': 1234, 'browserPid': 1235, 'shotIndex': 1, 'warm': True},\n"
            "}\n"
            "if before:\n"
            "    report['diff'] = {\n"
            "        'beforePath': before,\n"
            "        'diffOutPath': diff_out,\n"
            "        'width': 64, 'height': 40, 'dimensionMismatch': False,\n"
            "        'beforeDimensions': {'width': 64, 'height': 40},\n"
            "        'afterDimensions': {'width': 64, 'height': 40},\n"
            "        'totalPixels': 2560, 'changedPixels': 32, 'changedPercent': 1.25,\n"
            "        'diffBounds': {'x': 4, 'y': 4, 'width': 16, 'height': 8},\n"
            "    }\n"
            "print(json.dumps(report))\n"
            "if '--fail-on-violation' in args and not ok:\n"
            "    sys.exit(1)\n",
            encoding="utf-8",
        )

    @_fork_case("TestWarmWebDaemonExecution")
    def test_build_warm_web_shot_command_and_backend_resolution(self) -> None:
        import ui_proof_exec

        suites = {s["name"]: s for s in ups.load_suites()}
        self.assertEqual(ui_proof_exec.resolve_execution_backend(suites["composer-menus"]), "warm-web-daemon")
        self.assertEqual(
            ui_proof_exec.resolve_execution_backend(suites["annotation-composer"], app_path=None),
            "warm-web-daemon",
        )
        self.assertEqual(
            ui_proof_exec.resolve_execution_backend(suites["annotation-composer"], app_path=Path("/tmp/Cmux.app")),
            "host-world-native",
        )
        self.assertEqual(
            ui_proof_exec.resolve_execution_backend(
                suites["annotation-composer"], backend="warm-web-daemon", app_path=Path("/tmp/Cmux.app")
            ),
            "warm-web-daemon",
        )
        self.assertEqual(ui_proof_exec.resolve_execution_backend(suites["sidebar-rail"]), "host-world-native")

        argv = ui_proof_exec.build_warm_web_shot_command(
            {
                "name": "send-menu-open",
                "gallery": "agent-pane.composer-send-menu/turn-running",
                "viewport": {"width": 960, "height": 640},
                "scale": 2,
                "selectors": [".send-menu"],
                "actions": [{"type": "hover", "selector": "button[data-send]"}],
                "telemetry": True,
                "telemetry_frames": 24,
            },
            Path("/tmp/shot.png"),
            vite_url="http://127.0.0.1:4210",
            daemon_socket="/tmp/vp.sock",
            theme="light",
            before_path=Path("/tmp/before.png"),
            diff_out_path=Path("/tmp/diff.png"),
        )
        self.assertEqual(argv[0], "bun")
        self.assertEqual(argv[2], "shot")
        self.assertEqual(argv[argv.index("--gallery") + 1], "agent-pane.composer-send-menu/turn-running")
        self.assertEqual(argv[argv.index("--theme") + 1], "light")
        self.assertEqual(argv[argv.index("--width") + 1], "960")
        self.assertEqual(argv[argv.index("--scale") + 1], "2")
        self.assertEqual(argv[argv.index("--vite-url") + 1], "http://127.0.0.1:4210")
        self.assertEqual(argv[argv.index("--socket") + 1], "/tmp/vp.sock")
        self.assertEqual(argv[argv.index("--before") + 1], "/tmp/before.png")
        self.assertEqual(argv[argv.index("--diff-out") + 1], "/tmp/diff.png")
        self.assertNotIn("--warm-gallery", argv)
        self.assertIn("--fail-on-violation", argv)
        self.assertIn("--json", argv)

        # Without vite_url, defaults to --warm-gallery for gallery shots
        argv_warm = ui_proof_exec.build_warm_web_shot_command(
            {"name": "idle", "gallery": "agent-pane.composer-send-menu/idle"},
            Path("/tmp/idle.png"),
        )
        self.assertIn("--warm-gallery", argv_warm)
        self.assertIn("--auto-start", argv_warm)

    @_fork_case("TestWarmWebDaemonExecution")
    def test_run_execute_warm_web_daemon_diff_proof_bundle_and_violation_propagation(self) -> None:
        script = str(SCRIPTS_DIR / "ui_proof_suites.py")
        with tempfile.TemporaryDirectory() as tmp:
            root_dir = Path(tmp)
            fake_daemon = root_dir / "fake-daemon.py"
            self._write_fake_daemon(fake_daemon)
            log_path = root_dir / "daemon-calls.jsonl"
            env_base = {**os.environ, "FAKE_DAEMON_LOG": str(log_path)}

            # 1. Execute warm-web-daemon suite with --vite-url, --base-vite-url, --daemon-socket (NO --app!)
            ok_cmd = [
                sys.executable, "-I", script, "run",
                "--suite", "composer-menus",
                "--execute",
                "--vite-url", "http://127.0.0.1:4211",
                "--base-vite-url", "http://127.0.0.1:4210",
                "--daemon-socket", str(root_dir / "vp.sock"),
                "--bun", sys.executable,
                "--daemon-script", str(fake_daemon),
                "--out", str(root_dir / "out-menus"),
                "--json",
            ]
            done = subprocess.run(ok_cmd, env=env_base, check=False, capture_output=True, text=True)
            self.assertEqual(done.returncode, 0, done.stderr or done.stdout)
            rep = json.loads(done.stdout)
            run = rep["runs"][0]
            self.assertEqual(run["status"], "executed")
            self.assertEqual(run["backend"], "warm-web-daemon")
            # composer-menus has 4 web_shots, one with themes=["dark","light"] => 5 expanded shots
            self.assertEqual(run["shot_count"], 5)
            self.assertEqual(run["passed_shots"], 5)
            self.assertEqual(run["violations_count"], 0)
            self.assertEqual(len(run["pixel_diffs"]), 5)
            self.assertEqual(len(run["proof_pngs"]), 5)

            summary = json.loads(Path(run["warm_web_proof"]).read_text(encoding="utf-8"))
            self.assertEqual(summary["schema"], "cmux.warm-web-proof.v1")
            self.assertTrue(summary["ok"])
            self.assertEqual(summary["shot_count"], 5)

            bundle = json.loads(Path(run["proof_bundle"]).read_text(encoding="utf-8"))
            self.assertEqual(bundle["schema"], "cmux.ui-proof-bundle.v1")
            self.assertEqual(bundle["backend"], "warm-web-daemon")
            self.assertIsNotNone(bundle["filmstrip"])
            self.assertTrue(Path(bundle["filmstrip"]["path"]).is_file())
            self.assertEqual(bundle["filmstrip"]["count"], 5)

            # Verify base + head shots both ran (10 invocations total)
            calls = [json.loads(line) for line in log_path.read_text(encoding="utf-8").splitlines()]
            self.assertEqual(len(calls), 10)
            base_calls = [c for c in calls if "http://127.0.0.1:4210" in c]
            head_calls = [c for c in calls if "http://127.0.0.1:4211" in c]
            self.assertEqual(len(base_calls), 5)
            self.assertEqual(len(head_calls), 5)
            self.assertTrue(all("--before" in c and "--diff-out" in c for c in head_calls))

            # 2. Dual suite without --app routes directly to warm-web-daemon instead of failing with --app required
            dual_cmd = [
                sys.executable, "-I", script, "run",
                "--suite", "annotation-composer",
                "--execute",
                "--bun", sys.executable,
                "--daemon-script", str(fake_daemon),
                "--out", str(root_dir / "out-dual"),
                "--json",
            ]
            dual_done = subprocess.run(dual_cmd, check=False, capture_output=True, text=True)
            self.assertEqual(dual_done.returncode, 0, dual_done.stderr or dual_done.stdout)
            dual_run = json.loads(dual_done.stdout)["runs"][0]
            self.assertEqual(dual_run["status"], "executed")
            self.assertEqual(dual_run["backend"], "warm-web-daemon")
            self.assertEqual(dual_run["shot_count"], 5)

            # 3. UI invariant violation propagates failure exit code 1 while preserving proof artifacts
            viol_env = {**os.environ, "FAKE_DAEMON_MODE": "violation"}
            viol_cmd = [
                sys.executable, "-I", script, "run",
                "--suite", "composer-menus",
                "--execute",
                "--bun", sys.executable,
                "--daemon-script", str(fake_daemon),
                "--out", str(root_dir / "out-viol"),
                "--json",
            ]
            viol_done = subprocess.run(viol_cmd, env=viol_env, check=False, capture_output=True, text=True)
            self.assertEqual(viol_done.returncode, 1)
            viol_run = json.loads(viol_done.stdout)["runs"][0]
            self.assertEqual(viol_run["status"], "violations")
            self.assertGreaterEqual(viol_run["violations_count"], 1)
            self.assertIn("clipped-text", viol_run["error"])
            self.assertTrue(Path(viol_run["warm_web_proof"]).is_file())
            self.assertTrue(Path(viol_run["proof_bundle"]).is_file())

            # 4. 120 Hz frame budget breach on thread-minimap-rail fails with budget violation
            slow_env = {**os.environ, "FAKE_DAEMON_MODE": "slow_frames"}
            slow_cmd = [
                sys.executable, "-I", script, "run",
                "--suite", "thread-minimap-rail",
                "--execute",
                "--bun", sys.executable,
                "--daemon-script", str(fake_daemon),
                "--out", str(root_dir / "out-slow"),
                "--json",
            ]
            slow_done = subprocess.run(slow_cmd, env=slow_env, check=False, capture_output=True, text=True)
            self.assertEqual(slow_done.returncode, 1)
            slow_run = json.loads(slow_done.stdout)["runs"][0]
            self.assertEqual(slow_run["status"], "violations")
            self.assertFalse(slow_run["frame_budgets"]["within_budget"])
            self.assertIn("frame-budget-p95", slow_run["error"])


_FORK_CLASSES.update({"TestRegistryValidation": TestRegistryValidation, "TestSemanticPRSelection": TestSemanticPRSelection, "TestHostWorldFixtureMaterializer": TestHostWorldFixtureMaterializer, "TestCLISubcommands": TestCLISubcommands, "TestHostWorldFlowExecution": TestHostWorldFlowExecution, "TestWarmWebValidationAndGalleryRefs": TestWarmWebValidationAndGalleryRefs, "TestWarmWebSelectionAndRecommendedBackend": TestWarmWebSelectionAndRecommendedBackend, "TestWarmWebDaemonExecution": TestWarmWebDaemonExecution})


if __name__ == "__main__":
    unittest.main()
