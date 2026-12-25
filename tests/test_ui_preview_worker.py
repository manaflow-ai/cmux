#!/usr/bin/env python3
"""scripts/cmux-next/ui-preview-worker.py: the request check, the plan from the diff, the receipt file and one look
end to end with the shell and the clone faked (no git, no swift, no bun)."""
from __future__ import annotations

import importlib.util
import json
import queue
import os
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from unittest import mock
from pathlib import Path
import http.server as _hs; _hs.HTTPServer.server_bind = lambda s: (_hs.socketserver.TCPServer.server_bind(s), setattr(s, "server_name", str(s.server_address[0])), setattr(s, "server_port", s.server_address[1])) and None  # no reverse DNS on bind, a macOS Local Network ask: tests/test_python_http_server_no_lookup.py
import functools
import multiprocessing

ROOT = Path(__file__).resolve().parents[1]
# tests/git_fixture_env.py, loaded by path: `python3 -I` puts no script folder on sys.path.
_git_fixture_spec = importlib.util.spec_from_file_location("git_fixture_env", ROOT / "tests" / "git_fixture_env.py")
git_fixture_env = importlib.util.module_from_spec(_git_fixture_spec)
_git_fixture_spec.loader.exec_module(git_fixture_env)
spec = importlib.util.spec_from_file_location("ui_preview_worker", ROOT / "scripts/cmux-next/ui-preview-worker.py")
w = importlib.util.module_from_spec(spec)
sys.modules["ui_preview_worker"] = w
spec.loader.exec_module(w)

HEAD, BASE = "a" * 40, "b" * 40


def request(**over) -> dict:
    req = {"schema": "ui-preview-request/v1", "repo": "manaflow-ai/cmux", "head_sha": HEAD, "base_sha": BASE,
           "branch": "lane/x", "ui_files": ["Packages/macOS/CmuxNext/Sources/CmuxNextTabs/TabBar.swift"],
           "recipient": "gcp-agent-lane-12/lane-x", "recipient_host": "gcp-agent-lane-12",
           "pushed_at": w.utc_now()}
    req.update(over)
    return req




_FORK_CLASSES = {}
_FORK_METHODS = []
_FORK_RESULTS = {}
_FORK_STARTED = False


def _usable_cpus():
    try:
        cpus = len(os.sched_getaffinity(0))
    except (AttributeError, OSError):
        cpus = os.cpu_count() or 1
    try:
        with open("/sys/fs/cgroup/cpu.max") as fh:
            quota, period = fh.read().split()[:2]
        if quota != "max":
            cpus = min(cpus, max(1, int(quota) // max(1, int(period))))
    except (OSError, ValueError):
        pass
    return max(1, cpus)


def _fork_case(cls_name):
    def decorator(fn):
        _FORK_METHODS.append((cls_name, fn.__name__))

        @functools.wraps(fn)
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

        return wrapper

    return decorator


def _replay_fork_result(self, result):
    key = (type(self).__name__, self._testMethodName)
    if getattr(self, "_running_in_pool", False) or key not in _FORK_RESULTS:
        return None
    orig_result = result
    if result is None:
        result = self.defaultTestResult()
        start_run = getattr(result, "startTestRun", None)
        if start_run is not None:
            start_run()
    result.startTest(self)
    try:
        outcome = _FORK_RESULTS[key]
        if outcome is None:
            result.addSuccess(self)
        elif outcome[0] == "skip":
            result.addSkip(self, outcome[1])
        else:
            try:
                self.fail(outcome[1])
            except self.failureException:
                result.addFailure(self, sys.exc_info())
    finally:
        result.stopTest(self)
        if orig_result is None:
            stop_run = getattr(result, "stopTestRun", None)
            if stop_run is not None:
                stop_run()
    return result


def _run_fork_case(item):
    cls_name, method_name = item
    cls = _FORK_CLASSES[cls_name]
    inst = cls(methodName=method_name)
    inst._running_in_pool = True
    res = unittest.TestResult()
    inst.run(res)
    problems = [f"{test}\n{tb}" for test, tb in (*res.failures, *res.errors)]
    if res.unexpectedSuccesses:
        problems.extend(f"unexpected success: {test}" for test in res.unexpectedSuccesses)
    if problems:
        return item, ("fail", "\n".join(problems))
    if res.skipped:
        return item, ("skip", res.skipped[0][1])
    return item, None


def _ensure_fork_pool():
    global _FORK_STARTED
    if _FORK_STARTED or not _FORK_METHODS or sys.platform == "win32" or threading.active_count() != 1:
        return
    if getattr(sys.modules.get(__name__), "_run_fork_case", None) is not _run_fork_case:
        return
    work = [item for item in _FORK_METHODS if not getattr(_FORK_CLASSES.get(item[0]), "__unittest_skip__", False)]
    workers = min(len(work), _usable_cpus(), 8)
    if workers <= 1:
        return
    _FORK_STARTED = True
    try:
        ctx = multiprocessing.get_context("fork")
        pool = ctx.Pool(processes=workers)
        try:
            results = pool.map(_run_fork_case, work, chunksize=1)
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


class ProfileTokenAdmissionTests(unittest.TestCase):

    @classmethod
    def setUpClass(cls):
        if cls is ProfileTokenAdmissionTests:
            _ensure_fork_pool()

    def run(self, result=None):
        replayed = _replay_fork_result(self, result)
        if replayed is not None:
            return replayed
        return super().run(result)

    @_fork_case("ProfileTokenAdmissionTests")
    def test_display_worker_refuses_registration_without_a_host_bound_token(self):
        with tempfile.TemporaryDirectory() as tmp:
            args = mock.Mock(state=tmp, public=None, send=None, publish_receipts=None, no_swift=False,
                             swift_pull=False, swift_peer=None, swift_reach=None, bind="127.0.0.1", port=0,
                             no_warm=True, follow=False)
            worker = mock.Mock()
            worker.swift_on = True
            worker.public = ""
            with mock.patch.object(w, "Worker", return_value=worker), \
                 mock.patch.object(w, "profile_token_admission", return_value=(False, "host-bound profile token missing")):
                self.assertEqual(w.command_serve(args), 3)
            worker.start_prewarm.assert_not_called()

    @_fork_case("ProfileTokenAdmissionTests")
    def test_profile_token_probe_rejects_missing_file_before_controller_call(self):
        with tempfile.TemporaryDirectory() as tmp:
            probe = mock.Mock()
            admitted, reason = w.profile_token_admission(str(Path(tmp) / "profile-token"), run=probe)
            self.assertFalse(admitted)
            self.assertIn("missing", reason)
            probe.assert_not_called()

    @_fork_case("ProfileTokenAdmissionTests")
    def test_profile_token_probe_rejects_controller_refusal_without_leaking_token(self):
        with tempfile.TemporaryDirectory() as tmp:
            token_path = Path(tmp) / "profile-token"
            token_path.write_text("cmuxpt_" + ("t" * 43) + "\n")
            token_path.chmod(0o600)
            refused = subprocess.CompletedProcess(["cmux-ci"], 3, "", "controller HTTP 403: wrong host")
            probe = mock.Mock(return_value=refused)
            admitted, reason = w.profile_token_admission(str(token_path), run=probe)
            self.assertFalse(admitted)
            self.assertIn("not admitted", reason)
            self.assertNotIn("cmuxpt_" + ("t" * 43), reason)
            probe.assert_called_once()


class PlanTests(unittest.TestCase):

    @classmethod
    def setUpClass(cls):
        if cls is PlanTests:
            _ensure_fork_pool()

    def run(self, result=None):
        replayed = _replay_fork_result(self, result)
        if replayed is not None:
            return replayed
        return super().run(result)

    @_fork_case("PlanTests")
    def test_a_tabs_file_shoots_the_tabs_scene(self):
        p = w.plan(["Packages/macOS/CmuxNext/Sources/CmuxNextTabs/Playground/TabBarPlaygroundView.swift"])
        self.assertEqual(p["swift"], ["tabs"])
        self.assertFalse(p["web"])
        self.assertEqual(p["needs_build"], [])

    @_fork_case("PlanTests")
    def test_the_design_system_shoots_every_leaf_scene(self):
        # Every leaf scene, never a heavy host: a design change must not wait on the app library's build.
        self.assertEqual(w.plan(["Packages/macOS/CmuxNext/Sources/CmuxNextDesign/X.swift"])["swift"],
                         list(w.SHELL_SCENES))

    @_fork_case("PlanTests")
    def test_a_heavy_module_shoots_its_own_hosts_scene(self):
        p = w.plan(["Packages/macOS/CmuxNext/Sources/CmuxNextHomeEngine/ChiefTeleport/ChiefTeleportPlayground.swift"])
        self.assertEqual(p["swift"], ["chief-teleport"])
        self.assertEqual(p["needs_build"], [])
        self.assertEqual(w.plan(["Prototypes/UiLayerHost/Sources/UiHomeHost/UiHomeHostMain.swift"])["swift"],
                         ["chief-teleport"])
        app = "Packages/macOS/CmuxNext/Sources/CmuxNextApp/AppDelegate.swift"
        self.assertEqual(w.plan([app])["needs_build"], [app])
        self.assertEqual(w.plan(["Prototypes/UiLayerHost/Sources/UiShellShootKit/UiShellShootKit.swift"])["swift"],
                         list(w.SHELL_SCENES))

    @_fork_case("PlanTests")
    def test_the_settings_window_and_cloud_ui_shoot_their_own_hosts(self):
        settings = "Packages/macOS/CmuxNext/Sources/CmuxNextSettingsWindow/CustomizationsMenu.swift"
        cloud = "Packages/macOS/CmuxNext/Sources/CmuxNextCloudUI/CloudMoveStrings.swift"
        self.assertEqual(w.plan([settings])["swift"], ["density-overlay"])
        self.assertEqual(w.plan([cloud])["swift"], ["env-secrets"])
        self.assertEqual(w.HEAVY_SCENES["density-overlay"], "cmux-ui-settings")
        self.assertEqual(w.HEAVY_SCENES["env-secrets"], "cmux-ui-cloud")
        self.assertEqual(w.plan(["Prototypes/UiLayerHost/Sources/UiCloudHost/UiCloudHostMain.swift"])["swift"],
                         ["env-secrets"])

    @_fork_case("PlanTests")
    def test_the_action_catalog_shoots_its_menus_host(self):
        for f in ("Packages/macOS/CmuxNext/Sources/CmuxNextActions/ActionRegistry+Menus.swift",
                  "Packages/macOS/CmuxNext/Sources/CmuxNextActions/MenuBarMenuBuilder.swift",
                  "Packages/macOS/CmuxNext/Sources/CmuxNextActions/ActionCatalog.xcstrings"):
            p = w.plan([f])
            self.assertEqual((p["swift"], p["needs_build"]), (["action-menus", "menu-bar"], []), f)
        self.assertEqual(w.HEAVY_SCENES["action-menus"], "cmux-ui-actions")
        self.assertEqual(w.HEAVY_SCENES["menu-bar"], "cmux-ui-actions")
        self.assertEqual(w.plan(["Prototypes/UiLayerHost/Sources/UiActionsHost/UiActionsHostMain.swift"])["swift"],
                         ["action-menus", "menu-bar"])

    @_fork_case("PlanTests")
    def test_the_accounts_module_shoots_its_section_host(self):
        for f in ("Packages/macOS/CmuxNext/Sources/CmuxNextAccounts/Views/AccountRowView.swift",
                  "Packages/macOS/CmuxNext/Sources/CmuxNextAccounts/AccountsStrings.swift",
                  "Packages/macOS/CmuxNext/Sources/CmuxNextAccounts/Localizable.xcstrings"):
            p = w.plan([f])
            self.assertEqual((p["swift"], p["needs_build"]), (["accounts-section"], []), f)
        self.assertEqual(w.HEAVY_SCENES["accounts-section"], "cmux-ui-accounts")
        self.assertEqual(w.plan(["Prototypes/UiLayerHost/Sources/UiAccountsHost/UiAccountsHostMain.swift"])["swift"],
                         ["accounts-section"])

    @_fork_case("PlanTests")
    def test_the_screen_map_names_each_unmapped_file(self):
        app = "Packages/macOS/CmuxNext/Sources/CmuxNextApp/AppDelegate.swift"
        got = w.screen_map([app, "Packages/macOS/CmuxNext/Sources/CmuxNextTabs/X.swift", "webviews/src/a.ts",
                            "README.md"])
        self.assertEqual(got, {app: "needs_build", "Packages/macOS/CmuxNext/Sources/CmuxNextTabs/X.swift": ["tabs"],
                               "webviews/src/a.ts": "web"})

    @_fork_case("PlanTests")
    def test_every_heavy_scene_has_a_host_and_a_module(self):
        drawn = {s for scenes in w.SWIFT_SCENES.values() for s in scenes}
        self.assertEqual(set(w.HEAVY_SCENES) - drawn, set())
        manifest = (ROOT / w.SHELL_PACKAGE / "Package.swift").read_text()
        for product in set(w.HEAVY_SCENES.values()) | {w.SHELL_PRODUCT}:
            self.assertIn(f'"{product}"', manifest)
        for target in w.HEAVY_HOST_SOURCES:
            self.assertTrue((ROOT / w.SHELL_PACKAGE / "Sources" / target).is_dir(), target)

    @_fork_case("PlanTests")
    def test_the_view_modules_shoot_their_own_hosts_scenes(self):
        # Goal auto-ui-preview-under-60s: the biggest needs-an-app-build misses since 13Z, each its own host.
        src = "Packages/macOS/CmuxNext/Sources/"
        # CmuxNextBrowser's host draws the browser chrome and the Screen Sharing helper's screen-share and location states.
        browser = ["browser-chrome", "screen-share-picker", "screen-share-grant", "page-location"]
        for path, scenes in [
            (src + "CmuxNextAgentPane/AgentPaneModel.swift", ["agentpane-native"]),
            (src + "CmuxNextAgentPane/AgentPaneActAsMeCard.swift", ["agentpane-native"]),
            (src + "CmuxNextMacScreen/MacScreenHub.swift", ["mac-screen-home"]),
            (src + "CmuxNextBrowser/CEF/CEFTab.swift", browser),
            (src + "CmuxNextLayout/Geometry/LayoutGeometry.swift", ["layout-columns"]),
            ("Prototypes/UiLayerHost/Sources/UiScreenHost/UiScreenHostMain.swift", ["mac-screen-home"]),
        ]:
            p = w.plan([path])
            self.assertEqual((p["swift"], p["needs_build"]), (scenes, []), path)
        both = w.plan([src + "CmuxNextLayout/A.swift", src + "CmuxNextBrowser/B.swift"])
        self.assertEqual(both["swift"], browser + ["layout-columns"])
        self.assertEqual({w.HEAVY_SCENES[s] for s in both["swift"]}, {"cmux-ui-browser", "cmux-ui-layout"})

    @_fork_case("PlanTests")
    def test_a_module_that_draws_a_bundled_page_shows_that_page(self):
        # AgentActivityHostView is a WKWebView over webviews/src/agent-activity: its Swift gets the page's entries.
        f = "Packages/macOS/CmuxNext/Sources/CmuxNextAgentActivity/AgentActivitySocketSource.swift"
        p = w.plan([f])
        self.assertEqual((p["web"], p["needs_build"], p["swift"]), (True, [], []))
        self.assertEqual(p["web_pages"], list(w.SWIFT_WEB_PAGES["CmuxNextAgentActivity"]))
        self.assertEqual(p["web_page_of"], ["CmuxNextAgentActivity"])
        self.assertEqual(w.screen_map([f]), {f: "web"})
        self.assertNotIn("web_pages", w.plan(["webviews/src/App.tsx"]))
        for pages in w.SWIFT_WEB_PAGES.values():
            for page in pages:
                self.assertTrue((ROOT / page).is_file(), page)
                self.assertTrue(page.startswith(w.WEB_PREFIXES), page)

    @_fork_case("PlanTests")
    def test_swift_outside_the_shell_needs_a_build(self):
        f = "Packages/macOS/CmuxNext/Sources/CmuxNextApp/AppDelegate.swift"
        self.assertEqual(w.plan([f])["needs_build"], [f])
        self.assertEqual(w.plan(["Packages/macOS/CmuxNext/Package.swift"])["needs_build"],
                         ["Packages/macOS/CmuxNext/Package.swift"])

    @_fork_case("PlanTests")
    def test_web_paths_are_a_web_look(self):
        self.assertTrue(w.plan(["webviews/src/App.tsx"])["web"])
        self.assertTrue(w.plan(["cmux-tui/frontends/web/src/x.ts"])["web"])
        self.assertTrue(w.plan(["design/icons/neko-candidates/a.svg"])["web"])
        self.assertTrue(w.plan(["first-party-apps/notes/preview/index.html"])["web"])

    @_fork_case("PlanTests")
    def test_the_web_tree_leaves_out_only_folders_no_web_file_imports(self):
        # bun install, protocol:codegen and the gallery read release-notes/, schemas/, Packages/ fixtures,
        # cmux-tui/crates/ and web/data/; a tree missing one failed every web look (Linux pool, 2026-11-25).
        self.assertEqual(w.WEB_SPARSE[0], "/*")
        left_out = [p[2:].rstrip("/") for p in w.WEB_SPARSE if p.startswith("!/")]
        import re
        spec = re.compile(r"""(?:from\s+|import\s*\(\s*|import\s+|require\(\s*)["'](\.\.?/[^"'?]+)""")
        for base in ("webviews", "first-party-apps", "design"):
            for f in (ROOT / base).rglob("*"):
                if "node_modules" in f.parts or f.suffix not in {".ts", ".tsx", ".mjs", ".js", ".css"} or not f.is_file():
                    continue
                for m in spec.finditer(f.read_text(errors="ignore")):
                    target = (f.parent / m.group(1)).resolve()
                    if ROOT in target.parents:
                        top = target.relative_to(ROOT).parts[0]
                        self.assertNotIn(top, left_out, f"{f.relative_to(ROOT)} imports {m.group(1)}")

    @_fork_case("PlanTests")
    def test_a_linked_module_with_no_scene_is_nothing(self):
        p = w.plan(["Packages/macOS/CmuxNext/Sources/CmuxNextSettings/S.swift"])
        self.assertEqual((p["swift"], p["web"], p["needs_build"]), ([], False, []))


class RequestTests(unittest.TestCase):

    @classmethod
    def setUpClass(cls):
        if cls is RequestTests:
            _ensure_fork_pool()

    def run(self, result=None):
        replayed = _replay_fork_result(self, result)
        if replayed is not None:
            return replayed
        return super().run(result)

    @_fork_case("RequestTests")
    def test_a_good_request_passes(self):
        self.assertEqual(w.check_request(request())["head_sha"], HEAD)

    @_fork_case("RequestTests")
    def test_refusals(self):
        for bad in ({"schema": "x"}, {"repo": "someone/fork"}, {"head_sha": "abc"}, {"recipient": "a b"},
                    {"ui_files": []}, {"ui_files": ["../etc/passwd"]}, {"pushed_at": "yesterday"},
                    {"branch": "-x"}):
            with self.subTest(bad=bad), self.assertRaises(w.LookError):
                w.check_request(request(**bad))


def plan_of(entries, inputs=None, base_inputs=None, everything=("^webviews/src/gallery/",)):
    """What Gallery.scene_plan returns: ENTRIES, and the inputs touched.ts --inputs names (none: nothing cached)."""
    return {"entries": list(entries), "inputs": inputs or {}, "base_inputs": base_inputs or {},
            "everything": list(everything)}


class FakeWorker(w.Worker):
    """The look with the clone and the shell faked: each side is a PNG named by its commit."""

    def __init__(self, state: Path):
        super().__init__(state, "http://100.1.2.3:8765", None, None, host="preview-test")
        self.shot: list[str] = []
        self.prefetched: list[tuple[str, str]] = []

    def prefetch(self, req):
        self.prefetched.append((req["head_sha"], req["base_sha"]))

    def gallery_for(self, sha, avoid=()):
        g = self.web
        g.install = lambda: False
        g.scene_plan = lambda files=None, entries=None, base=None: plan_of(["entry.a"])
        return g

    def web_side(self, sha, entries, gallery=None, keys=None):
        out = self.shot_dir("web", sha)
        out.mkdir(parents=True, exist_ok=True)
        self.shot.append(f"web:{sha}")
        for e in entries:
            (out / f"{e}.png").write_bytes(b"png-" + sha.encode())
        return {e: out / f"{e}.png" for e in entries}

    def ensure_clone(self):
        pass

    def fetch(self, *shas, branches=()):
        pass

    def on_branch_tip_or_landed(self, head, branch):
        return head == HEAD

    def has_gallery(self, sha):
        return getattr(self, "gallery_in_tree", True)

    def ensure_tree(self, tree, sparse, sha):
        self.checked_out = sha

    def tree_sha(self):
        return self.checked_out

    def build_shell(self, cold=False):
        pass

    def shoot_shell(self, scenes, out):
        self.shot.append(self.checked_out)
        out.mkdir(parents=True, exist_ok=True)
        for s in scenes:
            (out / f"{s}.png").write_bytes(b"png-" + self.checked_out.encode())
        return {s: f"{s}.png" for s in scenes}


class HeavyHostTests(unittest.TestCase):

    @classmethod
    def setUpClass(cls):
        if cls is HeavyHostTests:
            _ensure_fork_pool()

    def run(self, result=None):
        replayed = _replay_fork_result(self, result)
        if replayed is not None:
            return replayed
        return super().run(result)

    @_fork_case("HeavyHostTests")
    def test_shoot_product_requests_and_keeps_both_appearances(self):
        with tempfile.TemporaryDirectory() as tmp:
            worker = w.Worker(Path(tmp) / "state", None, None, None, host="t")
            worker.shell_binary = lambda product: Path("/bin/sh")
            out = Path(tmp) / "out"
            receipt = {"shots": [
                {"scene": "tabs", "appearance": "light", "files": ["tabs-light.png"]},
                {"scene": "tabs", "appearance": "dark", "files": ["tabs-dark.png"]},
            ]}
            completed = mock.Mock(returncode=0, stderr="", stdout="")
            def run_shell(*args, **kwargs):
                for name in ("tabs-light.png", "tabs-dark.png"):
                    (out / name).write_bytes(b"png")
                (out / "receipt.json").write_text(json.dumps(receipt))
                return completed

            with mock.patch.object(w.subprocess, "run", side_effect=run_shell) as run:
                got = worker.shoot_product("cmux-ui-layer", ["tabs"], out)
            self.assertEqual(got, {"tabs": {"light": "tabs-light.png", "dark": "tabs-dark.png"}})
            self.assertEqual(run.call_args.args[0][-2:], ["--appearance", "light,dark"])

    @_fork_case("HeavyHostTests")
    def test_scenes_shoot_by_their_host_and_only_heavy_hosts_build_here(self):
        with tempfile.TemporaryDirectory() as tmp:
            worker = w.Worker(Path(tmp) / "state", None, None, None, host="t")
            built, shot = [], []
            worker.build_shell = lambda cold=False, product=w.SHELL_PRODUCT: built.append(product)

            def shoot_product(product, scenes, out):
                shot.append((product, scenes))
                out.mkdir(parents=True)
                for s in scenes:
                    (out / f"{s}.png").write_bytes(b"png")
                return {s: f"{s}.png" for s in scenes}
            worker.shoot_product = shoot_product
            out = Path(tmp) / "out"
            got = worker.shoot_shell(["tabs", "chief-teleport"], out)
            self.assertEqual(got, {"tabs": "tabs.png", "chief-teleport": "chief-teleport.png"})
            self.assertEqual(sorted(p.name for p in out.iterdir()), sorted(got.values()))
            self.assertEqual(built, ["cmux-ui-home"])  # the leaf shell is the caller's build
            self.assertEqual(shot, [("cmux-ui-layer", ["tabs"]), ("cmux-ui-home", ["chief-teleport"])])

    @_fork_case("HeavyHostTests")
    def test_a_failed_heavy_host_keeps_the_other_scenes(self):
        with tempfile.TemporaryDirectory() as tmp:
            worker = w.Worker(Path(tmp) / "state", None, None, None, host="t")

            def build(cold=False, product=w.SHELL_PRODUCT):
                raise w.LookError(f"{product} failed")
            worker.build_shell = build

            def shoot_product(product, scenes, out):
                out.mkdir(parents=True)
                for s in scenes:
                    (out / f"{s}.png").write_bytes(b"png")
                return {s: f"{s}.png" for s in scenes}
            worker.shoot_product = shoot_product
            self.assertEqual(worker.shoot_shell(["tabs", "chief-teleport"], Path(tmp) / "o"), {"tabs": "tabs.png"})
            with self.assertRaisesRegex(w.LookError, "cmux-ui-home failed"):
                worker.shoot_shell(["chief-teleport"], Path(tmp) / "o2")


class LookTests(unittest.TestCase):

    @classmethod
    def setUpClass(cls):
        if cls is LookTests:
            _ensure_fork_pool()

    def run(self, result=None):
        replayed = _replay_fork_result(self, result)
        if replayed is not None:
            return replayed
        return super().run(result)

    @_fork_case("LookTests")
    def test_a_swift_look_posts_and_caches_the_before_by_commit(self):
        with tempfile.TemporaryDirectory() as tmp:
            worker = FakeWorker(Path(tmp))
            receipt = worker.look(request())
            self.assertIsNotNone(receipt["posted_at"], receipt.get("error"))
            self.assertEqual(worker.shot, [BASE, HEAD])
            [scene] = receipt["scenes"]
            self.assertEqual(scene["scene"], "tabs")
            self.assertTrue(scene["changed"])
            self.assertTrue(scene["before"].startswith("http://100.1.2.3:8765/looks/"))
            self.assertIn("swift_after", receipt["stages"])
            self.assertGreaterEqual(receipt["push_to_post_s"], 0)
            [sent] = list((Path(tmp) / "outbox").iterdir())
            self.assertIn("tabs", sent.read_text())
            # The file NOW reads: one ui-preview/v1 receipt for the head, covered.
            doc = json.loads(worker.receipts_path.read_text())
            self.assertEqual(doc["schema"], "ui-preview/v1")
            [row] = doc["receipts"]
            self.assertEqual(row["head_sha"], HEAD)
            self.assertNotIn("before_path", row["scenes"][0])
            # A second look of the same pair shoots nothing again.
            worker.shot.clear()
            worker.look(request())
            self.assertEqual(worker.shot, [])

    @_fork_case("LookTests")
    def test_a_commit_that_is_not_the_repos_own_gets_no_look(self):
        with tempfile.TemporaryDirectory() as tmp:
            worker = FakeWorker(Path(tmp))
            receipt = worker.look(request(head_sha="c" * 40))
            self.assertIsNone(receipt["posted_at"])
            self.assertIn("not the repo's own", receipt["error"])
            self.assertEqual(worker.shot, [])

    @_fork_case("LookTests")
    def test_a_needs_build_change_says_so_and_builds_nothing(self):
        with tempfile.TemporaryDirectory() as tmp:
            worker = FakeWorker(Path(tmp))
            receipt = worker.look(request(ui_files=["Packages/macOS/CmuxNext/Sources/CmuxNextDaemonService/A.swift"]))
            self.assertIn("needs an app build", receipt["error"])
            self.assertEqual(worker.shot, [])

    @_fork_case("LookTests")
    def test_a_web_push_off_main_has_no_gallery_and_shoots_nothing(self):
        # Branches off main carry webviews/ but no gallery: touched.ts was "Module not found" and each one a miss.
        with tempfile.TemporaryDirectory() as tmp:
            worker = FakeWorker(Path(tmp))
            worker.gallery_in_tree = False
            receipt = worker.look(request(ui_files=["webviews/src/a.tsx"]))
            self.assertIsNone(receipt["posted_at"])
            self.assertTrue(receipt["error"].startswith("no scene shows these files"), receipt["error"])
            self.assertTrue(receipt["plan"]["no_gallery"])
            self.assertEqual(worker.shot, [])

    @_fork_case("LookTests")
    def test_a_web_push_with_a_gallery_is_shot(self):
        with tempfile.TemporaryDirectory() as tmp:
            worker = FakeWorker(Path(tmp))
            receipt = worker.look(request(ui_files=["webviews/src/a.tsx"]))
            self.assertIsNotNone(receipt["posted_at"], receipt.get("error"))
            self.assertIn(f"web:{HEAD}", worker.shot)

    @_fork_case("LookTests")
    def test_a_web_only_worker_shoots_no_swift(self):
        with tempfile.TemporaryDirectory() as tmp:
            worker = FakeWorker(Path(tmp))
            worker.swift_on = False
            receipt = worker.look(request())
            self.assertEqual(worker.shot, [])
            self.assertIn("shoots web scenes only", receipt["error"])



class PrSectionTests(unittest.TestCase):
    """post_section: every look reaches its PR's body (the broker's pr_edit ui_preview_section), pictures or why not.
    Leo, 2026-12-16: "they aren't being automatically done"; 0 of 356 looks in 36 h reached a PR before this."""

    @classmethod
    def setUpClass(cls):
        if cls is PrSectionTests:
            _ensure_fork_pool()

    def run(self, result=None):
        replayed = _replay_fork_result(self, result)
        if replayed is not None:
            return replayed
        return super().run(result)


    def worker(self, tmp):
        worker = FakeWorker(Path(tmp))
        worker.section_on = worker.media_on = True
        worker.calls = []

        def lane_gh(argv, stdin):
            worker.calls.append((argv[1], json.loads(stdin)))
            if argv[1] == "get":
                return "4242\n"
            if argv[1] == "media":
                return f"https://raw.githubusercontent.com/manaflow-ai/cmux/pr-media/4242/{json.loads(stdin)['name']}\n"
            return "{}"
        worker.lane_gh = lane_gh
        return worker

    @_fork_case("PrSectionTests")
    def test_a_branch_with_no_open_pr_is_no_pr_not_an_error(self):
        with tempfile.TemporaryDirectory() as tmp:
            worker = self.worker(tmp)

            def lane_gh(argv, stdin):
                raise w.LookError("lane-gh get exited 1: lane-gh: --field 0.number: the data is a list of 0")
            worker.lane_gh = lane_gh
            self.assertIsNone(worker.open_pr("lane/x"))

            def broken(argv, stdin):
                raise w.LookError("lane-gh get exited 1: broker unreachable")
            worker.lane_gh = broken
            with self.assertRaises(w.LookError):
                worker.open_pr("lane/x")

    @_fork_case("PrSectionTests")
    def test_a_look_writes_its_pictures_into_the_prs_section(self):
        with tempfile.TemporaryDirectory() as tmp:
            worker = self.worker(tmp)
            receipt = worker.look(request(ui_files=["webviews/src/a.tsx"]))
            self.assertIsNotNone(receipt.get("section_posted_at"), receipt.get("section_error"))
            [(tool, args)] = [c for c in worker.calls if c[0] == "pr_edit"]
            self.assertEqual((args["number"], args["head_sha"]), (4242, HEAD))
            text = args["ui_preview_section"]
            self.assertTrue(text.startswith("## UI preview"))
            self.assertRegex(text, r"\*\*web entry\.a[^*\n]*: before\*\*\n\n!\[")
            self.assertIn("](https://raw.githubusercontent.com/manaflow-ai/cmux/pr-media/4242/", text)
            self.assertNotIn("|", text)  # pictures full width, never a table
            self.assertNotIn("100.1.2.3", text)
            self.assertNotIn("preview-test", text)
            self.assertIn("cmux app try .", text)

    @_fork_case("PrSectionTests")
    def test_a_look_with_no_change_still_shows_one_after_picture(self):
        # Leo, on a PR without a picture: "i have no idea what that does and there's no screenshot and no way to try
        # out the thing".
        with tempfile.TemporaryDirectory() as tmp:
            worker = self.worker(tmp)
            pics = Path(tmp) / "pics"
            pics.mkdir()
            rows = []
            for scene in ("agent-pane.transcript", "agent-pane.empty"):
                for side in ("before", "after"):
                    (pics / f"{side}-{scene}.png").write_bytes(b"same-pixels")
                rows.append({"kind": "web", "scene": scene, "appearance": "light", "changed": False,
                             "before": "http://x/b.png", "after": "http://x/a.png",
                             "before_path": str(pics / f"before-{scene}.png"),
                             "after_path": str(pics / f"after-{scene}.png")})
            receipt = {"scenes": rows}
            worker.publish_media(request(), rows, receipt)
            media = [args["name"] for tool, args in worker.calls if tool == "media"]
            self.assertEqual(len(media), 1, media)  # one picture: the first unchanged scene's after
            self.assertIn("-after-", media[0])
            self.assertIn("agent-pane.transcript", media[0])
            self.assertNotIn("after_public", rows[1])
            text = w.section_text(request(), rows, receipt)
            self.assertIn("**web agent-pane.transcript, light: after (same as before)**\n\n![", text)
            self.assertIn("](https://raw.githubusercontent.com/manaflow-ai/cmux/pr-media/4242/", text)
            self.assertIn("No visible change: web agent-pane.transcript, light, web agent-pane.empty, light.", text)
            self.assertNotIn("|", text)  # full width, never a table
            self.assertEqual(text.count("!["), 1)
            # A look where a scene changed pictures that one and sends no extra unchanged after.
            rows[1]["changed"] = True
            self.assertIsNone(w.nochange_shot(rows))

    @_fork_case("PrSectionTests")
    def test_a_refused_look_writes_why_with_no_host(self):
        with tempfile.TemporaryDirectory() as tmp:
            worker = self.worker(tmp)
            receipt = worker.refuse(request(), "no ui-preview-swift-standby holder could be leased (cmux37, cmux38) "
                                               "from /Users/cmux/x.log at 100.64.0.1:22")
            worker.post_refusal_section(request(), receipt)
            [(tool, args)] = [c for c in worker.calls if c[0] == "pr_edit"]
            text = args["ui_preview_section"]
            self.assertIn("Not pictured: no ui-preview-swift-standby holder could be leased", text)
            for leak in ("cmux37", "/Users/", "100.64.0.1"):
                self.assertNotIn(leak, text)
            self.assertIn("ui-preview-worker.py", text)

    @_fork_case("PrSectionTests")
    def test_a_needs_build_push_says_a_dev_build_shows_it(self):
        text = w.section_text(request(), [], {"error": "needs an app build (Swift outside the UI shell's modules)"})
        self.assertIn("DEV build of this head", text)

    @_fork_case("PrSectionTests")
    def test_no_pr_or_a_refusal_is_kept_in_the_receipt(self):
        with tempfile.TemporaryDirectory() as tmp:
            worker = self.worker(tmp)
            worker.open_pr = lambda branch: None
            receipt = worker.refuse(request(), "no scene shows these files")
            worker.post_section(request(), receipt)
            self.assertIn("no open PR", receipt["section_error"])
            worker.open_pr = lambda branch: 7

            def refused(argv, stdin):
                raise w.LookError("lane-gh pr_edit exited 1: refused: PR 7's head is ffff")
            worker.lane_gh = refused
            worker.post_section(request(), receipt)
            self.assertIn("head is ffff", receipt["section_error"])

    @_fork_case("PrSectionTests")
    def test_a_test_worker_posts_nothing(self):
        with tempfile.TemporaryDirectory() as tmp:
            self.assertFalse(FakeWorker(Path(tmp)).section_on)  # no --send: outbox only

class SettledShotCacheTests(unittest.TestCase):
    """A web before shot the old way (a fixed 300 ms after ready, so mid-fade) is never paired with an after shot the
    settled way (ui-preview-settle.mjs): the chat-motion-pass scene showed the same false 7.22% diff on every
    transcript push (2026-11-28), its cached before a different point of one fade than each after."""

    @classmethod
    def setUpClass(cls):
        if cls is SettledShotCacheTests:
            _ensure_fork_pool()

    def run(self, result=None):
        replayed = _replay_fork_result(self, result)
        if replayed is not None:
            return replayed
        return super().run(result)


    @_fork_case("SettledShotCacheTests")
    def test_web_shots_cache_under_the_settled_folder(self):
        with tempfile.TemporaryDirectory() as tmp:
            worker = FakeWorker(Path(tmp))
            self.assertEqual(worker.shot_dir("web", BASE), Path(tmp) / "shots" / w.WEB_SHOTS / BASE)
            self.assertEqual(worker.shot_dir("swift", BASE), Path(tmp) / "shots" / "swift" / BASE)
            self.assertNotIn(w.WEB_SHOTS, w.OLD_WEB_SHOTS)

    @_fork_case("SettledShotCacheTests")
    def test_a_before_a_cold_vite_drew_first_is_never_reused(self):
        """The preshoot's agent-pane.access-offer before, its vite's first frame, read 7.91% changed against every
        warm after (#65743, 11-28): the folder and the content keys from before Gallery.warm_up are retired."""
        self.assertEqual(w.WEB_SHOTS, "web-warmed")
        self.assertIn("web-settled", w.OLD_WEB_SHOTS)
        self.assertEqual(w.CONTENT_SCHEMA, "ui-preview-content/3")

    @_fork_case("SettledShotCacheTests")
    def test_a_before_cached_the_old_way_is_shot_again_and_dropped(self):
        with tempfile.TemporaryDirectory() as tmp:
            worker = FakeWorker(Path(tmp))
            old = Path(tmp) / "shots" / "web" / BASE
            old.mkdir(parents=True)
            (old / "entry.a.png").write_bytes(b"png")
            (old / "index.json").write_text(json.dumps({"entry.a": "entry.a.png"}))
            self.assertFalse(worker.is_cached("web", BASE, ["entry.a"]))
            worker.drop_old_web_shots()
            self.assertFalse((Path(tmp) / "shots" / "web").exists())

    @_fork_case("SettledShotCacheTests")
    def test_the_shooter_settles_before_it_shoots(self):
        shoot = (w.HERE / "ui-preview-shoot.mjs").read_text()
        self.assertIn('import { settle } from "./ui-preview-settle.mjs"', shoot)
        self.assertIn("page.evaluate(settle", shoot)
        self.assertNotIn("setTimeout(r, 300)", shoot)


class WarmBeforeTests(unittest.TestCase):
    """shadow-leo: "keep warm per-screen baselines refreshed on merge, re-render only mapped screens"."""

    @classmethod
    def setUpClass(cls):
        if cls is WarmBeforeTests:
            _ensure_fork_pool()

    def run(self, result=None):
        replayed = _replay_fork_result(self, result)
        if replayed is not None:
            return replayed
        return super().run(result)


    @_fork_case("WarmBeforeTests")
    def test_a_warmed_base_makes_the_look_shoot_the_head_alone(self):
        with tempfile.TemporaryDirectory() as tmp:
            worker = FakeWorker(Path(tmp))
            worker.swift_on = True
            done = worker.warm_base(BASE, lambda: False)
            self.assertEqual(done["shot"], list(w.ALL_SWIFT_SCENES))
            worker.shot.clear()
            receipt = worker.look(request())
            self.assertIsNotNone(receipt["posted_at"], receipt.get("error"))
            self.assertEqual(worker.shot, [HEAD])
            self.assertEqual(receipt["before_cached"], {"swift": True})
            self.assertIn("before_s", receipt)
            [row] = json.loads(worker.receipts_path.read_text())["receipts"]
            self.assertEqual(row["before_cached"], {"swift": True})

    @_fork_case("WarmBeforeTests")
    def test_an_unwarmed_base_is_shot_by_the_look(self):
        with tempfile.TemporaryDirectory() as tmp:
            worker = FakeWorker(Path(tmp))
            receipt = worker.look(request())
            self.assertEqual(worker.shot, [BASE, HEAD])
            self.assertEqual(receipt["before_cached"], {"swift": False})
            self.assertGreaterEqual(receipt["before_s"], 0)

    @_fork_case("WarmBeforeTests")
    def test_the_last_eight_warmed_tips_stay(self):
        with tempfile.TemporaryDirectory() as tmp:
            worker = FakeWorker(Path(tmp))
            worker.swift_on = True
            tips = [f"{i:x}" * 40 for i in range(9)]
            for tip in tips:
                worker.warm_base(tip, lambda: False)
            self.assertEqual(worker.warm_tips(), tips[::-1][:w.BASE_TIPS_KEPT])
            shots = Path(tmp) / "shots" / "swift"
            self.assertFalse((shots / tips[0]).exists())
            self.assertTrue((shots / tips[1]).exists())
            self.assertEqual(len([d for d in shots.iterdir() if d.is_dir()]), 8)

    @_fork_case("WarmBeforeTests")
    def test_a_queued_push_stops_the_warm_between_scenes(self):
        with tempfile.TemporaryDirectory() as tmp:
            worker = FakeWorker(Path(tmp))
            worker.swift_on = True
            jobs = queue.Queue()
            real = worker.swift_side

            def side(sha, scenes, branch=None):
                out = real(sha, scenes, branch)
                jobs.put((request(), 0.0))  # a push lands while the first scene shoots
                return out
            worker.swift_side = side
            done = worker.warm_base(BASE, lambda: jobs.unfinished_tasks > 0)
            self.assertTrue(done["stopped"])
            self.assertEqual(done["shot"], [w.ALL_SWIFT_SCENES[0]])
            self.assertEqual(worker.warm_tips(), [])  # unfinished: the next poll goes on
            jobs.get()
            jobs.task_done()
            worker.swift_side = real
            done = worker.warm_base(BASE, lambda: jobs.unfinished_tasks > 0)
            self.assertEqual(done["shot"], list(w.ALL_SWIFT_SCENES[1:]))
            self.assertEqual(worker.warm_tips(), [BASE])


class SwiftLateTests(unittest.TestCase):
    """A web+Swift push posts its web pictures without waiting on the Swift side: 11-28 15:29Z/15:40Z the pulling
    Mac did not answer in 600 s and two pushes whose web shots were ready in under 60 s posted at 710 s and 818 s."""

    @classmethod
    def setUpClass(cls):
        if cls is SwiftLateTests:
            _ensure_fork_pool()

    def run(self, result=None):
        replayed = _replay_fork_result(self, result)
        if replayed is not None:
            return replayed
        return super().run(result)


    FILES = ["Packages/macOS/CmuxNext/Sources/CmuxNextTabs/TabBar.swift", "webviews/src/a.tsx"]

    def held_worker(self, tmp: Path):
        worker = FakeWorker(tmp)
        release = threading.Event()
        shoot = worker.shoot_shell

        def held(scenes, out):
            release.wait(10)
            return shoot(scenes, out)
        worker.shoot_shell = held
        self.addCleanup(release.set)
        return worker, release

    @_fork_case("SwiftLateTests")
    def test_a_slow_swift_side_posts_web_first_and_follows_with_swift(self):
        with tempfile.TemporaryDirectory() as tmp:
            worker, release = self.held_worker(Path(tmp))
            old, w.SWIFT_GRACE_S = w.SWIFT_GRACE_S, 0.2
            self.addCleanup(setattr, w, "SWIFT_GRACE_S", old)
            began = time.monotonic()
            receipt = worker.look(request(ui_files=self.FILES))
            self.assertLess(time.monotonic() - began, 5)
            self.assertIsNotNone(receipt["posted_at"], receipt.get("error"))
            self.assertEqual([s["kind"] for s in receipt["scenes"]], ["web"])
            self.assertEqual(receipt["swift_late"], ["tabs"])
            [first] = list((Path(tmp) / "outbox").iterdir())
            self.assertIn("still shooting", first.read_text())
            release.set()
            [follow] = worker.follow_ups
            follow.join(10)
            self.assertFalse(follow.is_alive())
            texts = sorted(p.read_text() for p in (Path(tmp) / "outbox").iterdir())
            self.assertEqual(len(texts), 2)
            self.assertTrue(any("Swift scenes" in t and "swift tabs" in t for t in texts), texts)
            [row] = json.loads(worker.receipts_path.read_text())["receipts"]
            self.assertEqual(sorted(s["kind"] for s in row["scenes"]), ["swift", "web"])
            self.assertIsNotNone(row["swift_posted_at"])
            self.assertIn("swift_after", row["stages"])

    @_fork_case("SwiftLateTests")
    def test_a_late_swift_side_that_fails_says_why_in_the_follow_up(self):
        with tempfile.TemporaryDirectory() as tmp:
            worker, release = self.held_worker(Path(tmp))
            worker.swift_side = lambda sha, scenes, branch=None: (release.wait(10), (_ for _ in ()).throw(
                w.LookError("the pulling Mac did not answer in 600 s")))[1]
            old, w.SWIFT_GRACE_S = w.SWIFT_GRACE_S, 0.2
            self.addCleanup(setattr, w, "SWIFT_GRACE_S", old)
            receipt = worker.look(request(ui_files=self.FILES))
            self.assertIsNotNone(receipt["posted_at"], receipt.get("error"))
            release.set()
            worker.follow_ups[0].join(10)
            texts = [p.read_text() for p in (Path(tmp) / "outbox").iterdir()]
            self.assertTrue(any("were not shot: the pulling Mac did not answer" in t for t in texts), texts)
            [row] = json.loads(worker.receipts_path.read_text())["receipts"]
            self.assertIn("swift: the pulling Mac did not answer", row["error"])

    @_fork_case("SwiftLateTests")
    def test_a_fast_swift_side_is_in_the_one_post(self):
        with tempfile.TemporaryDirectory() as tmp:
            worker = FakeWorker(Path(tmp))
            receipt = worker.look(request(ui_files=self.FILES))
            self.assertIsNotNone(receipt["posted_at"], receipt.get("error"))
            self.assertEqual([s["kind"] for s in receipt["scenes"]], ["swift", "web"])
            self.assertNotIn("swift_late", receipt)
            self.assertEqual(worker.follow_ups, [])
            self.assertEqual(len(list((Path(tmp) / "outbox").iterdir())), 1)

    @_fork_case("SwiftLateTests")
    def test_a_swift_only_push_waits_for_its_swift_side(self):
        with tempfile.TemporaryDirectory() as tmp:
            worker, release = self.held_worker(Path(tmp))
            old, w.SWIFT_GRACE_S = w.SWIFT_GRACE_S, 0.05
            self.addCleanup(setattr, w, "SWIFT_GRACE_S", old)
            threading.Timer(0.5, release.set).start()
            receipt = worker.look(request())
            self.assertIsNotNone(receipt["posted_at"], receipt.get("error"))
            self.assertEqual([s["kind"] for s in receipt["scenes"]], ["swift"])
            self.assertEqual(worker.follow_ups, [])

    @_fork_case("SwiftLateTests")
    def test_a_new_swift_scene_shoots_after_only_when_the_base_host_is_missing(self):
        with tempfile.TemporaryDirectory() as tmp:
            worker = FakeWorker(Path(tmp))
            calls = []

            def swift_side(sha, scenes, branch=None):
                calls.append((sha, tuple(scenes), branch))
                if sha == BASE:
                    raise w.LookError("cmux-ui-agentpane is not at this commit")
                out = Path(tmp) / sha
                out.mkdir(parents=True, exist_ok=True)
                shots = {}
                for scene in scenes:
                    path = out / f"{scene}.png"
                    path.write_bytes(b"png")
                    shots[scene] = path
                return shots

            worker.swift_side = swift_side
            stages = w.Stages()
            run = w.SwiftRun(worker, request(), ["agentpane-native"], stages)
            self.assertTrue(run.done.wait(2))
            self.assertIsNone(run.error)
            self.assertEqual(run.pairs[0][2], None)
            self.assertTrue(run.pairs[0][3].is_file())
            rows = worker.scene_rows("new-scene", run.pairs)
            self.assertTrue(rows[0]["before_absent"])
            self.assertEqual(calls, [(BASE, ("agentpane-native",), None),
                                     (BASE, ("agentpane-native",), None),
                                     (HEAD, ("agentpane-native",), "lane/x")])

    @_fork_case("SwiftLateTests")
    def test_both_swift_appearances_are_published(self):
        with tempfile.TemporaryDirectory() as tmp:
            worker = FakeWorker(Path(tmp))
            before = {}
            after = {}
            for appearance in w.SWIFT_APPEARANCES:
                before[appearance] = Path(tmp) / f"before-{appearance}.png"
                after[appearance] = Path(tmp) / f"after-{appearance}.png"
                before[appearance].write_bytes(appearance.encode())
                after[appearance].write_bytes((appearance + "-after").encode())
            rows = worker.scene_rows("both", [("swift", "tabs", appearance, before[appearance], after[appearance])
                                               for appearance in w.SWIFT_APPEARANCES])
            self.assertEqual([row["appearance"] for row in rows], ["light", "dark"])
            self.assertEqual({Path(row["after_path"]).name for row in rows},
                             {"swift-tabs-light.png", "swift-tabs-dark.png"})


class SwiftPeerTests(unittest.TestCase):
    """serve --no-swift --swift-peer URL: a web worker on a broker VM hands its Swift scenes to a display Mac's serve
    (POST /shoot), so the Mac needs no broker and a Swift push is not a miss."""

    @classmethod
    def setUpClass(cls):
        if cls is SwiftPeerTests:
            _ensure_fork_pool()

    def run(self, result=None):
        replayed = _replay_fork_result(self, result)
        if replayed is not None:
            return replayed
        return super().run(result)


    def serve_mac(self, tmp: Path):
        mac = FakeWorker(tmp / "mac")
        server = w.http.server.ThreadingHTTPServer(("127.0.0.1", 0), w.make_handler(mac, w.queue.Queue()))
        threading.Thread(target=server.serve_forever, daemon=True).start()
        self.addCleanup(server.server_close)
        self.addCleanup(server.shutdown)
        return mac, f"http://127.0.0.1:{server.server_address[1]}"

    @_fork_case("SwiftPeerTests")
    def test_a_web_worker_posts_a_swift_look_its_peer_shot(self):
        with tempfile.TemporaryDirectory() as tmp:
            mac, url = self.serve_mac(Path(tmp))
            web = FakeWorker(Path(tmp) / "web")
            web.swift_on, web.swift_peer = False, url
            receipt = web.look(request())
            self.assertIsNotNone(receipt["posted_at"], receipt.get("error"))
            self.assertEqual(mac.shot, [BASE, HEAD])
            [scene] = receipt["scenes"]
            self.assertEqual(scene["scene"], "tabs")
            self.assertTrue(scene["changed"])
            # The web worker caches the peer's shots by commit like its own: a second look asks the Mac nothing.
            mac.shot.clear()
            web.look(request())
            self.assertEqual(mac.shot, [])

    @_fork_case("SwiftPeerTests")
    def test_a_web_worker_with_a_peer_takes_swift_only_requests(self):
        with tempfile.TemporaryDirectory() as tmp:
            worker = FakeWorker(Path(tmp))
            worker.swift_on, worker.swift_peer = False, "http://127.0.0.1:9"
            jobs = w.queue.Queue()
            answer = {"seq": 42, "requests": [dict(request(), seq=42)]}
            self.assertEqual(w.follow_once(worker, jobs, 41, lambda tool, args, timeout: answer), 42)
            self.assertFalse(jobs.empty())

    @_fork_case("SwiftPeerTests")
    def test_a_peer_that_does_not_answer_is_named_in_the_receipt(self):
        with tempfile.TemporaryDirectory() as tmp:
            web = FakeWorker(Path(tmp))
            web.swift_on, web.swift_peer = False, "http://127.0.0.1:9"
            receipt = web.look(request())
            self.assertIsNone(receipt["posted_at"])
            self.assertIn("the Swift peer http://127.0.0.1:9 did not answer", receipt["error"])

    @_fork_case("SwiftPeerTests")
    def test_the_mac_refuses_a_bad_ask_and_a_web_only_mac_says_so(self):
        with tempfile.TemporaryDirectory() as tmp:
            mac = FakeWorker(Path(tmp))
            for ask, why in (({"sha": "x", "scenes": ["tabs"]}, "40 hex"),
                             ({"sha": HEAD, "scenes": ["../etc"]}, "scenes must be"),
                             ({"sha": HEAD, "scenes": ["tabs"], "branch": "a b"}, "plain branch")):
                with self.assertRaisesRegex(w.LookError, why):
                    mac.peer_answer(ask)
            mac.swift_on = False
            with self.assertRaisesRegex(w.LookError, "web scenes only"):
                mac.peer_answer({"sha": HEAD, "scenes": ["tabs"]})
            self.assertEqual(mac.shot, [])



class SwiftPullTests(unittest.TestCase):
    """serve --no-swift --swift-pull: the ACL lets a lane VM reach a fleet Mac only on SSH, so the Mac's `pull`
    takes the web worker's Swift asks over its own outbound connection (GET /swift/next, POST /swift/result/ID)."""

    @classmethod
    def setUpClass(cls):
        if cls is SwiftPullTests:
            _ensure_fork_pool()

    def run(self, result=None):
        replayed = _replay_fork_result(self, result)
        if replayed is not None:
            return replayed
        return super().run(result)


    def serve_web(self, tmp: Path):
        web = FakeWorker(tmp / "web")
        web.swift_on, web.swift_peer = False, w.PULL
        server = w.http.server.ThreadingHTTPServer(("127.0.0.1", 0), w.make_handler(web, w.queue.Queue()))
        threading.Thread(target=server.serve_forever, daemon=True).start()
        self.addCleanup(server.server_close)
        self.addCleanup(server.shutdown)
        return web, f"http://127.0.0.1:{server.server_address[1]}"

    @_fork_case("SwiftPullTests")
    def test_a_pulling_mac_shoots_the_web_workers_swift_look(self):
        with tempfile.TemporaryDirectory() as tmp:
            web, url = self.serve_web(Path(tmp))
            mac = FakeWorker(Path(tmp) / "mac")
            stop = threading.Event()
            self.addCleanup(stop.set)
            threading.Thread(target=w.pull_from, args=(mac, url, stop), daemon=True).start()
            deadline = time.monotonic() + 10
            while not web.pulls.polled_at and time.monotonic() < deadline:
                time.sleep(0.02)
            receipt = web.look(request())
            self.assertIsNotNone(receipt["posted_at"], receipt.get("error"))
            self.assertEqual(sorted(mac.shot), sorted([BASE, HEAD]))
            [scene] = receipt["scenes"]
            self.assertEqual(scene["scene"], "tabs")
            self.assertTrue(scene["changed"])
            self.assertEqual(web.pulls.answers, {})
            self.assertEqual(web.pulls.waiting, [])

    @_fork_case("SwiftPullTests")
    def test_no_pulling_mac_fails_at_once_and_is_named(self):
        with tempfile.TemporaryDirectory() as tmp:
            web = FakeWorker(Path(tmp))
            web.swift_on, web.swift_peer = False, w.PULL
            # Pin startup before the patched clock so the no-peer case is past the grace period.
            web.pulls.started_at = 0.0
            with mock.patch.object(w.time, "monotonic", return_value=w.PULL_STALE_S + 1):
                started = time.monotonic()
                receipt = web.look(request())
                self.assertLess(time.monotonic() - started, 5)
            self.assertIsNone(receipt["posted_at"])
            self.assertIn("no display Mac has pulled a Swift job", receipt["error"])

    @_fork_case("SwiftPullTests")
    def test_a_never_polled_mac_is_fresh_only_during_startup_grace(self):
        with mock.patch.object(w.time, "monotonic", return_value=5.0):
            pulls = w.SwiftPulls()
        with mock.patch.object(w.time, "monotonic", return_value=94.0):
            self.assertTrue(pulls.fresh())
            with self.assertRaisesRegex(w.LookError, "did not answer in 0 s"):
                pulls.ask({"sha": HEAD, "scenes": ["tabs"]}, timeout=0)
        with mock.patch.object(w.time, "monotonic", return_value=95.1):
            self.assertFalse(pulls.fresh())
            with self.assertRaisesRegex(w.LookError, "no display Mac has pulled a Swift job"):
                pulls.ask({"sha": HEAD, "scenes": ["tabs"]}, timeout=0)

    @_fork_case("SwiftPullTests")
    def test_a_result_is_taken_only_for_a_job_still_waiting(self):
        pulls = w.SwiftPulls()
        self.assertFalse(pulls.answer("0" * 32, {"shots": {}}))
        pulls.polled_at = time.monotonic()
        got = {}
        t = threading.Thread(target=lambda: got.update(pulls.ask({"sha": HEAD, "scenes": ["tabs"]}, timeout=5)))
        t.start()
        job = pulls.next(timeout=5)
        self.assertEqual(job["sha"], HEAD)
        self.assertTrue(pulls.answer(job["id"], {"sha": HEAD, "shots": {"tabs": "eA=="}}))
        t.join(5)
        self.assertEqual(got["shots"], {"tabs": "eA=="})
        self.assertFalse(pulls.answer(job["id"], {"shots": {}}))  # answered once; its ask is gone
        self.assertIsNone(pulls.next(timeout=0.05))

    @_fork_case("SwiftPullTests")
    def test_a_mac_that_takes_a_job_and_never_answers_times_out(self):
        pulls = w.SwiftPulls()
        pulls.polled_at = time.monotonic()
        threading.Thread(target=lambda: pulls.next(timeout=5), daemon=True).start()
        with self.assertRaisesRegex(w.LookError, "did not answer in 0 s"):
            pulls.ask({"sha": HEAD, "scenes": ["tabs"]}, timeout=0.3)
        self.assertEqual(pulls.answers, {})

    @_fork_case("SwiftPullTests")
    def test_a_serve_without_pull_has_no_job_route(self):
        with tempfile.TemporaryDirectory() as tmp:
            web, url = self.serve_web(Path(tmp))
            web.swift_peer = ""
            with self.assertRaises(w.urllib.error.HTTPError) as err:
                w.urllib.request.urlopen(url + "/swift/next", timeout=5)
            self.assertEqual(err.exception.code, 404)

class FollowTests(unittest.TestCase):
    """serve --follow: the broker's push trigger (lane-gh call ui_preview_requests) feeds the jobs queue."""

    @classmethod
    def setUpClass(cls):
        if cls is FollowTests:
            _ensure_fork_pool()

    def run(self, result=None):
        replayed = _replay_fork_result(self, result)
        if replayed is not None:
            return replayed
        return super().run(result)


    def broker(self, answer):
        calls = []

        def call(tool, args, timeout):
            calls.append((tool, args))
            return answer

        return calls, call

    @_fork_case("FollowTests")
    def test_a_first_start_takes_the_newest_seq_and_no_backlog(self):
        with tempfile.TemporaryDirectory() as tmp:
            jobs = w.queue.Queue()
            calls, call = self.broker({"seq": 41, "requests": [dict(request(), seq=41)]})
            self.assertEqual(w.follow_once(FakeWorker(Path(tmp)), jobs, None, call), 41)
            self.assertTrue(jobs.empty())
            self.assertEqual(calls, [("ui_preview_requests", {"after": 0, "wait": 0})])

    @_fork_case("FollowTests")
    def test_requests_after_the_seq_are_queued_and_the_seq_moves(self):
        with tempfile.TemporaryDirectory() as tmp:
            jobs = w.queue.Queue()
            web = dict(request(ui_files=["webviews/src/a.tsx"]), seq=42)
            bad = {"seq": 43, "schema": "nope"}
            _, call = self.broker({"seq": 43, "requests": [web, bad]})
            self.assertEqual(w.follow_once(FakeWorker(Path(tmp)), jobs, 41, call), 43)
            req, _ = jobs.get_nowait()
            self.assertEqual(req["ui_files"], ["webviews/src/a.tsx"])
            self.assertTrue(jobs.empty())

    @_fork_case("FollowTests")
    def test_a_web_only_worker_leaves_swift_only_requests(self):
        with tempfile.TemporaryDirectory() as tmp:
            worker = FakeWorker(Path(tmp))
            worker.swift_on = False
            jobs = w.queue.Queue()
            _, call = self.broker({"seq": 42, "requests": [dict(request(), seq=42)]})
            self.assertEqual(w.follow_once(worker, jobs, 41, call), 42)
            self.assertTrue(jobs.empty())

    @_fork_case("FollowTests")
    def test_lane_gh_call_reads_the_answers_data_and_names_a_refusal(self):
        from unittest import mock
        ran = []

        def fake(argv, **kw):
            ran.append(argv)
            body = {"ok": True, "status": 200, "data": {"seq": 7}} if argv[2] == "ui_preview_requests" else \
                {"ok": False, "status": 403, "error": "not this VM's file"}
            return mock.Mock(returncode=0 if body["status"] == 200 else 1, stdout=json.dumps(body), stderr="")

        with mock.patch.object(w.subprocess, "run", fake):
            self.assertEqual(w.lane_gh_call("ui_preview_requests", {"after": 0}, 5), {"seq": 7})
            with self.assertRaises(w.LookError):
                w.lane_gh_call("state_put", {"name": "now-census"}, 5, repo="manaflow-ai/cmuxterm-hq")
        self.assertEqual(ran[0][:3], ["lane-gh", "call", "ui_preview_requests"])
        self.assertEqual(ran[1][3:], ["manaflow-ai/cmuxterm-hq", "-"])

    @_fork_case("FollowTests")
    def test_a_state_put_that_wrote_its_commit_201_is_a_success(self):
        # 2026-11-27: state_put answers 201 with the commit it wrote; read as a refusal, every census publish that
        # landed logged "publish exited 1".
        from unittest import mock
        body = {"ok": True, "status": 201, "data": {"name": "now-census", "changed": True, "commit": "fcf0949"}}
        with mock.patch.object(w.subprocess, "run",
                               lambda argv, **kw: mock.Mock(returncode=0, stdout=json.dumps(body), stderr="")):
            self.assertEqual(w.lane_gh_call("state_put", {"name": "now-census"}, 5, repo="manaflow-ai/cmuxterm-hq"),
                             body["data"])

    @_fork_case("FollowTests")
    def test_a_look_a_stopped_worker_left_started_is_looked_at_again_or_closed(self):
        # 2026-12-15/16: 77 of 357 receipts ended started-only, the worker restarted mid-look: no post, no error.
        with tempfile.TemporaryDirectory() as tmp:
            worker = FakeWorker(Path(tmp))
            web = ["webviews/src/a.tsx"]
            old = (w.dt.datetime.now(w.dt.timezone.utc) - w.dt.timedelta(seconds=w.REPLAY_MAX_S + 60))
            fresh = worker.new_receipt(request(head_sha="1" * 40, ui_files=web))
            stale = worker.new_receipt(request(head_sha="2" * 40, ui_files=web,
                                               pushed_at=old.strftime("%Y-%m-%dT%H:%M:%SZ")))
            posted = dict(worker.new_receipt(request(head_sha="3" * 40, ui_files=web)),
                          posted_at=w.utc_now(), stages={"queue": 0.0})
            for r in (fresh, stale, posted):
                worker.write_receipt(r)
            jobs = w.queue.Queue()
            self.assertEqual(sorted(w.resume_interrupted(worker, jobs)), ["1" * 40, "2" * 40])
            req, _ = jobs.get_nowait()
            self.assertEqual((req["head_sha"], req["schema"]), ("1" * 40, w.SCHEMA_REQUEST))
            self.assertTrue(jobs.empty())
            rows = {r["head_sha"]: r for r in json.loads(worker.receipts_path.read_text())["receipts"]}
            self.assertIn("stopped mid-look", rows["2" * 40]["error"])
            self.assertIn("REPLAY_MAX_S", rows["2" * 40]["error"])
            self.assertIsNotNone(rows["2" * 40].get("stages"))
            self.assertTrue(rows["3" * 40]["posted_at"])
            self.assertEqual(w.resume_interrupted(worker, w.queue.Queue()), ["1" * 40])  # still started: once more

    @_fork_case("FollowTests")
    def test_a_host_taking_the_lease_over_posts_nothing_its_predecessor_had(self):
        # Host A led and posted 7614..7616; host B, last leading at 7613, takes the lease over and resumes there.
        with tempfile.TemporaryDirectory() as tmp:
            b = FakeWorker(Path(tmp))
            b.host = "preview-b"
            ago = lambda s: (b.started_at - w.dt.timedelta(seconds=s)).strftime("%Y-%m-%dT%H:%M:%SZ")  # noqa: E731
            web = ["webviews/src/a.tsx"]
            posted = [dict(request(head_sha=f"{n:040x}", ui_files=web, pushed_at=ago(7620 - n + 900)), seq=n)
                      for n in (7614, 7615, 7616)]
            in_flight = dict(request(head_sha=f"{7617:040x}", ui_files=web, pushed_at=ago(30)), seq=7617)
            jobs = w.queue.Queue()
            a_doc = {"schema": w.SCHEMA_RECEIPT, "host": "preview-a",
                     "receipts": [dict(repo=r["repo"], head_sha=r["head_sha"], pushed_at=r["pushed_at"],
                                       posted_at=w.utc_now()) for r in posted]}
            calls, call = self.census({"seq": 7617, "requests": [*posted, in_flight]}, {"preview-a.json": a_doc})
            lines, real = [], w.log
            w.log = lines.append
            try:
                self.assertEqual(w.follow_once(b, jobs, 7613, call), 7617)
            finally:
                w.log = real
            req, _ = jobs.get_nowait()
            self.assertEqual(req["head_sha"], f"{7617:040x}")  # pushed as A stopped: may never have been posted
            self.assertTrue(jobs.empty())
            self.assertFalse(b.receipts_path.exists())  # A's receipts stand: B writes none for A's pushes
            self.assertEqual(sum("its predecessor's, not posted again" in x for x in lines), 3, lines)
            self.assertEqual(sum(c[0] == "get" for c in calls), 2)  # one listing, one blob: once per takeover

    def census(self, answer, files):
        """A broker answering ui_preview_requests with ANSWER and `get` with the census folder holding FILES."""
        import base64
        calls, blobs = [], {}
        listing = []
        for name, doc in files.items():
            text = json.dumps(doc)
            sha = f"{len(blobs):040x}"
            blobs[sha] = base64.b64encode(text.encode()).decode()
            listing.append({"name": name, "sha": sha, "size": len(text)})
        listing.append({"name": "trigger-host.json", "sha": "f" * 40, "size": w.PUBLISH_MAX + 1})

        def call(tool, args, timeout, repo=None, whole=False):
            calls.append((tool, args))
            if tool == "get" and args["path"] == "contents/ui-preview":
                return listing
            if tool == "get":
                return {"content": blobs[args["path"].rsplit("/", 1)[1]], "encoding": "base64"}
            return answer

        return calls, call

    @_fork_case("FollowTests")
    def test_a_replay_older_than_replay_max_gets_an_error_receipt_not_a_late_look(self):
        # 2026-11-28 ~15:06Z gcp-agent-lane-2 took over with its 27T18Z follow-seq and posted the unanswered
        # 27T18-19Z pushes 68,000-72,000 s late. Past REPLAY_MAX_S it now says why in a receipt and looks at none.
        with tempfile.TemporaryDirectory() as tmp:
            b = FakeWorker(Path(tmp))
            b.host = "preview-b"
            ago = lambda s: (b.started_at - w.dt.timedelta(seconds=s)).strftime("%Y-%m-%dT%H:%M:%SZ")  # noqa: E731
            web = ["webviews/src/a.tsx"]
            old = dict(request(head_sha=f"{7810:040x}", ui_files=web, pushed_at=ago(70_000)), seq=7810)
            recent = dict(request(head_sha=f"{7811:040x}", ui_files=web, pushed_at=ago(600)), seq=7811)
            jobs = w.queue.Queue()
            _, call = self.census({"seq": 7811, "requests": [old, recent]}, {})
            self.assertEqual(w.follow_once(b, jobs, 7809, call), 7811)
            self.assertEqual(jobs.get_nowait()[0]["head_sha"], recent["head_sha"])
            self.assertTrue(jobs.empty())
            [row] = json.loads(b.receipts_path.read_text())["receipts"]
            self.assertEqual(row["head_sha"], old["head_sha"])
            self.assertIsNone(row["posted_at"])
            self.assertIn("REPLAY_MAX_S", row["error"])

    @_fork_case("FollowTests")
    def test_a_host_taking_the_lease_over_posts_what_its_predecessor_never_answered(self):
        # 2026-11-27 03:48-04:19Z: A was restarted mid-backlog, so B took over requests A never posted; the time
        # cutoff alone dropped them all as "its predecessor's". Only the ones a poster answered are skipped now.
        with tempfile.TemporaryDirectory() as tmp:
            b = FakeWorker(Path(tmp))
            b.host = "preview-b"
            ago = lambda s: (b.started_at - w.dt.timedelta(seconds=s)).strftime("%Y-%m-%dT%H:%M:%SZ")  # noqa: E731
            web = ["webviews/src/a.tsx"]
            reqs = [dict(request(head_sha=f"{n:040x}", ui_files=web, pushed_at=ago(600)), seq=n)
                    for n in (7710, 7711, 7712, 7713)]
            a_doc = {"schema": w.SCHEMA_RECEIPT, "host": "preview-a", "receipts": [
                dict(repo=reqs[0]["repo"], head_sha=reqs[0]["head_sha"], posted_at=w.utc_now()),
                dict(repo=reqs[1]["repo"], head_sha=reqs[1]["head_sha"], posted_at=None, error="no scene"),
                dict(repo=reqs[2]["repo"], head_sha=reqs[2]["head_sha"], posted_at=None)]}  # started, never ended
            jobs = w.queue.Queue()
            _, call = self.census({"seq": 7713, "requests": reqs}, {"preview-a.json": a_doc})
            self.assertEqual(w.follow_once(b, jobs, 7709, call), 7713)
            taken = []
            while not jobs.empty():
                taken.append(jobs.get_nowait()[0]["head_sha"])
            self.assertEqual(taken, [f"{7712:040x}", f"{7713:040x}"])

    @_fork_case("FollowTests")
    def test_an_unreadable_census_falls_back_to_the_time_cutoff(self):
        with tempfile.TemporaryDirectory() as tmp:
            b = FakeWorker(Path(tmp))
            ago = lambda s: (b.started_at - w.dt.timedelta(seconds=s)).strftime("%Y-%m-%dT%H:%M:%SZ")  # noqa: E731
            old = dict(request(ui_files=["webviews/src/a.tsx"], pushed_at=ago(600)), seq=7710)

            def call(tool, args, timeout, repo=None, whole=False):
                if tool == "get":
                    raise w.LookError("lane-gh call get exited 1: refused")
                return {"seq": 7710, "requests": [old]}

            jobs = w.queue.Queue()
            self.assertEqual(w.follow_once(b, jobs, 7709, call), 7710)
            self.assertTrue(jobs.empty())

    @_fork_case("FollowTests")
    def test_state_put_carries_its_json_on_stdin_not_argv(self):
        # 2026-11-27: a 768 KiB census copy in one argv string failed E2BIG (128 KiB per string on Linux).
        from unittest import mock
        ran = []

        def fake(argv, **kw):
            ran.append((argv, kw.get("input")))
            return mock.Mock(returncode=0, stdout=json.dumps({"status": 200, "data": {}}), stderr="")

        big = {"name": "now-census", "files": {"ui-preview/h.json": "x" * (700 << 10)}}
        with mock.patch.object(w.subprocess, "run", fake):
            w.lane_gh_call("state_put", big, 5, repo="manaflow-ai/cmuxterm-hq")
        argv, stdin = ran[0]
        self.assertEqual(argv, ["lane-gh", "call", "state_put", "manaflow-ai/cmuxterm-hq", "-"])
        self.assertEqual(json.loads(stdin), big)
        self.assertLess(max(map(len, argv)), 128 << 10)

    @_fork_case("FollowTests")
    def test_a_reset_broker_queue_restarts_at_its_newest(self):
        with tempfile.TemporaryDirectory() as tmp:
            _, call = self.broker({"seq": 3, "requests": [], "reset": True})
            self.assertEqual(w.follow_once(FakeWorker(Path(tmp)), w.queue.Queue(), 90, call), 3)


class WarmBaseTests(unittest.TestCase):

    @classmethod
    def setUpClass(cls):
        if cls is WarmBaseTests:
            _ensure_fork_pool()

    def run(self, result=None):
        replayed = _replay_fork_result(self, result)
        if replayed is not None:
            return replayed
        return super().run(result)

    @_fork_case("WarmBaseTests")
    def test_warm_bases_fetches_under_the_per_ref_lock(self):
        with tempfile.TemporaryDirectory() as tmp:
            worker = w.Worker(Path(tmp) / "state", None, None, None, host="t")
            stop = threading.Event()
            fetched = []
            worker.fetch_branches = lambda *branches: fetched.append(branches)
            worker.warm_tips = lambda: []

            def warm_base(tip, should_stop):
                stop.set()
                return {"shot": 0}

            worker.warm_base = warm_base
            with mock.patch.object(w, "git", return_value=HEAD):
                worker.warm_bases(w.queue.Queue(), stop)
            self.assertEqual(fetched, [(w.BASE_BRANCH,)])

    @_fork_case("WarmBaseTests")
    def test_warm_base_skips_remaining_scenes_of_a_product_whose_build_failed(self):
        with tempfile.TemporaryDirectory() as tmp:
            worker = FakeWorker(Path(tmp))
            worker.swift_on = True
            seen = []

            def fail_shell_build(sha, scenes, branch=None):
                seen.extend(scenes)
                product = w.HEAVY_SCENES.get(scenes[0], w.SHELL_PRODUCT)
                if product == w.SHELL_PRODUCT:
                    raise w.LookError(f"the {w.SHELL_PRODUCT} swift build exited 1: There is no XCFramework found")
                return FakeWorker.swift_side(worker, sha, scenes, branch)

            worker.swift_side = fail_shell_build
            done = worker.warm_base(BASE, lambda: False)
            shell_scenes = [s for s in w.ALL_SWIFT_SCENES if w.HEAVY_SCENES.get(s, w.SHELL_PRODUCT) == w.SHELL_PRODUCT]
            other_scenes = [s for s in w.ALL_SWIFT_SCENES if w.HEAVY_SCENES.get(s, w.SHELL_PRODUCT) != w.SHELL_PRODUCT]
            # Shell product attempted exactly ONCE, not once per shell scene
            self.assertEqual([s for s in seen if s in shell_scenes], [shell_scenes[0]])
            # Other products still warmed normally
            self.assertEqual(done["shot"], other_scenes)
            self.assertEqual(len(done["errors"]), len(shell_scenes))
            self.assertTrue(any("skipped" in e for e in done["errors"]))


class SpeedTests(unittest.TestCase):
    """The look's waits that were not the look's (the first real post took 126 s): the receipt publish, the fetch,
    a cold chromium per shot, one look at a time, requests no look shows."""

    @classmethod
    def setUpClass(cls):
        if cls is SpeedTests:
            _ensure_fork_pool()

    def run(self, result=None):
        replayed = _replay_fork_result(self, result)
        if replayed is not None:
            return replayed
        return super().run(result)


    @_fork_case("SpeedTests")
    def test_a_receipt_write_never_waits_on_publish_and_writes_coalesce(self):
        with tempfile.TemporaryDirectory() as tmp:
            worker = FakeWorker(Path(tmp))
            worker.publish_template = "publish {file} {host}"
            gate, began, docs = threading.Event(), threading.Event(), []

            def slow_publish():
                began.set()
                gate.wait(10)
                docs.append(json.loads(worker.receipts_path.read_text()))

            worker.publish_now = slow_publish
            t0 = time.monotonic()
            worker.look(request(ui_files=["webviews/src/a.tsx"]))
            self.assertTrue(began.wait(5))
            for n in range(5):  # five more receipts while the first publish hangs
                worker.write_receipt(dict(worker.new_receipt(request(head_sha=f"{n}" * 40)), stages={}))
            self.assertLess(time.monotonic() - t0, 5, "a look waited on the publish")
            gate.set()
            self.assertTrue(worker.publisher.flush(10))
            # The hung publish, then one for the five writes behind it, carrying them all (the latest doc).
            self.assertEqual(worker.publisher.runs, 2)
            self.assertEqual(len(docs[-1]["receipts"]), 6)

    @_fork_case("SpeedTests")
    def test_the_clone_borrows_the_mirror_and_fetches_nothing_the_mirror_holds(self):
        with tempfile.TemporaryDirectory() as tmp:
            env = {**os.environ, "GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@t", "GIT_COMMITTER_NAME": "t",
                   "GIT_COMMITTER_EMAIL": "t@t"}
            mirror = Path(tmp) / "mirror.git"
            git_fixture_env.init_repo(mirror, "--bare")
            blob = subprocess.run(["git", "-C", str(mirror), "hash-object", "-w", "--stdin"], input=b"x",
                                  capture_output=True, check=True).stdout.decode().strip()
            tree = subprocess.run(["git", "-C", str(mirror), "mktree"], input=f"100644 blob {blob}\ta\n".encode(),
                                  capture_output=True, check=True).stdout.decode().strip()
            sha = subprocess.run(["git", "-C", str(mirror), "commit-tree", tree, "-m", "m"], capture_output=True,
                                 check=True, env=env).stdout.decode().strip()
            worker = w.Worker(Path(tmp) / "state", None, None, None, host="t")
            worker.mirror = mirror
            git_fixture_env.init_repo(worker.clone, "--bare")
            self.assertFalse(worker.has_commit(sha))
            worker.ensure_clone()  # a clone already there: only the alternates line
            worker.ensure_clone()
            alternates = (worker.clone / "objects/info/alternates").read_text().splitlines()
            self.assertEqual(alternates, [str(mirror / "objects")])
            worker.fetch(sha)  # no origin here: a fetch would fail
            self.assertTrue(worker.has_commit(sha))
            no_mirror = w.Worker(Path(tmp) / "state2", None, None, None, host="t")
            no_mirror.mirror = None
            git_fixture_env.init_repo(no_mirror.clone, "--bare")
            no_mirror.ensure_clone()
            self.assertFalse((no_mirror.clone / "objects/info/alternates").exists())
            with self.assertRaises(w.LookError):  # GitHub's turn (here: no origin)
                no_mirror.fetch(sha)

    @_fork_case("SpeedTests")
    def test_a_queued_request_is_prefetched_and_a_needs_build_one_is_refused_at_once(self):
        with tempfile.TemporaryDirectory() as tmp:
            worker = FakeWorker(Path(tmp))
            jobs = w.queue.Queue()
            web = dict(request(ui_files=["webviews/src/a.tsx"]), seq=42)
            app = dict(request(head_sha="d" * 40, ui_files=["Packages/macOS/CmuxNext/Sources/CmuxNextDaemonService/A.swift"]),
                       seq=43)
            tests_only = dict(request(head_sha="e" * 40, ui_files=["Packages/macOS/CmuxNext/Tests/T.swift"]), seq=44)
            _, call = FollowTests().broker({"seq": 44, "requests": [web, app, tests_only]})
            self.assertEqual(w.follow_once(worker, jobs, 41, call), 44)
            req, _ = jobs.get_nowait()
            self.assertEqual(req["head_sha"], HEAD)
            self.assertTrue(jobs.empty())
            self.assertEqual(worker.prefetched, [(HEAD, BASE)])
            rows = {r["head_sha"]: r for r in json.loads(worker.receipts_path.read_text())["receipts"]}
            self.assertIn("needs an app build", rows["d" * 40]["error"])
            self.assertIn("no scene shows", rows["e" * 40]["error"])
            self.assertIsNotNone(rows["d" * 40]["stages"])

    @_fork_case("SpeedTests")
    def test_a_needs_build_file_beside_a_web_file_still_gets_the_web_look(self):
        with tempfile.TemporaryDirectory() as tmp:
            worker = FakeWorker(Path(tmp))
            receipt = worker.look(request(ui_files=["webviews/src/a.tsx",
                                                    "Packages/macOS/CmuxNext/Sources/CmuxNextDaemonService/A.swift"]))
            self.assertIsNotNone(receipt["posted_at"], receipt.get("error"))
            self.assertEqual([s["scene"] for s in receipt["scenes"]], ["entry.a"])
            self.assertIn("needs an app build", receipt["error"])
            self.assertEqual(worker.shot, [f"web:{HEAD}", f"web:{BASE}"])

    @_fork_case("SpeedTests")
    def test_looks_overlap_outside_the_web_tree(self):
        with tempfile.TemporaryDirectory() as tmp:
            worker = FakeWorker(Path(tmp))
            both_fetching = threading.Barrier(2, timeout=5)
            worker.fetch = lambda *shas, **kw: both_fetching.wait()
            jobs = w.queue.Queue()
            for n in "12":
                jobs.put((request(head_sha=n * 40, branch=f"lane/{n}", ui_files=["webviews/src/a.tsx"]),
                          time.monotonic()))
            worker.on_branch_tip_or_landed = lambda head, branch: True
            threads = [threading.Thread(target=w.drain, args=(worker, jobs, True)) for _ in range(2)]
            for t in threads:
                t.start()
            for t in threads:
                t.join(10)
            rows = json.loads(worker.receipts_path.read_text())["receipts"]
            self.assertEqual(sorted(r["head_sha"][0] for r in rows if r.get("posted_at")), ["1", "2"],
                             [r.get("error") for r in rows])

    @_fork_case("SpeedTests")
    def test_a_superseded_head_is_dropped_only_after_it_waited_45_s(self):
        with tempfile.TemporaryDirectory() as tmp:
            worker = FakeWorker(Path(tmp))
            now = time.monotonic()
            old = request()
            worker.note_queued(old, now - 50)
            worker.note_queued(request(head_sha="f" * 40), now - 10)
            self.assertIsNone(worker.superseded_by(old, now - 30, now))  # 30 s queued: it still runs
            self.assertEqual(worker.superseded_by(old, now - 50, now), "f" * 40)
            self.assertIsNone(worker.superseded_by(request(branch="lane/other"), now - 50, now))
            jobs = w.queue.Queue()
            jobs.put((old, now - 50))
            w.drain(worker, jobs, once=True)
            [row] = json.loads(worker.receipts_path.read_text())["receipts"]
            self.assertIn("superseded by ffffffffffff", row["error"])
            self.assertEqual(worker.shot, [])

    @_fork_case("SpeedTests")
    def test_the_shooter_stays_up_between_shots(self):
        with tempfile.TemporaryDirectory() as tmp:
            launches = Path(tmp) / "launches"
            fake = Path(tmp) / "fake-bun"
            fake.write_text(f"""#!{sys.executable}
import json, os, sys
open({str(launches)!r}, "a").write("x")
assert sys.argv[2] == "--serve"
for line in sys.stdin:
    spec = json.loads(line)
    rows = []
    for shot in spec["shots"]:
        open(os.path.join(spec["out"], shot["name"] + ".png"), "wb").write(b"png")
        rows.append({{"name": shot["name"], "file": shot["name"] + ".png"}})
    print(json.dumps({{"shots": rows}}), flush=True)
""")
            fake.chmod(0o755)
            worker = w.Worker(Path(tmp) / "state", None, None, None, host="t")
            (worker.web_tree / "webviews").mkdir(parents=True)
            worker.bun = lambda: str(fake)
            try:
                self.assertEqual(worker.web.shoot(["a.b"], Path(tmp) / "one"),
                                 {"a.b": {"light": "light.a.b.png", "dark": "dark.a.b.png"}})
                self.assertEqual(worker.web.shoot(["c"], Path(tmp) / "two"),
                                 {"c": {"light": "light.c.png", "dark": "dark.c.png"}})
                self.assertEqual(launches.read_text(), "x")
            finally:
                worker.stop_shooter()

    @_fork_case("SpeedTests")
    def test_web_scene_rows_keep_light_and_dark_appearances(self):
        with tempfile.TemporaryDirectory() as tmp:
            worker = FakeWorker(Path(tmp))
            before = {}
            after = {}
            for appearance in w.WEB_APPEARANCES:
                before[appearance] = Path(tmp) / f"before-{appearance}.png"
                after[appearance] = Path(tmp) / f"after-{appearance}.png"
                before[appearance].write_bytes(appearance.encode())
                after[appearance].write_bytes((appearance + "-after").encode())
            rows = worker.scene_rows("look", [("web", "entry.a", appearance,
                                                before[appearance], after[appearance])
                                               for appearance in w.WEB_APPEARANCES])
            self.assertEqual([row["appearance"] for row in rows], ["light", "dark"])
            self.assertEqual([row["scene"] for row in rows], ["entry.a", "entry.a"])



GIT_ENV = {**os.environ, "GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@t", "GIT_COMMITTER_NAME": "t",
           "GIT_COMMITTER_EMAIL": "t@t"}


def git_out(repo: Path, *args: str) -> str:
    return subprocess.run(["git", "-C", str(repo), *args], capture_output=True, text=True, check=True).stdout.strip()


def commit(repo: Path, files: dict, message: str = "m") -> str:
    for name, text in files.items():
        (repo / name).parent.mkdir(parents=True, exist_ok=True)
        (repo / name).write_text(text)
    subprocess.run(["git", "-C", str(repo), "add", "-A"], check=True, env=GIT_ENV)
    subprocess.run(["git", "-C", str(repo), "commit", "-q", "-m", message], check=True, env=GIT_ENV)
    return subprocess.run(["git", "-C", str(repo), "rev-parse", "HEAD"], capture_output=True, text=True,
                          check=True).stdout.strip()


class StallTests(unittest.TestCase):
    """What set the p95 after the speed pass: a 36 s fetch stage (the base tip fetched from GitHub to prove a landed
    head landed) and 56-62 s base-side web shots (pages shot into vite's own restart, entries the base lacks)."""

    @classmethod
    def setUpClass(cls):
        if cls is StallTests:
            _ensure_fork_pool()

    def run(self, result=None):
        replayed = _replay_fork_result(self, result)
        if replayed is not None:
            return replayed
        return super().run(result)


    @_fork_case("StallTests")
    def test_a_head_under_a_base_tip_held_here_asks_github_nothing(self):
        with tempfile.TemporaryDirectory() as tmp:
            src = Path(tmp) / "src"
            subprocess.run(["git", "init", "-q", "-b", w.BASE_BRANCH, str(src)], check=True)
            landed = commit(src, {"a": "1"})
            commit(src, {"a": "2"})
            subprocess.run(["git", "-C", str(src), "checkout", "-q", "-b", "side", landed], check=True)
            fork = commit(src, {"b": "x"})
            mirror = Path(tmp) / "mirror.git"
            git_fixture_env.clone_repo(src, mirror, "--mirror")
            worker = w.Worker(Path(tmp) / "state", None, None, None, host="t")
            worker.mirror = mirror
            git_fixture_env.init_repo(worker.clone, "--bare")
            worker.ensure_clone()
            asked = []
            real_git = w.git
            w.git = lambda repo, *args, **kw: asked.append(args[0]) or real_git(repo, *args, **kw)
            try:
                self.assertTrue(worker.on_branch_tip_or_landed(landed, "lane/x"))
                self.assertEqual(asked, [], "a landed head asked GitHub")
                # A head not under the base tip (another branch's commit): one fetch of the branch and the base,
                # by tracking refspec as the lane VMs' brokered fetch takes it (here: no origin).
                with self.assertRaises(w.LookError):
                    worker.on_branch_tip_or_landed(fork, "lane/x")
                self.assertEqual(asked, ["fetch"])
            finally:
                w.git = real_git

    @_fork_case("StallTests")
    @mock.patch.object(w, "SHALLOW_FETCH", False)  # the branch fetch, the fallback
    def test_every_fetch_is_one_the_brokered_fetch_carries_and_a_branch_tip_passes(self):
        """lane-1/2 (2026-11-26): the lane VMs' git fetch goes through the broker, which carries plain branch names
        and tracking refspecs only; the worker's --filter=blob:none fetch killed every warm-up."""
        with tempfile.TemporaryDirectory() as tmp:
            src = Path(tmp) / "src"
            subprocess.run(["git", "init", "-q", "-b", w.BASE_BRANCH, str(src)], check=True)
            base = commit(src, {"a": "1"})
            subprocess.run(["git", "-C", str(src), "checkout", "-q", "-b", "lane/x"], check=True)
            head = commit(src, {"b": "x"})
            subprocess.run(["git", "-C", str(src), "checkout", "-q", "-b", "other", base], check=True)
            other = commit(src, {"c": "z"})  # on no branch the look names, never landed
            worker = w.Worker(Path(tmp) / "state", None, None, None, host="t")
            worker.mirror = None
            git_fixture_env.init_repo(worker.clone, "--bare")
            subprocess.run(["git", "-C", str(worker.clone), "remote", "add", "origin", str(src)], check=True)
            fetches = []
            real_git = w.git
            w.git = lambda repo, *args, **kw: (args[0] == "fetch" and fetches.append(args)) or real_git(repo, *args,
                                                                                                         **kw)
            try:
                worker.fetch(head, base, branches=("lane/x",))
                self.assertTrue(worker.has_commit(head) and worker.has_commit(base))
                self.assertTrue(worker.on_branch_tip_or_landed(head, "lane/x"))
                self.assertEqual(len(fetches), 1, "the branch tip was fetched again for the ancestry check")
                subprocess.run(["git", "-C", str(worker.clone), "fetch", "-q", "origin", other], check=True)
                self.assertFalse(worker.on_branch_tip_or_landed(other, "lane/x"))
            finally:
                w.git = real_git
            for args in fetches:
                words = [a for a in args[1:] if not a.startswith("-")]
                self.assertEqual(words[0], "origin")
                self.assertFalse([a for a in args if a.startswith("--filter")], args)
                for spec in words[1:]:
                    self.assertRegex(spec, r"^\+refs/heads/([A-Za-z0-9._][A-Za-z0-9._/-]*):refs/remotes/origin/\1$")

    @_fork_case("StallTests")
    def test_a_checkout_that_changes_the_gallery_config_restarts_the_gallery(self):
        with tempfile.TemporaryDirectory() as tmp:
            worker = w.Worker(Path(tmp) / "state", None, None, None, host="t")
            worker.clone.mkdir(parents=True)
            subprocess.run(["git", "init", "-q", str(worker.clone)], check=True)
            one = commit(worker.clone, {"webviews/vite.config.ts": "a", "webviews/src/x.ts": "1"})
            two = commit(worker.clone, {"webviews/src/x.ts": "2"})
            three = commit(worker.clone, {"webviews/vite.config.ts": "b"})
            four = commit(worker.clone, {"webviews/dev-server/galleryHost.ts": "c"})
            stops = []
            g = worker.web
            g.stop = lambda: stops.append(1)
            g.checkout(one)  # first checkout: nothing ran on another config
            g.checkout(two)
            self.assertEqual(stops, [])
            g.checkout(three)
            self.assertEqual(stops, [1])
            g.checkout(four)
            self.assertEqual(stops, [1, 1])
            g.checkout(four)
            self.assertEqual(stops, [1, 1])

    @_fork_case("StallTests")
    def test_an_entry_the_side_lacks_is_a_card_not_a_60_s_wait(self):
        with tempfile.TemporaryDirectory() as tmp:
            worker = w.Worker(Path(tmp) / "state", None, None, None, host="t")
            src = worker.web_tree / "webviews" / "src"
            src.mkdir(parents=True)
            (src / "a.gallery.tsx").write_text('const o = { id: "nested.option" };\nexport default { id: "held.a" };\n')
            (src / "b.gallery.ts").write_text('export default define({ id: "held.b", title: "B" });\n')
            g = worker.web
            self.assertEqual(g.entry_ids(), {"held.a", "held.b"})
            g.checkout = lambda sha: None
            g.install = lambda: False
            g.start = lambda: None
            worker.gallery_for = lambda sha, avoid=(): g
            seen = {}

            def shoot(entries, out, absent=None):
                seen.update(absent or {})
                out.mkdir(parents=True, exist_ok=True)
                files = {}
                for e in entries:
                    files[e] = (w.ABSENT_PREFIX if e in (absent or {}) else "") + f"{e}.png"
                    (out / files[e]).write_bytes(b"png")
                return files

            g.shoot = shoot
            got = worker.web_side(BASE, ["held.a", "new.c"])
            self.assertEqual(seen, {"new.c": BASE})
            self.assertTrue(got["new.c"].name.startswith(w.ABSENT_PREFIX))
            self.assertFalse(got["held.a"].name.startswith(w.ABSENT_PREFIX))

    @_fork_case("StallTests")
    def test_a_new_entry_posts_with_its_before_marked_absent(self):
        with tempfile.TemporaryDirectory() as tmp:
            worker = FakeWorker(Path(tmp))

            def web_side(sha, entries, gallery=None, keys=None):
                out = worker.shot_dir("web", sha)
                out.mkdir(parents=True, exist_ok=True)
                name = (w.ABSENT_PREFIX if sha == BASE else "") + "entry.a.png"
                (out / name).write_bytes(b"png-" + sha.encode())
                return {e: out / name for e in entries}

            worker.web_side = web_side
            receipt = worker.look(request(ui_files=["webviews/src/a.gallery.tsx"]))
            self.assertIsNotNone(receipt["posted_at"], receipt.get("error"))
            [scene] = receipt["scenes"]
            self.assertTrue(scene["before_absent"])
            self.assertNotIn("after_absent", scene)
            [sent] = list((Path(tmp) / "outbox").iterdir())
            self.assertIn("new: not in the base", sent.read_text())


class ConfigPushTests(unittest.TestCase):
    """A push that changes the gallery config (vite.config.ts) restarted the one vite for each side, and each restart
    recompiled the pages cold: 105 s. Now each config keeps its own warm gallery, and the two sides shoot at once."""

    @classmethod
    def setUpClass(cls):
        if cls is ConfigPushTests:
            _ensure_fork_pool()

    def run(self, result=None):
        replayed = _replay_fork_result(self, result)
        if replayed is not None:
            return replayed
        return super().run(result)


    @_fork_case("ConfigPushTests")
    def test_sides_on_two_configs_shoot_at_once_on_two_galleries_and_restart_nothing(self):
        with tempfile.TemporaryDirectory() as tmp:
            class ConfigWorker(FakeWorker):
                web_side = w.Worker.web_side
                gallery_for = w.Worker.gallery_for
                ensure_tree = w.Worker.ensure_tree

                def on_branch_tip_or_landed(self, head, branch):
                    return True

            worker = ConfigWorker(Path(tmp))
            worker.clone.mkdir(parents=True)
            subprocess.run(["git", "init", "-q", str(worker.clone)], check=True)
            base = commit(worker.clone, {"webviews/vite.config.ts": "a", "webviews/src/a.tsx": "1"})
            head = commit(worker.clone, {"webviews/vite.config.ts": "b", "webviews/src/a.tsx": "2"})
            head2 = commit(worker.clone, {"webviews/src/a.tsx": "3"})
            self.assertNotEqual(worker.gallery_key(base), worker.gallery_key(head))
            self.assertEqual(worker.gallery_key(head), worker.gallery_key(head2))
            both_shooting = threading.Barrier(2, timeout=10)
            events = []
            saved = {k: getattr(w.Gallery, k) for k in ("install", "start", "stop", "scene_plan", "shoot")}

            def shoot(g, entries, out, absent=None):
                events.append(("shoot", g.name, g.key))
                if len(events) <= 2:
                    both_shooting.wait()  # the first look: both sides must be shooting at once
                out.mkdir(parents=True, exist_ok=True)
                result = {}
                for e in entries:
                    names = {}
                    for appearance in w.WEB_APPEARANCES:
                        name = f"{appearance}.{e}.png"
                        (out / name).write_bytes(g.key.encode())
                        names[appearance] = name
                    result[e] = names
                return result

            w.Gallery.install = lambda g: False
            w.Gallery.start = lambda g: events.append(("start", g.name))
            w.Gallery.stop = lambda g: events.append(("stop", g.name))
            w.Gallery.scene_plan = lambda g, files=None, entries=None, base=None: plan_of(["entry.a"])
            w.Gallery.shoot = shoot
            try:
                first = worker.look(request(head_sha=head, base_sha=base, ui_files=["webviews/src/a.tsx"]))
                self.assertIsNotNone(first["posted_at"], first.get("error"))
                second = worker.look(request(head_sha=head2, base_sha=base, ui_files=["webviews/src/a.tsx"]))
                self.assertIsNotNone(second["posted_at"], second.get("error"))
            finally:
                for k, v in saved.items():
                    setattr(w.Gallery, k, v)
            shots = [e for e in events if e[0] == "shoot"]
            self.assertEqual({(n, k) for _, n, k in shots[:2]},
                             {("web", worker.gallery_key(head)), ("web-2", worker.gallery_key(base))})
            self.assertEqual(shots[2:], [("shoot", "web", worker.gallery_key(head))])  # base cached; head2 warm
            self.assertNotIn("stop", [e[0] for e in events], events)
            self.assertEqual(len(worker.galleries), 2)
            self.assertNotEqual(worker.galleries[0].port, worker.galleries[1].port)


class ContentCacheTests(unittest.TestCase):
    """The base side keyed by what it is made of (owner, 11-28: "cache the before shots, keyed by content hash ... On a
    hit, skip web_before entirely and render only after. Also prewarm: when feat-cmux-next moves, render the hot
    entries in the background off the push path")."""

    @classmethod
    def setUpClass(cls):
        if cls is ContentCacheTests:
            _ensure_fork_pool()

    def run(self, result=None):
        replayed = _replay_fork_result(self, result)
        if replayed is not None:
            return replayed
        return super().run(result)


    INPUTS = {"entry.a": ["webviews/src/a.tsx"]}

    def worker(self, tmp: str):
        class CacheWorker(FakeWorker):
            web_side = w.Worker.web_side
            gallery_for = w.Worker.gallery_for
            ensure_tree = w.Worker.ensure_tree
            web_sides = w.Worker.web_sides

            def on_branch_tip_or_landed(self, head, branch):
                return True

        worker = CacheWorker(Path(tmp))
        worker.clone.mkdir(parents=True)
        subprocess.run(["git", "init", "-q", str(worker.clone)], check=True)
        return worker

    def patched(self, shots: list, inputs=None):
        saved = {k: getattr(w.Gallery, k) for k in ("install", "start", "stop", "scene_plan", "shoot")}
        w.Gallery.install = lambda g: False
        w.Gallery.start = lambda g: None
        w.Gallery.stop = lambda g: None
        w.Gallery.scene_plan = lambda g, files=None, entries=None, base=None: plan_of(
            entries or ["entry.a"], inputs or self.INPUTS, (inputs or self.INPUTS) if base else {})

        def shoot(g, entries, out, absent=None):
            sha = git_out(g.tree, "rev-parse", "HEAD")
            shots.append(sha)
            out.mkdir(parents=True, exist_ok=True)
            result = {}
            for e in entries:
                names = {}
                for appearance in w.WEB_APPEARANCES:
                    name = f"{appearance}.{e}.png"
                    (out / name).write_bytes(b"png-" + sha.encode())
                    names[appearance] = name
                result[e] = names
            return result

        w.Gallery.shoot = shoot
        self.addCleanup(lambda: [setattr(w.Gallery, k, v) for k, v in saved.items()])

    def look(self, worker, head, base):
        receipt = worker.look(request(head_sha=head, base_sha=base, ui_files=["webviews/src/a.tsx"]))
        self.assertIsNotNone(receipt["posted_at"], receipt.get("error"))
        return receipt

    @_fork_case("ContentCacheTests")
    def test_a_web_side_cache_needs_both_appearances(self):
        with tempfile.TemporaryDirectory() as tmp:
            worker = self.worker(tmp)
            cache = worker.shot_dir("web", BASE)
            cache.mkdir(parents=True)
            light = cache / "entry.a.light.png"
            dark = cache / "entry.a.dark.png"
            light.write_bytes(b"light")
            cache.joinpath("index.json").write_text(json.dumps({"entry.a": {"light": light.name}}))
            self.assertFalse(worker.is_cached("web", BASE, ["entry.a"]))
            dark.write_bytes(b"dark")
            cache.joinpath("index.json").write_text(json.dumps({"entry.a": {"light": light.name,
                                                                                "dark": dark.name}}))
            self.assertTrue(worker.is_cached("web", BASE, ["entry.a"]))

    @_fork_case("ContentCacheTests")
    def test_a_base_that_draws_the_entry_alike_is_not_shot(self):
        with tempfile.TemporaryDirectory() as tmp:
            worker = self.worker(tmp)
            shots = []
            self.patched(shots)
            base1 = commit(worker.clone, {"webviews/src/a.tsx": "1", "webviews/src/other.ts": "x"})
            head1 = commit(worker.clone, {"webviews/src/a.tsx": "2"})
            subprocess.run(["git", "-C", str(worker.clone), "checkout", "-q", base1], check=True)
            base2 = commit(worker.clone, {"webviews/src/other.ts": "y"})  # outside entry.a's inputs
            head2 = commit(worker.clone, {"webviews/src/a.tsx": "3"})
            first = self.look(worker, head1, base1)
            self.assertEqual(sorted(shots), sorted([head1, base1]))
            self.assertEqual(first["web_cache"]["before_misses"], 1)
            shots.clear()
            second = self.look(worker, head2, base2)
            self.assertEqual(shots, [head2], "the base drawn alike was shot again")
            self.assertEqual((second["web_cache"]["before_hits"], second["web_cache"]["before_misses"]), (1, 0))
            self.assertNotIn("web_before", second["stages"])
            shown = worker.state / "looks" / second["look"] / "before" / "web-entry.a-light.png"
            self.assertEqual(shown.read_bytes(), b"png-" + base1.encode())

    @_fork_case("ContentCacheTests")
    def test_a_changed_input_an_everything_file_or_a_new_config_misses(self):
        with tempfile.TemporaryDirectory() as tmp:
            worker = self.worker(tmp)
            shots = []
            self.patched(shots)
            base1 = commit(worker.clone, {"webviews/src/a.tsx": "1", "webviews/vite.config.ts": "a"})
            head1 = commit(worker.clone, {"webviews/src/a.tsx": "2"})
            self.look(worker, head1, base1)
            for change in ({"webviews/src/a.tsx": "9"}, {"webviews/src/gallery/frame.ts": "f"},
                           {"webviews/vite.config.ts": "b"}):
                with self.subTest(change=change):
                    subprocess.run(["git", "-C", str(worker.clone), "checkout", "-q", base1], check=True)
                    base = commit(worker.clone, change)
                    head = commit(worker.clone, {"webviews/src/a.tsx": "4" + base[:6]})
                    shots.clear()
                    receipt = self.look(worker, head, base)
                    self.assertIn(base, shots, "a base drawn differently came from the cache")
                    self.assertEqual(receipt["web_cache"]["before_misses"], 1)

    @_fork_case("ContentCacheTests")
    def test_an_entry_git_cannot_say_or_a_file_the_base_lacks_gets_no_key(self):
        with tempfile.TemporaryDirectory() as tmp:
            worker = self.worker(tmp)
            sha = commit(worker.clone, {"webviews/src/a.tsx": "1", "webviews/vite.config.ts": "a"})
            everything = ["^webviews/src/gallery/"]
            keys = worker.content_keys(sha, {"a": ["webviews/src/a.tsx"], "b": None, "c": ["webviews/src/gone.ts"]},
                                       everything)
            self.assertEqual(set(keys), {"a"})
            self.assertEqual(worker.content_keys(sha, {"a": ["webviews/src/a.tsx"]}, []), {})

    @_fork_case("ContentCacheTests")
    def test_a_head_with_an_older_touched_ts_is_not_passed_inputs(self):
        with tempfile.TemporaryDirectory() as tmp:
            worker = self.worker(tmp)
            worker.bun = lambda: "bun"
            ranker = worker.web.tree / w.GALLERY_RANKER
            ranker.parent.mkdir(parents=True)
            argvs = []
            saved = w.run
            w.run = lambda argv, **kw: argvs.append(argv) or json.dumps({"ranked": [{"id": "entry.a"}]})
            self.addCleanup(setattr, w, "run", saved)
            for text, flags in (("parseArgs({ changed })", False), ("export function entryInputs(", True)):
                ranker.write_text(text)
                argvs.clear()
                got = worker.web.scene_plan(["webviews/src/a.tsx"], base=BASE)
                self.assertEqual(got["entries"], ["entry.a"])
                self.assertEqual("--inputs" in argvs[0], flags)
                self.assertEqual("--base" in argvs[0], flags)


    @_fork_case("ContentCacheTests")
    def test_feat_cmux_next_moving_prewarms_the_hot_entries_and_the_next_base_hits(self):
        with tempfile.TemporaryDirectory() as tmp:
            worker = self.worker(tmp)
            shots = []
            self.patched(shots)
            base1 = commit(worker.clone, {"webviews/src/a.tsx": "1", "webviews/src/other.ts": "x"})
            head1 = commit(worker.clone, {"webviews/src/a.tsx": "2"})
            self.look(worker, head1, base1)  # entry.a is hot now (the receipts' web_entries)
            self.assertEqual(worker.hot_entries(), ["entry.a"])
            subprocess.run(["git", "-C", str(worker.clone), "checkout", "-q", base1], check=True)
            tip = commit(worker.clone, {"webviews/src/a.tsx": "5"})
            subprocess.run(["git", "-C", str(worker.clone), "update-ref", f"refs/remotes/origin/{w.BASE_BRANCH}", tip],
                           check=True)
            worker.web.proc = SameConfigSidesTests.Alive()
            with worker.looks_lock:
                worker.looks_running = 1
            self.assertIsNone(worker.prewarm(), "the prewarm ran beside a look")
            with worker.looks_lock:
                worker.looks_running = 0
            shots.clear()
            done = worker.prewarm()
            self.assertEqual((done["tip"], done["shot"]), (tip, 1))
            self.assertEqual(shots, [tip])
            self.assertIsNone(worker.prewarm(), "one tip prewarmed twice")
            later = commit(worker.clone, {"webviews/src/other.ts": "z"})  # the tip's child: entry.a drawn alike
            head = commit(worker.clone, {"webviews/src/a.tsx": "6"})
            shots.clear()
            receipt = self.look(worker, head, later)
            self.assertEqual(shots, [head])
            self.assertEqual(receipt["web_cache"]["before_hits"], 1)


class SameConfigSidesTests(unittest.TestCase):
    """Sides on one gallery config shot one after the other on one vite, so web_before sat on every look's path
    (p50 5.8 s, p95 19.7 s on gcp-agent-lane-1, 2026-11-28). Now an idle twin vite on that config takes the base."""

    @classmethod
    def setUpClass(cls):
        if cls is SameConfigSidesTests:
            _ensure_fork_pool()

    def run(self, result=None):
        replayed = _replay_fork_result(self, result)
        if replayed is not None:
            return replayed
        return super().run(result)


    class Alive:
        def poll(self):
            return None

    def worker_with_two_galleries(self, tmp: str):
        class ConfigWorker(FakeWorker):
            web_side = w.Worker.web_side
            gallery_for = w.Worker.gallery_for
            ensure_tree = w.Worker.ensure_tree
            idle_twin = w.Worker.idle_twin
            web_sides = w.Worker.web_sides

            def on_branch_tip_or_landed(self, head, branch):
                return True

        worker = ConfigWorker(Path(tmp))
        worker.clone.mkdir(parents=True)
        subprocess.run(["git", "init", "-q", str(worker.clone)], check=True)
        base = commit(worker.clone, {"webviews/vite.config.ts": "a", "webviews/src/a.tsx": "1"})
        head = commit(worker.clone, {"webviews/src/a.tsx": "2"})
        self.assertEqual(worker.gallery_key(base), worker.gallery_key(head))
        twin = w.Gallery(worker, worker.state / "web-2", w.GALLERY_PORT + 1, "web-2")
        worker.galleries.append(twin)
        for g in worker.galleries:
            g.key = worker.gallery_key(base)
            g.proc = self.Alive()
        return worker, base, head, twin

    def run_look(self, worker, base, head, shoot):
        saved = {k: getattr(w.Gallery, k) for k in ("install", "start", "stop", "scene_plan", "shoot")}
        stops = []
        w.Gallery.install = lambda g: False
        w.Gallery.start = lambda g: None
        w.Gallery.stop = lambda g: stops.append(g.name)
        w.Gallery.scene_plan = lambda g, files=None, entries=None, base=None: plan_of(["entry.a"])
        w.Gallery.shoot = shoot
        try:
            receipt = worker.look(request(head_sha=head, base_sha=base, ui_files=["webviews/src/a.tsx"]))
        finally:
            for k, v in saved.items():
                setattr(w.Gallery, k, v)
        self.assertEqual(stops, [], "a side restarted a vite")
        return receipt

    @_fork_case("SameConfigSidesTests")
    def test_sides_on_one_config_shoot_at_once_on_an_idle_twin(self):
        with tempfile.TemporaryDirectory() as tmp:
            worker, base, head, twin = self.worker_with_two_galleries(tmp)
            both = threading.Barrier(2, timeout=10)
            shots = []

            def shoot(g, entries, out, absent=None):
                shots.append(g.name)
                both.wait()  # raises BrokenBarrierError (no shot) unless both sides shoot at once
                out.mkdir(parents=True, exist_ok=True)
                result = {}
                for e in entries:
                    names = {}
                    for appearance in w.WEB_APPEARANCES:
                        name = f"{appearance}.{e}.png"
                        (out / name).write_bytes(g.name.encode())
                        names[appearance] = name
                    result[e] = names
                return result

            receipt = self.run_look(worker, base, head, shoot)
            self.assertIsNotNone(receipt["posted_at"], receipt.get("error"))
            self.assertEqual(sorted(shots), ["web", "web-2"])

    @_fork_case("SameConfigSidesTests")
    def test_a_busy_or_stopped_twin_leaves_the_sides_one_after_the_other(self):
        for why in ("busy", "stopped"):
            with self.subTest(why), tempfile.TemporaryDirectory() as tmp:
                worker, base, head, twin = self.worker_with_two_galleries(tmp)
                if why == "busy":
                    twin.lock.acquire()  # another look holds it
                else:
                    twin.proc = None  # its vite is down: a cold start would cost more than waiting
                shots = []

                def shoot(g, entries, out, absent=None):
                    shots.append(g.name)
                    out.mkdir(parents=True, exist_ok=True)
                    result = {}
                    for e in entries:
                        names = {}
                        for appearance in w.WEB_APPEARANCES:
                            name = f"{appearance}.{e}.png"
                            (out / name).write_bytes(str(len(shots)).encode())
                            names[appearance] = name
                        result[e] = names
                    return result

                receipt = self.run_look(worker, base, head, shoot)
                self.assertIsNotNone(receipt["posted_at"], receipt.get("error"))
                self.assertEqual(shots, ["web", "web"])


class FetchPathTests(unittest.TestCase):
    """A look's fetch fetched the busy base branch every time and held one lock for every fetch, so a burst of
    pushes waited in line (fetch p95 19.4 s, four looks 166-190 s at 01:23Z on 2026-11-28)."""

    @classmethod
    def setUpClass(cls):
        if cls is FetchPathTests:
            _ensure_fork_pool()

    def run(self, result=None):
        replayed = _replay_fork_result(self, result)
        if replayed is not None:
            return replayed
        return super().run(result)


    def clone_of(self, tmp: str):
        Path(tmp).mkdir(parents=True, exist_ok=True)
        src = Path(tmp) / "src"
        subprocess.run(["git", "init", "-q", "-b", w.BASE_BRANCH, str(src)], check=True)
        base = commit(src, {"a": "1"})
        worker = w.Worker(Path(tmp) / "state", None, None, None, host="t")
        worker.mirror = None
        git_fixture_env.init_repo(worker.clone, "--bare")
        subprocess.run(["git", "-C", str(worker.clone), "remote", "add", "origin", str(src)], check=True)
        return src, worker, base

    @_fork_case("FetchPathTests")
    @mock.patch.object(w, "SHALLOW_FETCH", False)  # the branch fetch, the fallback
    def test_a_head_that_brings_its_base_fetches_only_its_branch(self):
        with tempfile.TemporaryDirectory() as tmp:
            src, worker, base = self.clone_of(tmp)
            subprocess.run(["git", "-C", str(src), "checkout", "-q", "-b", "lane/x"], check=True)
            head = commit(src, {"b": "x"})
            fetched = []
            real_git = w.git
            w.git = lambda repo, *a, **kw: (a[0] == "fetch" and fetched.append(a[-1])) or real_git(repo, *a, **kw)
            try:
                worker.fetch(head, base, branches=("lane/x",))
                self.assertTrue(worker.on_branch_tip_or_landed(head, "lane/x"))
            finally:
                w.git = real_git
            self.assertEqual(fetched, ["+refs/heads/lane/x:refs/remotes/origin/lane/x"])

    @_fork_case("FetchPathTests")
    def test_a_missing_head_comes_by_id_at_depth_one_and_a_refusal_falls_back_to_its_branch(self):
        """11-28/29: fetch p95 38.6 s, max 176 s going through the branch's whole gap; a head by id at depth 1 is
        two commits' trees. A fetch the remote refuses (the brokered one) leaves the branch fetch to do it."""
        with tempfile.TemporaryDirectory() as tmp:
            src, worker, base = self.clone_of(tmp)
            subprocess.run(["git", "-C", str(src), "checkout", "-q", "-b", "lane/x"], check=True)
            for i in range(3):
                head = commit(src, {f"b{i}": "x"})
            fetched = []
            real_git = w.git
            w.git = lambda repo, *a, **kw: (a[0] == "fetch" and fetched.append(a)) or real_git(repo, *a, **kw)
            try:
                worker.fetch(head, base, branches=("lane/x",))
            finally:
                w.git = real_git
            self.assertTrue(worker.has_commit(head) and worker.has_commit(base))
            self.assertEqual(len(fetched), 1)
            self.assertIn("--depth=1", fetched[0])
            self.assertEqual(fetched[0][-2:], (head, base))
            self.assertNotIn("+refs/heads/lane/x:refs/remotes/origin/lane/x", fetched[0])
            # a remote that refuses --depth: the branch fetch brings the head
            src2, worker2, base2 = self.clone_of(str(Path(tmp, "two")))
            subprocess.run(["git", "-C", str(src2), "checkout", "-q", "-b", "lane/y"], check=True)
            head2 = commit(src2, {"y": "1"})
            fetched = []

            def refuse(repo, *a, **kw):
                if a[0] == "fetch":
                    fetched.append(a)
                    if "--depth=1" in a:
                        raise w.LookError("fetch --depth: refused")
                return real_git(repo, *a, **kw)

            w.git = refuse
            try:
                worker2.fetch(head2, base2, branches=("lane/y",))
            finally:
                w.git = real_git
            self.assertTrue(worker2.has_commit(head2))
            self.assertEqual(fetched[-1][-1], "+refs/heads/lane/y:refs/remotes/origin/lane/y")

    @_fork_case("FetchPathTests")
    @mock.patch.object(w, "SHALLOW_FETCH", False)  # the branch fetch, the fallback
    def test_two_branches_fetch_at_once_and_one_branch_fetches_once(self):
        with tempfile.TemporaryDirectory() as tmp:
            src, worker, base = self.clone_of(tmp)
            heads = {}
            for b in ("lane/x", "lane/y"):
                subprocess.run(["git", "-C", str(src), "checkout", "-q", "-b", b, base], check=True)
                heads[b] = commit(src, {b.replace("/", "-"): "1"})
            inside = threading.Barrier(2, timeout=10)
            fetched = []
            real = worker.fetch_branches

            def fetch_branches(*names):
                fetched.append(names)
                if names != (w.BASE_BRANCH,):
                    inside.wait()  # both branches' fetches must be running at once
                real(*names)

            worker.fetch_branches = fetch_branches
            runs = [threading.Thread(target=worker.fetch, args=(heads[b], base), kwargs={"branches": (b,)})
                    for b in heads]
            for t in runs:
                t.start()
            for t in runs:
                t.join(15)
            self.assertTrue(all(worker.has_commit(h) for h in heads.values()), fetched)
            # A look after its prefetch: the head is here, so nothing is fetched again.
            worker.fetch(heads["lane/x"], base, branches=("lane/x",))
            self.assertEqual(sorted(fetched), [("lane/x",), ("lane/y",)])


class ColdSideTests(unittest.TestCase):
    """A config push's side on a restarted vite recompiled agent-pane's React Compiler pass cold (41-63 s; App.tsx
    alone ~33 s) and re-optimized deps a sibling had already bundled. Every gallery vite now reads one transform
    cache on disk, and each config keeps its own deps folder."""

    @classmethod
    def setUpClass(cls):
        if cls is ColdSideTests:
            _ensure_fork_pool()

    def run(self, result=None):
        replayed = _replay_fork_result(self, result)
        if replayed is not None:
            return replayed
        return super().run(result)


    @_fork_case("ColdSideTests")
    def test_every_gallery_vite_shares_the_transform_cache_and_each_config_its_deps(self):
        with tempfile.TemporaryDirectory() as tmp:
            worker = FakeWorker(Path(tmp))
            g2 = w.Gallery(worker, worker.state / "web-2", w.GALLERY_PORT + 1, "web-2")
            worker.galleries.append(g2)
            for g in worker.galleries:
                (g.tree / "webviews" / "node_modules").mkdir(parents=True)
            worker.web.key, g2.key = "k1", "k1"
            e1, e2 = worker.web.vite_env(), g2.vite_env()
            self.assertEqual(e1["CMUX_VITE_TRANSFORM_CACHE"], e2["CMUX_VITE_TRANSFORM_CACHE"])
            self.assertEqual(e1["CMUX_VITE_TRANSFORM_CACHE"], str(worker.state / "vite-transforms"))
            self.assertEqual(e1["CMUX_REACT_COMPILER"], "oxc")
            self.assertNotEqual(e1["CMUX_VITE_CACHE_DIR"], e2["CMUX_VITE_CACHE_DIR"])  # never one folder for two vites
            # Inside webviews/ (the gallery's fs.allow), so vite serves it.
            self.assertTrue(e1["CMUX_VITE_CACHE_DIR"].startswith(str(worker.web.tree / "webviews") + os.sep))
            # A spare on the same config starts from the sibling's bundled deps, not a scan and bundle.
            deps = worker.web.deps_dir() / "deps"
            deps.mkdir(parents=True)
            (deps / "_metadata.json").write_text('{"configHash": "x"}')
            (worker.web.deps_dir() / "deps_temp_1").mkdir()
            g2.seed_deps()
            self.assertEqual((g2.deps_dir() / "deps" / "_metadata.json").read_text(), '{"configHash": "x"}')
            self.assertFalse((g2.deps_dir() / "deps_temp_1").exists())
            # A gallery back on a config it served keeps that config's folder; the newest DEPS_KEYS stay.
            for i in range(w.DEPS_KEYS + 2):
                worker.web.key = f"n{i}"
                worker.web.seed_deps()
                os.utime(worker.web.deps_dir(), (1000 + i, 1000 + i))
            left = sorted(p.name for p in (worker.web.tree / "webviews" / "node_modules").glob(".vite-*"))
            self.assertEqual(len(left), w.DEPS_KEYS)
            self.assertIn(f".vite-n{w.DEPS_KEYS + 1}", left)
            self.assertNotIn(".vite-n0", left)

    @_fork_case("ColdSideTests")
    def test_the_transform_cache_is_pruned_oldest_first_under_its_cap(self):
        with tempfile.TemporaryDirectory() as tmp:
            folder = Path(tmp) / "vite-transforms"
            for i in range(8):
                f = folder / f"{i:02x}" / f"{i}.json"
                f.parent.mkdir(parents=True)
                f.write_bytes(b"x" * (256 << 10))
                os.utime(f, (1000 + i, 1000 + i))
            self.assertEqual(w.prune_transforms(folder, cap_mb=4), 0)  # 2 MB under a 4 MB cap: nothing
            self.assertEqual(w.prune_transforms(folder, cap_mb=1), 5)  # down to 3/4 MB: the 5 oldest go
            self.assertEqual(sorted(p.name for p in folder.rglob("*.json")), ["5.json", "6.json", "7.json"])
            self.assertEqual(w.prune_transforms(Path(tmp) / "absent"), 0)


LOOK = "http://100.64.0.1:8765/looks/" + "f" * 32 + "/"


class PublishTests(unittest.TestCase):
    """The census copy goes through the broker's state_put, which refuses a file over 1 MiB: the local file passed it
    on 2026-11-26 (1.4 MB) and NOW read a copy 12 h old, 3 covered of 2203 pushes."""

    @classmethod
    def setUpClass(cls):
        if cls is PublishTests:
            _ensure_fork_pool()

    def run(self, result=None):
        replayed = _replay_fork_result(self, result)
        if replayed is not None:
            return replayed
        return super().run(result)


    def receipt(self, n: int, pushed: "w.dt.datetime") -> dict:
        at = pushed.strftime("%Y-%m-%dT%H:%M:%SZ")
        return {"repo": "manaflow-ai/cmux", "head_sha": f"{n:040x}", "base_sha": BASE, "branch": f"lane/x{n}",
                "pushed_at": at, "ui_files": ["webviews/src/a.tsx"], "recipient": "lane-x", "posted_at": at,
                "scenes": [{"scene": "agent-pane.x", "kind": "web", "before": f"{LOOK}before/web-agent-pane.x.png",
                            "after": f"{LOOK}after/web-agent-pane.x.png", "changed": True,
                            "before_path": "/tmp/b.png"}],
                "plan": {"web": True, "needs_build": [], "swift": [], "nothing": []}, "look": "f" * 32,
                "web_entries": [f"agent-pane.e{i}" for i in range(20)], "stages": {"fetch": 1.0, "web_after": 9.0},
                "error": "x" * 2000}

    @_fork_case("PublishTests")
    def test_a_full_receipts_file_publishes_under_the_cap_newest_kept(self):
        now = w.dt.datetime(2026, 11, 26, 23, 30, tzinfo=w.dt.timezone.utc)
        rows = [self.receipt(n, now - w.dt.timedelta(minutes=2 * (3000 - n))) for n in range(3000)]  # 100 h of pushes
        doc = {"schema": "ui-preview/v1", "host": "h", "at": "2026-11-26T23:30:00Z", "receipts": rows}
        self.assertGreater(len(json.dumps(doc, indent=1)), 4 << 20)
        text = w.publish_doc(doc, now)
        self.assertLessEqual(len(text.encode()), w.PUBLISH_MAX)
        out = json.loads(text)
        self.assertEqual(out["schema"], "ui-preview/v1")
        got = out["receipts"]
        self.assertEqual(got[-1]["head_sha"], f"{2999:040x}", "the newest receipt is kept")
        oldest = min(w.parse_ts(r["pushed_at"]) for r in got)
        self.assertGreaterEqual(oldest, now - w.dt.timedelta(hours=w.PUBLISH_WINDOW_H))
        self.assertEqual(len(got), 25 * 30, "every receipt in the window fits once its look detail is left out")
        self.assertLess(len(text.encode()) / len(got), 700, "a busy host's day (about 1000 pushes) fits under the cap")
        row = got[-1]
        # What NOW's covered_seconds reads stays; the look's detail does not.
        for key in ("repo", "head_sha", "pushed_at", "ui_files", "recipient", "posted_at"):
            self.assertIn(key, row)
        self.assertEqual(row["look_base"], LOOK)
        self.assertEqual(row["scenes"], [{"scene": "agent-pane.x", "kind": "web",
                                          "before": "before/web-agent-pane.x.png",
                                          "after": "after/web-agent-pane.x.png"}])
        for key in ("stages", "plan", "web_entries", "look", "base_sha"):
            self.assertNotIn(key, row)
        self.assertLessEqual(len(row["error"]), 200)
        wide = dict(rows[-1], ui_files=[f"webviews/src/f{i}.tsx" for i in range(900)])
        one = json.loads(w.publish_doc(dict(doc, receipts=[wide]), now))["receipts"][0]
        self.assertEqual((len(one["ui_files"]), one["ui_files_n"]), (w.PUBLISH_FILES, 900))
        small = w.publish_doc(doc, now, limit=50_000)
        self.assertLessEqual(len(small.encode()), 50_000)
        self.assertEqual(json.loads(small)["receipts"][-1]["head_sha"], f"{2999:040x}")
        with self.assertRaises(ValueError):
            w.publish_doc({"schema": "other"}, now)

    @_fork_case("PublishTests")
    def test_a_refused_publish_is_logged(self):
        with tempfile.TemporaryDirectory() as tmp:
            worker = FakeWorker(Path(tmp))
            refuse = Path(tmp) / "refuse.py"
            refuse.write_text("import sys\nsys.exit('refused: over STATE_MAX')\n")
            worker.publish_template = f"{sys.executable} {refuse} {{file}} {{host}}"
            lines = []
            real = w.log
            w.log = lines.append
            try:
                w.Worker.publish_now(worker)
            finally:
                w.log = real
            self.assertTrue(any("publish exited 1" in x and "STATE_MAX" in x for x in lines), lines)


class SendTests(unittest.TestCase):
    """A post names the pushing session HOST/NAME: a bare NAME's fleet lookup refuses while any machine is unread."""

    @classmethod
    def setUpClass(cls):
        if cls is SendTests:
            _ensure_fork_pool()

    def run(self, result=None):
        replayed = _replay_fork_result(self, result)
        if replayed is not None:
            return replayed
        return super().run(result)


    @_fork_case("SendTests")
    def test_a_bare_recipient_goes_to_its_host_first(self):
        self.assertEqual(w.send_targets(request(recipient="lane-x", recipient_host="fs-agent-lane-1")),
                         ["fs-agent-lane-1/lane-x", "lane-x"])
        self.assertEqual(w.send_targets(request()), ["gcp-agent-lane-12/lane-x"])
        self.assertEqual(w.send_targets(request(recipient="lane-x", recipient_host=None)), ["lane-x"])

    def fake_send(self, tmp: str, refuse: set) -> str:
        script = Path(tmp) / "send.sh"
        log = Path(tmp) / "sent.log"
        script.write_text("#!/bin/sh\ncat >/dev/null\necho \"$1\" >> %s\n" % log
                          + "".join(f'[ "$1" = "{r}" ] && {{ echo "lane-gh send: a report reads faster with its '
                                    f'state: add --state" >&2; echo "lane-gh: send: no session named \'{r}\'" >&2;'
                                    f' exit 1; }}\n' for r in refuse) + "exit 0\n")
        script.chmod(0o755)
        return f"{script} {{recipient}}"

    @_fork_case("SendTests")
    def test_a_moved_session_falls_back_to_the_bare_name(self):
        with tempfile.TemporaryDirectory() as tmp:
            worker = w.Worker(Path(tmp) / "state", None, self.fake_send(tmp, {"h1/lane-x"}), None, host="t")
            w.SEND_RETRY_S, keep = 0, w.SEND_RETRY_S
            try:
                self.assertEqual(worker.send(["h1/lane-x", "lane-x"], "hi\n"), "lane-x")
            finally:
                w.SEND_RETRY_S = keep
            self.assertEqual((Path(tmp) / "sent.log").read_text().split(), ["h1/lane-x", "lane-x"])

    @_fork_case("SendTests")
    def test_a_refusal_names_the_refusal_not_the_hint(self):
        with tempfile.TemporaryDirectory() as tmp:
            worker = w.Worker(Path(tmp) / "state", None, self.fake_send(tmp, {"lane-x"}), None, host="t")
            with self.assertRaises(w.LookError) as caught:
                worker.send(["lane-x"], "hi\n")
            self.assertIn("no session named 'lane-x'", str(caught.exception))
            self.assertNotIn("reads faster", str(caught.exception))


class ErrorNoteTests(unittest.TestCase):
    """A push whose own code stops touched.ts gets a note saying why, not silence; posted_at stays null."""

    @classmethod
    def setUpClass(cls):
        if cls is ErrorNoteTests:
            _ensure_fork_pool()

    def run(self, result=None):
        replayed = _replay_fork_result(self, result)
        if replayed is not None:
            return replayed
        return super().run(result)


    def worker(self, tmp: str, why: str) -> FakeWorker:
        worker = FakeWorker(Path(tmp))

        def scenes(files):
            raise w.LookError(why)

        def gallery_for(sha, avoid=()):
            g = worker.web
            g.install = lambda: False
            g.scene_plan = lambda files=None, entries=None, base=None: scenes(files)
            return g

        worker.gallery_for = gallery_for
        return worker

    @_fork_case("ErrorNoteTests")
    def test_a_pushers_load_error_is_posted_to_the_pusher(self):
        with tempfile.TemporaryDirectory() as tmp:
            worker = self.worker(tmp, "touched.ts exited 1: SyntaxError: 'x' has already been declared")
            receipt = worker.look(request(ui_files=["webviews/src/a.tsx"]))
            self.assertIsNone(receipt["posted_at"])
            self.assertIsNotNone(receipt["error_posted_at"])
            [sent] = list((Path(tmp) / "outbox").iterdir())
            self.assertIn("already been declared", sent.read_text())
            [row] = json.loads(worker.receipts_path.read_text())["receipts"]
            self.assertIsNotNone(row["error_posted_at"])

    @_fork_case("ErrorNoteTests")
    def test_a_long_pusher_error_keeps_the_trailing_stderr_in_the_notice(self):
        with tempfile.TemporaryDirectory() as tmp:
            stderr_tail = "galleryHost.ts:143:26 at hostStylesheets at touchedEntries Bun v1.4.4"
            why = f"touched.ts exited 1: {'module detail ' * 80}{stderr_tail}"
            worker = self.worker(tmp, why)
            receipt = worker.look(request(ui_files=["webviews/src/a.tsx"]))
            [sent] = list((Path(tmp) / "outbox").iterdir())
            notice = sent.read_text()
            self.assertLessEqual(len(receipt["error"]), 500)
            self.assertIn("touched.ts exited 1", notice)
            self.assertIn(stderr_tail, notice)

    @_fork_case("ErrorNoteTests")
    def test_a_workers_own_failure_is_not_posted(self):
        with tempfile.TemporaryDirectory() as tmp:
            worker = self.worker(tmp, "gallery:dev did not answer in 90 s")
            receipt = worker.look(request(ui_files=["webviews/src/a.tsx"]))
            self.assertNotIn("error_posted_at", receipt)
            self.assertFalse((Path(tmp) / "outbox").exists())


class StringsTests(unittest.TestCase):
    """generated/strings.json is gitignored postinstall output: a new catalog on an unchanged lockfile regenerates it."""

    @classmethod
    def setUpClass(cls):
        if cls is StringsTests:
            _ensure_fork_pool()

    def run(self, result=None):
        replayed = _replay_fork_result(self, result)
        if replayed is not None:
            return replayed
        return super().run(result)


    @_fork_case("StringsTests")
    def test_a_changed_catalog_reruns_gen_strings_without_bun_install(self):
        with tempfile.TemporaryDirectory() as tmp:
            tree = Path(tmp) / "tree"
            (tree / "webviews" / "node_modules").mkdir(parents=True)
            (tree / "webviews" / "src" / "a").mkdir(parents=True)
            (tree / "bun.lock").write_text("lock\n")
            (tree / "webviews" / "src" / "a" / "Localizable.xcstrings").write_text("{}\n")
            for argv in (["init", "-q"], ["add", "-A"], ["-c", "user.email=t@t", "-c", "user.name=t", "commit", "-qm", "a"]):
                subprocess.run(["git", "-C", str(tree), *argv], check=True)
            worker = w.Worker(Path(tmp) / "state", None, None, None, host="t")
            worker.bun = lambda: "bun"
            g = w.Gallery(worker, tree, 0, "web")
            calls, real = [], w.run

            def fake_run(argv, *a, **k):
                if argv[0] == "git":
                    return real(argv, *a, **k)
                calls.append(argv[1])
                if argv[1] in ("install", w.STRINGS_GENERATOR):
                    for path in w.GALLERY_GENERATED_ARTIFACTS:
                        output = tree / path
                        output.parent.mkdir(parents=True, exist_ok=True)
                        output.write_text("generated\n")
                if argv[1] in ("install", w.GITHUB_REFS_GENERATOR):
                    output = tree / w.GITHUB_REFS_ARTIFACT
                    output.parent.mkdir(parents=True, exist_ok=True)
                    output.write_text("generated\n")
                return ""

            w.run = fake_run
            try:
                self.assertTrue(g.install())  # first: bun install (its postinstall writes the tables)
                self.assertFalse(g.install())  # nothing changed: nothing runs
                (tree / "webviews" / "src" / "b").mkdir()
                (tree / "webviews" / "src" / "b" / "Localizable.xcstrings").write_text("{}\n")
                subprocess.run(["git", "-C", str(tree), "add", "-A"], check=True)
                subprocess.run(["git", "-C", str(tree), "-c", "user.email=t@t", "-c", "user.name=t", "commit", "-qm", "b"],
                               check=True)
                self.assertFalse(g.install())  # a new catalog, same lockfile: gen-strings only
            finally:
                w.run = real
            self.assertEqual(calls, ["install", w.GITHUB_REFS_GENERATOR, w.GITHUB_REFS_GENERATOR,
                                     w.STRINGS_GENERATOR, w.GITHUB_REFS_GENERATOR])


class RolldownThreadTests(unittest.TestCase):
    """2026-12-13: rolldown's one-thread-per-core in each bundle.mjs and vite filled the unit's 600-task cap on a
    128-core host and every web look failed in touched.ts's hostStylesheets."""

    @classmethod
    def setUpClass(cls):
        if cls is RolldownThreadTests:
            _ensure_fork_pool()

    def run(self, result=None):
        replayed = _replay_fork_result(self, result)
        if replayed is not None:
            return replayed
        return super().run(result)


    def cgroup(self, tmp: Path, caps: dict[str, str]) -> tuple[str, str]:
        root = tmp / "cg"
        unit = "user.slice/user-1000.slice/app.slice/ui-preview-web.service"
        for rel, value in caps.items():
            (root / rel).mkdir(parents=True, exist_ok=True)
            (root / rel / "pids.max").write_text(value + "\n")
        (root / unit).mkdir(parents=True, exist_ok=True)
        proc = tmp / "cgroup"
        proc.write_text(f"0::/{unit}\n")
        return str(proc), str(root)

    @_fork_case("RolldownThreadTests")
    def test_the_cap_is_the_smallest_on_the_path_up(self):
        with tempfile.TemporaryDirectory() as d:
            proc, root = self.cgroup(Path(d), {"user.slice/user-1000.slice": "4000",
                                               "user.slice/user-1000.slice/app.slice/ui-preview-web.service": "600",
                                               "user.slice": "max"})
            self.assertEqual(w.cgroup_pids_max(proc, root), 600)
            proc, root = self.cgroup(Path(d) / "none", {"user.slice": "max"})
            self.assertIsNone(w.cgroup_pids_max(proc, root))
        self.assertIsNone(w.cgroup_pids_max("/nonexistent/cgroup", "/nonexistent"))

    @_fork_case("RolldownThreadTests")
    def test_a_600_task_unit_on_128_cores_keeps_rolldown_well_under_its_cap(self):
        n = w.rolldown_threads(128, 600)
        # eight rolldown processes at once, plus their own JS threads, fit the cap
        self.assertLessEqual(8 * (n + 12), 600)
        self.assertGreaterEqual(n, 2)
        self.assertEqual(w.rolldown_threads(4, 600), 4)  # never more than the cores
        self.assertIsNone(w.rolldown_threads(128, None))  # no cap: rolldown's own default

    @_fork_case("RolldownThreadTests")
    def test_every_command_bounds_rolldown_for_its_children_and_a_set_value_wins(self):
        with mock.patch.dict(os.environ, {}, clear=False):
            for key in w.ROLLDOWN_THREAD_ENV:
                os.environ.pop(key, None)
            with mock.patch.object(w, "cgroup_pids_max", return_value=600), \
                    mock.patch.object(w.os, "cpu_count", return_value=128), \
                    mock.patch.object(w, "command_warm", return_value=0) as warm:
                self.assertEqual(w.main(["warm", "--state", "/nonexistent"]), 0)
            warm.assert_called_once()
            for key in w.ROLLDOWN_THREAD_ENV:
                self.assertEqual(os.environ.get(key), str(w.rolldown_threads(128, 600)))
            os.environ["ROLLDOWN_WORKER_THREADS"] = "3"
            w.bound_rolldown_threads(cpus=128, pids_max=600)
            self.assertEqual(os.environ["ROLLDOWN_WORKER_THREADS"], "3")


_FORK_CLASSES.update({"ProfileTokenAdmissionTests": ProfileTokenAdmissionTests, "PlanTests": PlanTests, "RequestTests": RequestTests, "HeavyHostTests": HeavyHostTests, "LookTests": LookTests, "PrSectionTests": PrSectionTests, "SettledShotCacheTests": SettledShotCacheTests, "WarmBeforeTests": WarmBeforeTests, "SwiftLateTests": SwiftLateTests, "SwiftPeerTests": SwiftPeerTests, "SwiftPullTests": SwiftPullTests, "FollowTests": FollowTests, "WarmBaseTests": WarmBaseTests, "SpeedTests": SpeedTests, "StallTests": StallTests, "ConfigPushTests": ConfigPushTests, "ContentCacheTests": ContentCacheTests, "SameConfigSidesTests": SameConfigSidesTests, "FetchPathTests": FetchPathTests, "ColdSideTests": ColdSideTests, "PublishTests": PublishTests, "SendTests": SendTests, "ErrorNoteTests": ErrorNoteTests, "StringsTests": StringsTests, "RolldownThreadTests": RolldownThreadTests})


if __name__ == "__main__":
    unittest.main()
