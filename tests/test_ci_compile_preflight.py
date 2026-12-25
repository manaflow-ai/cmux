#!/usr/bin/env python3
"""The compile preflight (.github/workflows/cmux-next-compile-preflight.yml, scripts/ci/compile_preflight.py).

Leo, 2026-11-27: "surely we can just have legit build fail preflight checks" / "like the classes of failures before
we can analyze them".

cmux#57269 (a second `layoutGeometry` import in VirtualTranscript.tsx) and cmux#46930 (SetupCard importing
SignInButton from a path that does not exist) landed with every web build skipped by the land tier, and turned
feat-cmux-next's web bundle build and NIGHTLY red. This test keeps the gate that catches them:
  - both changes reach a web bundle, so the preflight builds them; a change that reaches none builds nothing;
  - the build's bundler errors (the exact lines NIGHTLY run 45907763450 printed) become annotations;
  - the gate has no tier rule: pr-router.yml calls it on every head its route job runs for, with no `start` gate
    and no label or tier condition; the callee's job skips on web=false unless a bundle consumer forces it.
    The route skips known non-web paths or uses the exact bundle-input check; unknown inputs fail open.
    never-web-check keeps the ignored paths disjoint from bundle inputs, so a head that reaches a bundle builds. Leo, 2026-11-21: "whatever we need to cut, we cut. whatever we can reuse, we reuse.";
  - the build step runs build-web-bundles.sh, the build NIGHTLY runs.
The build itself (a merged tree with each break, red) is proven on a runner: the PR that added this test.
"""

from __future__ import annotations

import contextlib
import importlib.util
import io
import json
import os
import re
import subprocess
import sys
import unittest
import tempfile
from pathlib import Path
# tests/git_fixture_env.py, loaded by path: `python3 -I` puts no script folder on sys.path.
import importlib.util as _git_fixture_importlib  # noqa: E402
from os import path as _git_fixture_path  # noqa: E402
_git_fixture_spec = _git_fixture_importlib.spec_from_file_location(
    "git_fixture_env", _git_fixture_path.join(_git_fixture_path.dirname(_git_fixture_path.abspath(__file__)), "git_fixture_env.py"))
git_fixture_env = _git_fixture_importlib.module_from_spec(_git_fixture_spec)
_git_fixture_spec.loader.exec_module(git_fixture_env)

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "tests"))
import workflow_jobs  # noqa: E402
SCRIPT = ROOT / "scripts/ci/compile_preflight.py"
CALLEE = ROOT / ".github/workflows/cmux-next-compile-preflight.yml"
ROUTER = ROOT / ".github/workflows/pr-router.yml"
MANIFEST = ROOT / "scripts/ci/pr_router.json"

# Imported by name, never loaded by path: other tests import both, and a second module object of one file is what
# tests/test_script_module_loads.py refuses (a patch of one is not seen through the other).
if str(ROOT / "scripts/ci") not in sys.path:
    sys.path.insert(0, str(ROOT / "scripts/ci"))
import compile_preflight as cp  # noqa: E402
import pr_router as router  # noqa: E402

# NIGHTLY run 45907763450 (feat-cmux-next 0b7f5de6, after cmux#57269), the web bundle build's own lines.
NIGHTLY_57269 = """\
✘ [ERROR] /Users/cmux/actions-runner-glaeda/_work/cmux/cmux/webviews/src/agent-session/acpmux/VirtualTranscript.tsx: Identifier 'layoutGeometry' has already been declared. (51:2)
  This error came from the "onLoad" callback registered here:
error: Build failed with 1 error:
src/agent-session/acpmux/App.tsx:408:53: ERROR: [plugin: react-compiler] /Users/cmux/actions-runner-glaeda/_work/cmux/cmux/webviews/src/agent-session/acpmux/VirtualTranscript.tsx: Identifier 'layoutGeometry' has already been declared. (51:2)
      at failureErrorWithLog (/Users/cmux/actions-runner-glaeda/_work/cmux/cmux/webviews/node_modules/esbuild/lib/main.js:1748:19)
"""
# esbuild's unresolved import, as cmux#46930's SetupCard path gave it.
UNRESOLVED_46930 = """\
✘ [ERROR] Could not resolve "../../components/SignInButton"

    src/pages/setup-card/SetupCard.tsx:12:29:
      12 │ import { SignInButton } from "../../components/SignInButton";
"""


def job_block(text: str, job: str) -> str:
    """The YAML of JOB under `jobs:` in TEXT (its lines up to the next two-space key)."""
    match = re.search(rf"^  {re.escape(job)}:\n(.*?)(?=^  \S|\Z)", text, re.M | re.S)
    if not match:
        raise AssertionError(f"no job {job}")
    return match.group(1)


class WebTouched(unittest.TestCase):
    def setUp(self) -> None:
        if not (ROOT / "webviews").is_dir():
            self.skipTest("webviews/ is not checked out (sparse checkout)")
        self.key = cp.key_module(ROOT)
        self.routed = self.key.routed_inputs(str(ROOT))

    def touched(self, files: list[str]) -> list[str]:
        return cp.web_touched(files, self.routed, self.key.pathspec_matcher)

    def test_57269_and_46930_reach_a_web_bundle(self) -> None:
        self.assertEqual(self.touched(["webviews/src/agent-session/acpmux/VirtualTranscript.tsx"]),
                         ["webviews/src/agent-session/acpmux/VirtualTranscript.tsx"])
        self.assertEqual(self.touched(["webviews/src/pages/setup-card/SetupCard.tsx"]),
                         ["webviews/src/pages/setup-card/SetupCard.tsx"])

    def test_a_build_script_and_the_protocol_ir_reach_it(self) -> None:
        self.assertTrue(self.touched(["scripts/cmux-next/build-web-bundles.sh"]))
        self.assertTrue(self.touched(["cmux-tui/crates/acpmux/spec/acpmux-protocol.json"]))

    def test_a_change_that_reaches_no_bundle_builds_nothing(self) -> None:
        self.assertEqual(self.touched(["docs/ci/notes.md", "cmux-tui/crates/acpmux/src/lib.rs",
                                       "Packages/macOS/CmuxNext/Sources/CmuxNextApp/App.swift"]), [])


class TestOnlyChanges(unittest.TestCase):
    """CMUX-1165: a change to a webviews test or bench file that no built file imports does not start the bundle
    build (14 of 114 heads that ran it, 2026-12-02 02-07Z, changed nothing else a bundle reads). Its tests and the
    type check still route on it: routed_inputs is unchanged."""

    def git(self, cwd, *args):
        return subprocess.run(["git", "-c", "user.name=t", "-c", "user.email=t@t", "-C", str(cwd), *args],
                              check=True, capture_output=True, text=True,
                              env=git_fixture_env.write_env()).stdout.strip()

    def test_highlights_without_feature_tips_do_not_start_preflight(self) -> None:
        from types import SimpleNamespace
        from unittest import mock

        note = "release-notes/next/highlights/chief-daemon-handoff.md"
        source = "webviews/src/App.tsx"
        key = SimpleNamespace(HIGHLIGHT_GLOB="notes", tip_inputs=mock.Mock(return_value=[]),
                              pathspec_matcher=lambda specs: lambda path: path == note)
        with mock.patch.object(cp, "key_module", return_value=key):
            self.assertFalse(cp.router_web(ROOT, [note])[0])
        key.tip_inputs.assert_called_once_with(ROOT, "HEAD^1", "HEAD")
        files = [note, source]
        self.assertEqual(cp.bundle_changes(ROOT, key, files, "base", "head"), [source])
        key.tip_inputs.assert_called_with(ROOT, "base", "head")
        for tips in ([note], None):
            key.tip_inputs.return_value = tips
            self.assertEqual(cp.bundle_changes(ROOT, key, files, "base", "head"), files)
        self.assertEqual(cp.bundle_changes(ROOT, object(), files, "base", "head"), files)

    def test_the_measured_test_only_heads_build_nothing(self) -> None:
        from unittest import mock

        if not (ROOT / "webviews").is_dir():
            self.skipTest("webviews/ is not checked out (sparse checkout)")
        if cp.partial_clone(ROOT):
            # The changed-tests job's checkout filters blobs: router_web answers None there by design.
            self.skipTest("this checkout filters blobs, so the import scan cannot read webviews/ here")
        files = ["webviews/test/new-tab-pick-ignores-started-chats.test.tsx",
                 "webviews/src/agent-session/acpmux/question/askRendererMatrix.test.ts",
                 "webviews/bench/chat-open-ab.sh"]
        self.assertEqual(cp.unshipped(ROOT, cp.key_module(ROOT), files), set(files))
        # Changed-tests CI materializes the whole tree but retains the promisor
        # config from its first checkout. Exercise the import scan with these files.
        with mock.patch.object(cp, "partial_clone", return_value=False):
            web, why = cp.router_web(ROOT, files)
        self.assertIs(web, False, why)
        self.assertIn("3 webviews test or bench file(s)", why)
        # The tests themselves still route the web checks.
        key = cp.key_module(ROOT)
        self.assertTrue(cp.web_touched(files, key.routed_inputs(str(ROOT)), key.pathspec_matcher))

    def test_galleries_dev_server_and_sources_still_build(self) -> None:
        if not (ROOT / "webviews").is_dir():
            self.skipTest("webviews/ is not checked out (sparse checkout)")
        key = cp.key_module(ROOT)
        for path in ("webviews/src/agent-session/acpmux/composer.gallery.ts", "webviews/dev-server/plugins.ts",
                     "webviews/src/agent-session/acpmux/VirtualTranscript.tsx", "webviews/package.json"):
            self.assertEqual(cp.unshipped(ROOT, key, [path]), set(), path)
        self.assertIs(cp.router_web(ROOT, ["webviews/test/x.test.ts", "webviews/src/App.tsx"])[0], True)

    def test_a_test_file_a_built_source_imports_is_an_input(self) -> None:
        key = cp.key_module(ROOT)
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            files = {
                "webviews/src/a.ts": 'import { x } from "../test/support/shared";\n',
                "webviews/src/b.ts": 'const all = import.meta.glob("../test/fixtures/*.json");\n',
                "webviews/test/support/shared.ts": "export const x = 1;\n",
                "webviews/test/fixtures/one.json": "{}\n",
                "webviews/test/support/only-tests.ts": "export const y = 2;\n",
                "webviews/test/a.test.ts": 'import { y } from "./support/only-tests";\n',
            }
            for rel, text in files.items():
                (root / rel).parent.mkdir(parents=True, exist_ok=True)
                (root / rel).write_text(text)
            git_fixture_env.init_repo(root)
            self.git(root, "add", "-A")
            self.assertTrue(cp.imported_by_build(root, key, "webviews/test/support/shared.ts"))
            self.assertTrue(cp.imported_by_build(root, key, "webviews/test/fixtures/one.json"))
            self.assertFalse(cp.imported_by_build(root, key, "webviews/test/support/only-tests.ts"))
            self.assertEqual(cp.unshipped(root, key, sorted(files)),
                             {"webviews/test/support/only-tests.ts", "webviews/test/a.test.ts"})


class WebTouchedCommand(unittest.TestCase):
    def test_prints_one_output_line(self) -> None:
        if not (ROOT / "webviews").is_dir():
            self.skipTest("webviews/ is not checked out (sparse checkout)")
        out = subprocess.run([sys.executable, "-I", str(SCRIPT), "web-touched", str(ROOT), "HEAD", "HEAD"],
                             capture_output=True, text=True, check=True, stdin=subprocess.DEVNULL)
        self.assertEqual(out.stdout, "web=false\n")


class BuildErrors(unittest.TestCase):
    def test_the_57269_duplicate_import_is_named(self) -> None:
        lines = cp.error_lines(NIGHTLY_57269)
        self.assertTrue(lines)
        self.assertTrue(all("layoutGeometry" in line or line.startswith("error:") for line in lines), lines)
        self.assertIn("Identifier 'layoutGeometry' has already been declared", lines[0])

    def test_the_46930_unresolved_path_is_named(self) -> None:
        lines = cp.error_lines(UNRESOLVED_46930)
        self.assertEqual(lines, ['✘ [ERROR] Could not resolve "../../components/SignInButton"'])

    def test_a_failed_build_exits_red_with_annotations(self) -> None:
        fake = ROOT / "scripts/cmux-next/build-web-bundles.sh"
        self.assertTrue(fake.is_file(), "the preflight builds with build-web-bundles.sh")
        import tempfile
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "scripts/cmux-next").mkdir(parents=True)
            (root / "scripts/cmux-next/build-web-bundles.sh").write_text(
                "#!/bin/bash\ncat <<'EOF'\n" + NIGHTLY_57269 + "EOF\nexit 1\n")
            out = subprocess.run([sys.executable, "-I", str(SCRIPT), "web-build", str(root), str(root / "out")],
                                 capture_output=True, text=True, stdin=subprocess.DEVNULL)
        self.assertEqual(out.returncode, 1, out.stdout)
        self.assertIn("::error title=web bundle build::✘ [ERROR]", out.stdout)
        self.assertIn("NIGHTLY red", out.stdout)
        receipt = json.loads(next(line.removeprefix("CMUX_WEB_BUILD ") for line in out.stdout.splitlines()
                                  if line.startswith("CMUX_WEB_BUILD ")))
        self.assertEqual((receipt["builds"], receipt["exit_code"]), (1, 1))
        self.assertGreaterEqual(receipt["cpu_seconds"], 0)
        self.assertGreaterEqual(receipt["wall_seconds"], 0)
        self.assertIsNone(receipt["source_sha"])

    def test_receipt_binds_the_built_tree_instead_of_the_event_tree(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "scripts/cmux-next").mkdir(parents=True)
            (root / "scripts/cmux-next/build-web-bundles.sh").write_text("#!/bin/bash\nexit 0\n")
            git_fixture_env.init_repo(root)
            git_env = git_fixture_env.fixture_env()
            subprocess.run(["git", "-C", str(root), "-c", "user.name=Test", "-c", "user.email=test@example.com",
                            "commit", "--allow-empty", "-qm", "source tree"], env=git_env, check=True)
            source_sha = subprocess.check_output(["git", "-C", str(root), "rev-parse", "HEAD"],
                                                 env=git_env, text=True).strip()
            out = subprocess.run([sys.executable, "-I", str(SCRIPT), "web-build", str(root), str(root / "out")],
                                 capture_output=True, text=True, check=True,
                                 env={**git_env, "GITHUB_SHA": "different-event-tree", "CMUX_WEB_SOURCE_KEY": "bundle-key"}, stdin=subprocess.DEVNULL)
        receipt = json.loads(next(line.removeprefix("CMUX_WEB_BUILD ") for line in out.stdout.splitlines()
                                  if line.startswith("CMUX_WEB_BUILD ")))
        self.assertEqual(receipt["source_sha"], source_sha)
        self.assertEqual(receipt["event_sha"], "different-event-tree")
        self.assertEqual(receipt["source_key"], "bundle-key")


class FetchDeadline(unittest.TestCase):
    def test_a_stalled_fetch_aborts_with_its_cause(self) -> None:
        from unittest import mock
        attempts = []

        def fake_run(cmd, **kwargs):
            timeout = kwargs["timeout"]
            attempts.append(timeout)
            self.assertIn("http.lowSpeedTime=60", cmd)
            raise subprocess.TimeoutExpired(cmd, timeout)

        stderr = io.StringIO()
        with mock.patch.object(cp, "run_bounded", fake_run), contextlib.redirect_stderr(stderr):
            with self.assertRaises(SystemExit) as raised:
                cp.git_run(Path("."), "fetch", "origin", "main")
        self.assertEqual(attempts, [cp.FETCH_DEADLINE_S, 2 * cp.FETCH_DEADLINE_S])
        self.assertEqual(raised.exception.code, 1)
        self.assertIn(
            f"::error::git fetch ran past {attempts[0]} s and then {attempts[1]} s: fetch origin main",
            stderr.getvalue(),
        )

    def test_other_git_commands_have_no_deadline(self) -> None:
        from unittest import mock
        seen = {}

        def fake_run(cmd, **kwargs):
            seen["timeout"] = kwargs.get("timeout")
            return subprocess.CompletedProcess(cmd, 0, "", "")

        with mock.patch.object(cp.subprocess, "run", fake_run):
            cp.git_run(Path("."), "rev-parse", "HEAD")
        self.assertIsNone(seen["timeout"])


class LiveBase(unittest.TestCase):
    """cmux#51044: the preflight built GitHub's stale merge commit and passed; the base had moved."""

    def git(self, cwd, *args):
        return subprocess.run(["git", "-c", "user.name=t", "-c", "user.email=t@t", "-C", str(cwd), *args],
                              check=True, capture_output=True, text=True,
                              env=git_fixture_env.fixture_env()).stdout.strip()

    def test_a_stale_merge_commit_is_rebuilt_on_the_live_tip(self) -> None:
        import tempfile
        with tempfile.TemporaryDirectory() as tmp:
            origin = Path(tmp) / "origin"
            git_fixture_env.init_repo(origin, "-b", "main")
            (origin / "a.tsx").write_text("import {\n  x,\n} from './m';\n")
            self.git(origin, "add", ".")
            self.git(origin, "commit", "-qm", "base")
            self.git(origin, "checkout", "-qb", "head")
            (origin / "a.tsx").write_text("import {\n  x,\n  layoutGeometry,\n} from './m';\n")
            self.git(origin, "commit", "-qam", "pr adds the import")
            head = self.git(origin, "rev-parse", "HEAD")
            self.git(origin, "update-ref", "refs/pull/7/head", head)
            self.git(origin, "checkout", "-q", "main")
            self.git(origin, "checkout", "-q", "-B", "stale", "main")
            self.git(origin, "merge", "--no-ff", "-qm", "stale merge", head)
            stale = self.git(origin, "rev-parse", "HEAD")
            self.git(origin, "checkout", "-q", "main")
            (origin / "b.txt").write_text("base moved\n")
            self.git(origin, "add", ".")
            self.git(origin, "commit", "-qm", "base moves")
            tip = self.git(origin, "rev-parse", "HEAD")
            work = Path(tmp) / "work"
            git_fixture_env.clone_repo(f"file://{origin}", work, "--no-local", "--depth=2", "--branch", "stale")
            self.assertEqual(self.git(work, "rev-parse", "HEAD"), stale)
            out = subprocess.run([sys.executable, "-I", str(SCRIPT), "merge-live-base", str(work), "main", "7"],
                                 capture_output=True, text=True, stdin=subprocess.DEVNULL)
            self.assertEqual(out.returncode, 0, out.stdout + out.stderr)
            self.assertEqual(self.git(work, "rev-parse", "HEAD^1"), tip)
            self.assertEqual(self.git(work, "rev-parse", "HEAD^2"), head)
            self.assertTrue((work / "b.txt").exists())
            again = subprocess.run([sys.executable, "-I", str(SCRIPT), "merge-live-base", str(work), "main", "7"],
                                   capture_output=True, text=True, stdin=subprocess.DEVNULL)
            self.assertEqual(again.returncode, 0)
            self.assertIn("live tip", again.stderr)

    def test_the_callee_merges_onto_the_live_base_then_fails_fast(self) -> None:
        block = job_block(CALLEE.read_text(), "web")
        merge = block.index("merge-live-base")
        self.assertIn('preflight="$RUNNER_TEMP/ci-infra-overlay/compile_preflight.py"', block)
        self.assertIn('python3 -I "$preflight" merge-live-base', block)
        # The check that reads the merged root (source_ref == '') runs after the merge; the early one runs only when
        # the bundle source is the checkout's own GitHub merge commit, whose answer the merge does not change.
        touched = block.index('compile_preflight.py web-touched "$WEB_SOURCE_ROOT"')
        self.assertIn("inputs.source_ref != '' && inputs.source_ref == github.sha", block)
        dup = block.index("tests/test_webviews_no_duplicate_import_names.py")
        install = block.index("name: Setup Bun")
        self.assertLess(merge, touched)
        self.assertLess(dup, install, "the parse check runs before any install")
        self.assertLess(block.index("name: Fast fail"), block.index("name: Source key"))

    def test_every_module_is_parsed_for_a_twice_bound_name_before_the_build(self) -> None:
        block = job_block(CALLEE.read_text(), "web")
        parse = block.index("node scripts/check-duplicate-bindings.mjs")
        self.assertLess(block.index("name: Setup Node"), parse)
        self.assertLess(block.index("name: Restore the webviews Bun package cache"), parse)
        self.assertLess(parse, block.index("compile_preflight.py web-build"), "the parse fails before the build")


class NeverSkipped(unittest.TestCase):
    def test_router_calls_it_on_every_tier(self) -> None:
        block = job_block(ROUTER.read_text(), "compile-preflight")
        self.assertIn("uses: ./.github/workflows/cmux-next-compile-preflight.yml", block)
        condition = re.search(r"^    if: (.*)$", block, re.M).group(1)
        self.assertEqual(condition, "${{ !cancelled() && needs.route.result == 'success' }}")
        for tier_word in ("start", "ready-to-land", "full-ci", "CI_LAND", "draft", "fast-gates"):
            self.assertNotIn(tier_word, condition)

    def test_router_affects_cover_the_resolved_bundle_inputs(self) -> None:
        config = json.loads(MANIFEST.read_text())["callees"]["cmux-next-compile-preflight.yml"]
        affects = config["affects"]
        self.assertIn("webviews/**", affects)
        self.assertIn("scripts/cmux-next/*web*", affects)
        self.assertIn("cmux-tui/crates/acpmux/spec/acpmux-protocol.json", affects)

        # The conservative superset must admit every input the full checkout's key currently resolves.
        key = cp.key_module(ROOT)
        # The key reports its directory root and `:(glob)` pathspecs as metadata; changed files are
        # descendants, so validate the concrete paths and exercise representative glob matches below.
        missing = [path for path in key.routed_inputs(str(ROOT))
                   if path != "webviews" and not path.startswith(":(glob)")
                   and not router.filters.admits("paths", affects, path)]
        self.assertEqual(missing, [], f"manifest under-routes web-bundle inputs: {missing}")

    def test_router_filter_keeps_docs_and_unrelated_tooling_out(self) -> None:
        config = json.loads(MANIFEST.read_text())["callees"]["cmux-next-compile-preflight.yml"]
        def admits(path: str) -> bool:
            return router.filters.admits("paths", config["affects"], path)
        self.assertTrue(admits("webviews/src/pages/setup-card/SetupCard.tsx"))
        self.assertTrue(admits("scripts/cmux-next/build-web-bundles.sh"))
        self.assertTrue(admits("cmux-tui/crates/acpmux/spec/acpmux-protocol.json"))
        self.assertTrue(admits("release-notes/next/highlights/example.md"))
        self.assertTrue(admits("examples/looks/quiet/cmux-setup.json"))
        self.assertFalse(admits("docs/ci/notes.md"))
        self.assertFalse(admits("cmux-tui/crates/acpmux/src/lib.rs"))
        self.assertFalse(admits("tools/format/check.py"))
        # Packages/macOS/** and scripts/cmux-next/** routed every Swift and cmux-next script head: 76 of 121 routed
        # merges in the 400 to 2026-11-27 20Z reached no web input. Their web inputs still route.
        self.assertTrue(admits("Packages/macOS/CmuxNext/Sources/CmuxNextApp/Resources/Localizable.xcstrings"))
        self.assertTrue(admits("Packages/macOS/CmuxNext/Sources/CmuxNextSettings/Localizable.xcstrings.d/a.key.json"))
        self.assertTrue(admits("Packages/macOS/CmuxNext/Sources/CmuxNextPages/PageDescriptor.swift"))
        self.assertTrue(admits("Resources/markdown-viewer/viewer-navigation.js"))
        self.assertTrue(admits("scripts/cmux-next/build-agent-pane-web.sh"))
        self.assertTrue(admits("scripts/cmux-next/web-bundle-key.py"))
        self.assertFalse(admits("Packages/macOS/CmuxNext/Sources/CmuxNextApp/App.swift"))
        self.assertFalse(admits("scripts/cmux-next/sync-app-runtime.sh"))
        self.assertFalse(admits("Resources/Info.plist"))

    def test_never_web_check_fails_an_input_affects_does_not_route(self) -> None:
        # The fail-closed half of the narrow list: a webviews source importing a file outside `affects` fails the
        # head that adds the import. Before, the check read only `paths-ignore`, absent since #61854, and passed all.
        config = json.loads(MANIFEST.read_text())["callees"]["cmux-next-compile-preflight.yml"]
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "scripts/ci").mkdir(parents=True)
            (root / "scripts/ci/workflow_paths_cover_inputs.py").write_text(
                (ROOT / "scripts/ci/workflow_paths_cover_inputs.py").read_text())
            narrow = dict(config, affects=[p for p in config["affects"] if p != "examples/**"])
            (root / "scripts/ci/pr_router.json").write_text(json.dumps({"callees": {
                "cmux-next-compile-preflight.yml": narrow}}))
            ignored = cp.router_ignores(root)
            self.assertTrue(ignored("examples/gallery/gallery.json"))
            self.assertFalse(ignored("webviews/src/pages/setup-card/SetupCard.tsx"))
            (root / "scripts/ci/pr_router.json").write_text(json.dumps({"callees": {
                "cmux-next-compile-preflight.yml": config}}))
            self.assertFalse(cp.router_ignores(root)("examples/gallery/gallery.json"))

    def test_route_skips_unaffected_files_and_fail_opens_unknown_diffs(self) -> None:
        event = {"action": "synchronize", "pull_request": {"draft": False, "head": {}, "base": {}, "labels": []}}
        callees = router.load_manifest()
        docs_start, _ = router.route(event, callees, ["docs/ci/notes.md"], decided=("full", "test"))
        web_start, _ = router.route(event, callees, ["webviews/src/pages/setup-card/SetupCard.tsx"], decided=("full", "test"))
        unknown_start, _ = router.route(event, callees, None, decided=("full", "test"))
        name = "cmux-next-compile-preflight.yml"
        self.assertNotIn(name, docs_start)
        self.assertIn(name, web_start)
        self.assertIn(name, unknown_start)

    def test_the_callee_job_skips_only_on_the_routes_no_web_verdict_and_builds_as_nightly(self) -> None:
        text = CALLEE.read_text()
        block = job_block(text, "web")
        conditions = re.findall(r"^    if: (.*)$", block, re.M)
        self.assertEqual(conditions, ["${{ inputs.web != 'false' || inputs.force_web }}"], "web=false skips unless a bundle consumer forces it")
        import yaml
        jobs = yaml.safe_load(text)["jobs"]
        if "ci-infra-overlay" in jobs:
            overlay = job_block(text, "ci-infra-overlay")
            self.assertEqual(re.findall(r"^    if: (.*)$", overlay, re.M), conditions,
                             "the overlay takes a runner only when its web consumer does")
            self.assertIn("needs: ci-infra-overlay", block)
        else:
            self.assertTrue(any(step.get("uses") == "./.github/actions/ci-infra-lay"
                                and step["with"].get("what", "scripts") == "scripts"
                                and step["with"].get("path") == "scripts/ci"
                                for step in jobs["web"]["steps"]))
        self.assertIn('compile_preflight.py never-web-check "$WEB_SOURCE_ROOT"', block)
        router = job_block(ROUTER.read_text(), "compile-preflight")
        self.assertIn("web: ${{ needs.route.outputs.preflight_web || 'true' }}", router)
        self.assertIn("preflight_web: ${{ steps.route.outputs.preflight_web }}", job_block(ROUTER.read_text(), "route"))
        self.assertIn("name: web bundle build", block)
        self.assertIn("compile_preflight.py web-build", block)
        self.assertIn('compile_preflight.py web-touched "$WEB_SOURCE_ROOT" HEAD^1 HEAD', block)
        self.assertIn("fetch-depth: 2", block)

    def test_a_warm_runner_skips_unpacking_the_bun_cache_archive(self) -> None:
        # A pool runner keeps its own Bun cache across jobs; the restore unpacked the 1.1 GB archive over it anyway,
        # a 30 s median of a 205 s build job (11-27 05:30-11:36Z). The check runs first, and the restore only when the
        # runner's cache is empty; CI_BUN_CACHE_RESTORE_WARM=1 restores everywhere again (fast gates' same rule).
        block = job_block(CALLEE.read_text(), "web")
        warm_at = block.index("name: Is this runner's own Bun package cache warm")
        restore_at = block.index("name: Restore the webviews Bun package cache")
        build_at = block.index("name: Build the web bundles")
        self.assertLess(warm_at, restore_at)
        self.assertLess(restore_at, build_at)
        self.assertIn("id: bun-warm", block[warm_at:restore_at])
        self.assertIn("vars.CI_BUN_CACHE_RESTORE_WARM", block[warm_at:restore_at])
        self.assertIn("steps.bun-warm.outputs.warm != 'true'", block[restore_at:build_at])
        # The build itself never depends on the warm check: a warm runner still builds.
        build_if = re.search(r"name: Build the web bundles.*\n\s+if: (.*)", block).group(1)
        self.assertNotIn("bun-warm", build_if)


class NeverWebCheck(unittest.TestCase):
    """compile_preflight.py never-web-check: no web bundle input is a path the router's paths-ignore skips."""

    def test_the_checkout_passes(self) -> None:
        if not (ROOT / "webviews").is_dir():
            self.skipTest("webviews/ is not checked out (sparse checkout)")
        run = subprocess.run([sys.executable, "-I", str(SCRIPT), "never-web-check", str(ROOT)],
                             capture_output=True, text=True, stdin=subprocess.DEVNULL)
        self.assertEqual(run.returncode, 0, run.stdout + run.stderr)

    def test_an_ignored_web_input_is_named(self) -> None:
        ignored = cp.router_ignores(ROOT)
        self.assertTrue(ignored("cmuxd/src/main.rs"))
        problems = cp.never_web_problems(ROOT, ["scripts/ci/compile_preflight.py", "webviews"],
                                         lambda path: path.endswith((".py", ".rs")))
        self.assertIn("scripts/ci/compile_preflight.py", problems)
        self.assertIn("webviews/probe.rs", problems)


class PreflightWeb(unittest.TestCase):
    """pr_router.preflight_web: the route's verdict the callee's `web` input carries."""

    @classmethod
    def setUpClass(cls) -> None:
        sys.path.insert(0, str(ROOT / "scripts/ci"))
        import pr_router

        cls.router = pr_router
        cls.callees = pr_router.load_manifest()

    def web(self, files: list[str] | None, labels: tuple[str, ...] = ()) -> bool:
        event = {"pull_request": {"labels": [{"name": name} for name in labels]}}
        return self.router.preflight_web(event, self.callees, files,
                                         exact=lambda root, paths: (None, "unreadable fixture"))[0]

    def test_a_rust_swift_python_or_docs_only_change_skips(self) -> None:
        self.assertFalse(self.web(["cmuxd/src/main.rs", "Cargo.lock", "cmuxd/Cargo.toml"]))
        self.assertFalse(self.web(["Packages/macOS/CmuxNext/Sources/CmuxNextApp/App.swift", "scripts/foo.py"]))
        self.assertFalse(self.web(["docs/handbook/x.md", ".github/workflows/rust-tests.yml"]))

    def test_native_compile_scripts_alone_need_no_web_checkout(self) -> None:
        # Both partial-clone routes for cmux#86647 started a job that found zero web inputs.
        files = ["scripts/cmux-next/check-cmux-scheme-compile.sh",
                 "scripts/cmux-next/check-release-compile.sh",
                 "scripts/cmux-next/lib/build-scratch.sh",
                 "scripts/cmux-next/tests/release-compile-fleet-cas.test.sh"]
        self.assertFalse(self.web(files))
        self.assertTrue(self.web(files, ("full-ci",)))
        for path in ("scripts/cmux-next/build-web-bundles.sh", "webviews/src/App.tsx",
                     "scripts/cmux-next/lib/new-helper.sh", "schemas/x.json"):
            self.assertTrue(self.web([*files, path]), path)

    def test_measure_scripts_skip_only_when_the_other_paths_are_non_web(self) -> None:
        files = ["scripts/measure/launch-matrix.sh", ".github/workflows/changed-tests.yml"]
        self.assertFalse(self.web(files))
        self.assertTrue(self.web(files, ("full-ci",)))
        for path in ("scripts/measure/input.json", "scripts/cmux-next/build-web-bundles.sh",
                     "webviews/src/App.tsx", ".github/workflows/pr-router.yml"):
            self.assertTrue(self.web([*files, path]), path)

    def test_a_possible_bundle_input_builds_when_exact_inputs_are_unreadable(self) -> None:
        for path in ("webviews/src/App.tsx", "webviews/README.md", "webviews/scripts/x.py",
                     "Packages/macOS/CmuxNext/Sources/CmuxNextPages/PageDescriptor.swift",
                     "scripts/cmux-next/web-bundle-key.py", ".github/workflows/pr-router.yml",
                     ".github/workflows/cmux-next-compile-preflight.yml", "schemas/x.json", "README.md"):
            self.assertTrue(self.web(["cmuxd/src/main.rs", path]), path)

    def test_tier_none_and_carried_heads_keep_web_coverage(self) -> None:
        event = {"action": "synchronize", "pull_request": {
            "draft": False, "head": {}, "base": {}, "labels": []}}
        name = "cmux-next-compile-preflight.yml"
        for decided, carried in ((("none", "test"), None), (("full", "test"), {name})):
            for files in (None, ["webviews/src/App.tsx"]):
                with self.subTest(decided=decided, files=files):
                    start, _ = self.router.route(event, self.callees, files,
                                                 decided=decided, carried=carried)
                    self.assertNotIn(name, start)
                    self.assertTrue(self.router.preflight_web(event, self.callees, files, start=start)[0])
        condition = re.search(r"^    if: (.*)$", job_block(ROUTER.read_text(), "compile-preflight"), re.M).group(1)
        self.assertEqual(condition, "${{ !cancelled() && needs.route.result == 'success' }}")

    def test_full_ci_unknown_or_empty_files_build(self) -> None:
        self.assertTrue(self.web(["cmuxd/src/main.rs"], labels=("full-ci",)))
        self.assertTrue(self.web(None))
        self.assertTrue(self.web([]))


class SharedWebArtifact(unittest.TestCase):
    def test_live_base_reset_runs_before_the_root_overlay_is_laid(self) -> None:
        import yaml
        steps = yaml.safe_load(CALLEE.read_text())["jobs"]["web"]["steps"]
        stage_at, stage = next((i, step) for i, step in enumerate(steps)
                               if step.get("name") == "Stage the ci-stable overlay outside the checkout for the live-base reset")
        merge_at, merge = next((i, step) for i, step in enumerate(steps)
                               if step.get("name") == "Merge the head onto the live base")
        lay_at, lay = next((i, step) for i, step in enumerate(steps)
                           if step.get("name") == "Lay ci-stable scripts/ci (RFD 0284)"
                           and (step.get("with") or {}).get("path") == "scripts/ci")
        self.assertLess(stage_at, merge_at)
        self.assertLess(merge_at, lay_at)
        self.assertEqual((stage.get("with") or {}).get("path"), "${{ runner.temp }}/ci-infra-overlay")
        self.assertIn("$RUNNER_TEMP/ci-infra-overlay/compile_preflight.py", merge["run"])
        self.assertIn("steps.touched-early.outputs.web != 'false'", lay["if"])

    def test_an_older_source_tree_keeps_current_transport_helpers(self) -> None:
        import yaml
        document = yaml.safe_load(CALLEE.read_text())
        steps = document["jobs"]["web"]["steps"]
        checkouts = [step for step in steps if step.get("uses", "").startswith("actions/checkout@")]
        self.assertEqual(len(checkouts), 2)
        self.assertNotIn("ref", checkouts[0]["with"])
        self.assertEqual(checkouts[1]["with"]["path"], "web-source")
        self.assertEqual(checkouts[1]["with"]["ref"], "${{ inputs.source_ref }}")
        self.assertIn("inputs.source_ref != github.sha", checkouts[1]["if"])
        worktree = next(step for step in steps if step.get("name", "").startswith("The requested bundle source is the root checkout"))
        self.assertIn("inputs.source_ref == github.sha", worktree["if"])
        # With publish false nothing reads the consumer tree: no worktree, the root (live base) is the one source.
        self.assertIn("inputs.publish", worktree["if"])
        source_root = workflow_jobs.effective_env(document, document["jobs"]["web"])["WEB_SOURCE_ROOT"]
        self.assertIn("(inputs.publish || inputs.source_ref != github.sha)", source_root)
        self.assertIn('git worktree add --force --detach web-source "$SOURCE_REF"', worktree["run"])
        names = [step.get("name") for step in steps]
        self.assertLess(names.index(worktree["name"]), names.index("Merge the head onto the live base"))
        build = next(step for step in steps if step.get("name") == "Build the web bundles (the build NIGHTLY runs)")
        self.assertIn('scripts/ci/compile_preflight.py web-build "$WEB_SOURCE_ROOT"', build["run"])

    def test_fixed_tree_artifact_and_live_base_validate_distinct_sources(self) -> None:
        import yaml
        jobs = yaml.safe_load(ROUTER.read_text())["jobs"]
        self.assertEqual(jobs["compile-preflight"]["with"]["source_ref"], "${{ github.sha }}")
        self.assertTrue(jobs["compile-preflight"]["with"]["validate_live_base"])
        workflow = yaml.safe_load(CALLEE.read_text())
        steps = workflow["jobs"]["web"]["steps"]
        routing = next(step for step in steps if step.get("name") == "No web bundle input is a path the router skips")
        self.assertIn('never-web-check "$WEB_SOURCE_ROOT"', routing["run"])
        merge = next(step for step in steps if step.get("name") == "Merge the head onto the live base")
        self.assertIn("inputs.source_ref == '' || inputs.validate_live_base", merge["if"])
        # A head the early check found reaches no web bundle skips the live-base fetch and merge: nothing reads it.
        self.assertIn("steps.touched-early.outputs.web != 'false'", merge["if"])
        react = yaml.safe_load((ROOT / ".github/workflows/ci-web.yml").read_text())["jobs"]
        self.assertEqual(react["react-apps-head-bundles"]["with"]["source_ref"], "${{ inputs.sha || github.sha }}")
        compare = next(step for step in steps if step.get("id") == "live-web-key")
        need = next(step for step in steps if step.get("id") == "live-web")
        build = next(step for step in steps if step.get("name") == "Validate the different live-base web sources")
        self.assertEqual(build["if"], "steps.live-web.outputs.build == 'true'")
        self.assertEqual(need["if"], "steps.live-web-key.outputs.differs == 'true'")
        # Execute the workflow's comparison, the reuse decision and the build command against a stand-in
        # bundler. A stale merge with distinct source inputs must build unless those exact sources already
        # built green (a cache entry under their key); an identical tree must not build twice.
        for key, hit, expected in (("consumer-key", "", 0), ("live-base-key", "", 1),
                                   ("live-base-key", "false", 1), ("live-base-key", "true", 0)):
            with self.subTest(key=key, hit=hit), tempfile.TemporaryDirectory() as tmp:
                root = Path(tmp)
                scripts = root / "scripts/cmux-next"
                scripts.mkdir(parents=True)
                (scripts / "web-bundle-key.py").write_text("print(" + repr(key) + ")")
                (scripts / "build-web-bundles.sh").write_text("#!/bin/bash\necho build >> builds\n")
                env = dict(os.environ, CONSUMER_KEY="consumer-key", GITHUB_OUTPUT=str(root / "key-out"),
                           GITHUB_STEP_SUMMARY=str(root / "summary"), RUNNER_TEMP=tmp, CMUX_WEB_SOURCE_KEY=key)
                subprocess.run(["bash", "-e", "-c", compare["run"]], cwd=root, env=env, check=True, stdin=subprocess.DEVNULL)
                outputs = dict(line.split("=", 1) for line in (root / "key-out").read_text().splitlines())
                self.assertEqual(outputs["key"], key)
                if outputs.get("differs") == "true":
                    env.update(KEY=outputs["key"], HIT=hit, GITHUB_OUTPUT=str(root / "out"))
                    subprocess.run(["bash", "-e", "-c", need["run"]], cwd=root, env=env, check=True, stdin=subprocess.DEVNULL)
                if (root / "out").exists() and "build=true" in (root / "out").read_text().splitlines():
                    command = build["run"].replace("scripts/ci/compile_preflight.py", str(SCRIPT))
                    subprocess.run(["bash", "-e", "-c", command], cwd=root, env=env, check=True,
                                   capture_output=True, text=True, stdin=subprocess.DEVNULL)
                builds = (root / "builds").read_text().splitlines() if (root / "builds").exists() else []
                self.assertEqual(len(builds), expected)
        for name in ("Setup Bun", "Setup Node"):
            step = next(step for step in steps if step.get("name") == name)
            self.assertIn("steps.live-web.outputs.build == 'true'", step["if"])

    def test_live_base_validation_is_keyed_and_its_build_is_the_one_save(self) -> None:
        import yaml
        steps = yaml.safe_load(CALLEE.read_text())["jobs"]["web"]["steps"]
        names = [step.get("name") for step in steps]
        consumer_lookup = next(step for step in steps if step.get("id") == "web-bundle-cache")
        lookup = next(step for step in steps if step.get("id") == "live-web-cache")
        # Lookup only: the consumer tree's bytes in web-bundles-out must not be overwritten.
        self.assertIs(lookup["with"]["lookup-only"], True)
        self.assertEqual(lookup["if"], "steps.live-web-key.outputs.differs == 'true'")
        self.assertEqual(lookup["with"]["key"], "cmux-next-web-bundles-v1-${{ steps.live-web-key.outputs.key }}")
        # The GitHub cache's version hashes the path string: lookups and the save must share it.
        self.assertEqual(lookup["with"]["path"], consumer_lookup["with"]["path"])
        all_saves = [step for step in steps if step.get("uses", "").startswith("actions/cache/save@")]
        bundle_saves = [s for s in all_saves if not str((s.get("with") or {}).get("path", "")).startswith(".same-tree/")]
        receipt_saves = [s for s in all_saves if str((s.get("with") or {}).get("path", "")).startswith(".same-tree/")]
        self.assertEqual(len(bundle_saves), 1, "one per-ref bundle save, as before (tests/ci_per_ref_cache_saves_baseline.txt)")
        self.assertLessEqual(len(receipt_saves), 1, "at most one tiny .same-tree receipt save for PR deduplication")
        save = bundle_saves[0]
        self.assertEqual(save["with"]["path"], consumer_lookup["with"]["path"])
        self.assertEqual(save["with"]["key"], "cmux-next-web-bundles-v1-${{ steps.live-web.outputs.build == 'true' "
                         "&& steps.live-web.outputs.key || steps.web-bundle-key.outputs.key }}")
        self.assertIn("steps.live-web.outputs.build == 'true'", save["if"])
        swap_in = names.index("Put the live-base web bundles where the cache save reads")
        swap_out = names.index("Put the consumer tree's web bundles back")
        validate = names.index("Validate the different live-base web sources")
        self.assertLess(validate, swap_in)
        self.assertEqual(names.index(save["name"]), swap_in + 1)
        self.assertEqual(swap_out, swap_in + 2)
        # Every consumer of web-bundles-out runs after the consumer bytes are back.
        for consumer in ("Bind the artifact to its source key and output bytes", "Publish this run's web bundles to R2",
                         "Publish this run's web bundles without a fleet identity"):
            self.assertGreater(names.index(consumer), swap_out)
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "web-bundles-out").mkdir()
            (root / "web-bundles-out" / "consumer.js").write_text("consumer")
            (root / "live-web-bundles-out").mkdir()
            (root / "live-web-bundles-out" / "live.js").write_text("live")
            env = dict(os.environ, RUNNER_TEMP=tmp)
            subprocess.run(["bash", "-e", "-c", steps[swap_in]["run"]], env=env, check=True, stdin=subprocess.DEVNULL)
            self.assertEqual([p.name for p in (root / "web-bundles-out").iterdir()], ["live.js"])
            subprocess.run(["bash", "-e", "-c", steps[swap_out]["run"]], env=env, check=True, stdin=subprocess.DEVNULL)
            self.assertEqual([p.name for p in (root / "web-bundles-out").iterdir()], ["consumer.js"])
            self.assertEqual([p.name for p in (root / "live-web-bundles-out").iterdir()], ["live.js"])
            self.assertFalse((root / "consumer-web-bundles-out").exists())

    def test_manifest_accepts_copy_and_rejects_wrong_key_changed_missing_or_extra_bytes(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "bundle.js").write_text("built output")
            cp.cmd_artifact("write", root, "source-and-toolchain-key")
            cp.cmd_artifact("verify", root, "source-and-toolchain-key")
            with self.assertRaises(ValueError):
                cp.cmd_artifact("verify", root, "another-source-key")
            (root / "bundle.js").write_text("changed output")
            with self.assertRaises(ValueError):
                cp.cmd_artifact("verify", root, "source-and-toolchain-key")
            (root / "bundle.js").write_text("built output")
            (root / "extra.js").write_text("unexpected")
            with self.assertRaises(ValueError):
                cp.cmd_artifact("verify", root, "source-and-toolchain-key")
            (root / "extra.js").unlink()
            (root / "bundle.js").unlink()
            with self.assertRaises(ValueError):
                cp.cmd_artifact("verify", root, "source-and-toolchain-key")

    def test_browser_install_replaces_a_second_build_and_keeps_no_producer_fallback(self) -> None:
        # Execute the actual fleet build function with lightweight bundler/source-check stand-ins. This
        # measures invocations, not production CPU savings: the five real PR receipts measure those.
        source = (ROOT / "scripts/ci/react-apps-check-fleet.sh").read_text()
        body = re.search(r"^build\(\) \{\n.*?^\}", source, re.M | re.S).group(0)
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "scripts/cmux-next").mkdir(parents=True)
            (root / "webviews").mkdir()
            checker = root / "scripts/check-webviews-bun-version.sh"
            checker.write_text("#!/bin/bash\necho checked >> source-checks\n")
            checker.chmod(0o755)
            bun = root / "scripts/bun"
            bun.write_text('#!/bin/bash\ntest "$*" = "run verify:tanstack-router"\n')
            bun.chmod(0o755)
            builder = root / "scripts/cmux-next/build-web-bundles.sh"
            builder.write_text("#!/bin/bash\nif [ \"$1\" = --from ]; then echo install >> events; else echo build >> events; fi\n")
            builder.chmod(0o755)
            env = dict(os.environ, CMUX_WEB_BUNDLES_FROM="", PATH=str(root / "scripts") + os.pathsep + os.environ["PATH"])
            subprocess.run(["bash", "-c", body + "\nbuild\nbuild"], cwd=root, env=env, check=True, stdin=subprocess.DEVNULL)
            self.assertEqual((root / "events").read_text().splitlines().count("build"), 2)
            (root / "events").write_text("")
            subprocess.run(["bash", "-c", body + "\nbuild\nCMUX_WEB_BUNDLES_FROM=artifact build"], cwd=root, env=env, check=True, stdin=subprocess.DEVNULL)
            self.assertEqual((root / "events").read_text().splitlines(), ["build", "install"])
            self.assertEqual(len((root / "source-checks").read_text().splitlines()), 4)

    def test_only_web_consumers_wait_and_every_restored_output_has_a_manifest(self) -> None:
        import yaml
        router = yaml.safe_load(ROUTER.read_text())["jobs"]
        self.assertNotIn("compile-preflight", router["pipeline"]["needs"])
        self.assertTrue(router["pipeline"]["with"]["defer_web_browser"])
        web = router["web-pipeline"]
        self.assertIn("compile-preflight", web["needs"])
        self.assertEqual(json.loads(web["with"]["jobs"]), ["web-browser"])
        self.assertTrue(web["with"]["web_browser_only"])
        self.assertIn("compile-preflight", router["size-budget"]["needs"])
        pipeline = (ROOT / ".github/workflows/pr-pipeline.yml").read_text()
        self.assertIn("!inputs.web_browser_only", job_block(pipeline, "ios-fast-runner"))
        producer = job_block(CALLEE.read_text(), "web")
        self.assertIn("web-artifact write", producer)
        self.assertLess(producer.index("Build the web bundles"), producer.index("web-artifact write"))
        self.assertIn("artifact: ${{ steps.artifact-name.outputs.name }}", producer)
        self.assertIn("${{ github.run_attempt }}", producer)
        for filename, job in (("cmux-next-size-budget.yml", "web-head"), ("pr-pipeline.yml", "web-browser")):
            text = job_block((ROOT / ".github/workflows" / filename).read_text(), job)
            self.assertIn('test "$PRODUCER_KEY" = "$SOURCE_KEY"', text)
            self.assertIn("web-artifact verify", text)
            self.assertIn("inputs.web_bundle_transport == 'r2'", text)
            self.assertIn("inputs.web_bundle_transport == 'github'", text)
            self.assertIn("name: ${{ inputs.web_bundle_artifact }}", text)
            # The producer's attempt is authoritative. Reconstructing from the
            # consumer attempt breaks a partial rerun (producer attempt 1,
            # consumer attempt 2).
            self.assertNotIn("inputs.web_bundle_key }}-${{ github.run_attempt }}", text)
        ci_web = (ROOT / ".github/workflows/ci-web.yml").read_text()
        for job_name in ("react-apps-check-shard", "react-apps-base-early", "react-apps-base-check"):
            block = job_block(ci_web, job_name)
            self.assertIn("web_bundle_artifact", block)
            self.assertNotIn("web_bundle_key }}-${{ github.run_attempt }}", block)

    def test_partial_rerun_consumes_the_producer_attempt_artifact(self) -> None:
        """A retry of one consumer must keep reading the successful producer's name."""
        import yaml
        callee = yaml.safe_load(CALLEE.read_text())
        trigger = callee["on"] if "on" in callee else callee[True]
        outputs = trigger["workflow_call"]["outputs"]
        self.assertEqual(outputs["web_bundle_artifact"]["value"], "${{ jobs.web.outputs.artifact }}")
        for filename, job_name in (("cmux-next-size-budget.yml", "web-head"), ("pr-pipeline.yml", "web-browser")):
            workflow = yaml.safe_load((ROOT / ".github/workflows" / filename).read_text())
            trigger = workflow["on"] if "on" in workflow else workflow[True]
            inputs = trigger["workflow_call"]["inputs"]
            self.assertIn("web_bundle_artifact", inputs)
            job = workflow["jobs"][job_name]
            web_downloads = [
                step for step in job["steps"] if step.get("with", {}).get("path") == "${{ runner.temp }}/web"
            ]
            for action in ("actions/download-artifact@", "./.github/actions/r2-artifact/download"):
                with self.subTest(workflow=filename, action=action):
                    downloads = [step for step in web_downloads if step.get("uses", "").startswith(action)]
                    self.assertEqual(len(downloads), 1)
                    self.assertEqual(downloads[0]["with"]["name"], "${{ inputs.web_bundle_artifact }}")

    def test_cache_restore_uses_the_saved_output_path(self) -> None:
        """A cache hit must restore files, not only report that a key exists."""
        text = CALLEE.read_text()
        cache = job_block(text, "web")
        restore = cache[cache.index("id: web-bundle-cache") :]
        restore = restore[:restore.index("\n      - name: ", 1)]
        self.assertIn("path: ${{ runner.temp }}/web-bundles-out", restore)
        self.assertNotIn("lookup-only: true", restore)
        save = text[text.index("- name: Cache the web bundles under this source key") :]
        save = save[:save.index("\n      - name: ", 1)]
        self.assertIn("path: ${{ runner.temp }}/web-bundles-out", save)

    def test_github_cache_hit_skips_the_preflight_build(self) -> None:
        import yaml
        job = yaml.safe_load(CALLEE.read_text())['jobs']['web']
        gated = {
            step['name']: step['if']
            for step in job['steps']
            if step.get('name') in {
                'Restore pinned Bun 1.4.4 from the CI cache bucket',
                'Setup Bun', 'Give this job its own bun',
                'Restore pinned Node from the CI cache bucket',
                'Setup Node', 'Restore the webviews Bun package cache',
                'Build the web bundles (the build NIGHTLY runs)',
            }
        }
        self.assertEqual(len(gated), 7)
        for condition in gated.values():
            self.assertIn("steps.web-bundle-cache.outputs.cache-hit != 'true'", condition)

    def test_outage_is_not_hidden_by_rebuilding_or_switching_transport(self) -> None:
        import yaml
        for filename, job_name in (("cmux-next-size-budget.yml", "web-head"),
                                   ("pr-pipeline.yml", "web-browser")):
            job = yaml.safe_load((ROOT / ".github/workflows" / filename).read_text())["jobs"][job_name]
            transfers = [step for step in job["steps"] if "/r2-artifact/" in step.get("uses", "")]
            self.assertTrue(transfers)
            for step in transfers:
                self.assertNotIn("continue-on-error", step)
                self.assertIn("== 'r2'", step["if"])
        size = job_block((ROOT / ".github/workflows/cmux-next-size-budget.yml").read_text(), "web-head")
        self.assertIn("steps.web-bundle-run.outputs.hit != 'true'", size)
        self.assertIn('if [[ "$WEB_BUNDLE_HIT" != true ]]; then', size)

    def test_compile_preflight_falls_back_only_for_store_outage(self) -> None:
        import yaml
        job = yaml.safe_load(CALLEE.read_text())["jobs"]["web"]
        r2 = next(step for step in job["steps"] if step.get("name") == "Publish this run's web bundles to R2")
        github = next(step for step in job["steps"]
                      if step.get("name") == "Publish this run's web bundles without a fleet identity")
        self.assertEqual(r2["id"], "r2-upload")
        # The upload action passes on a store outage alone, naming it in failure_kind, and fails on every other error
        # (cmux#86130; cmux's tests/test_r2_artifact_upload_action.py runs it). So the step must be able to fail the job:
        # a continue-on-error here would hide an artifact error, with no later step to report it.
        self.assertEqual(r2["uses"], "./.github/actions/r2-artifact/upload")
        self.assertNotIn("continue-on-error", r2)
        self.assertIn("steps.artifact-transport.outputs.transport == 'r2'", r2["if"])
        self.assertIn("steps.artifact-transport.outputs.transport == 'github'", github["if"])
        self.assertIn("steps.r2-upload.outputs.failure_kind == 'infrastructure'", github["if"])
        self.assertEqual(
            job["outputs"]["transport"],
            "${{ steps.r2-upload.outputs.failure_kind == 'infrastructure' && 'github' || steps.artifact-transport.outputs.transport }}",
        )


    def test_no_consumer_builds_only_the_live_base_and_uploads_nothing(self) -> None:
        # A pr-router run whose size budget and pr web pipeline do not run reads no bundle: the consumer tree's build
        # and the run artifact upload fed nobody (job 141202064758: 118 s + 86 s of a 5.5 min job).
        import yaml
        router = yaml.safe_load(ROUTER.read_text())["jobs"]
        publish = router["compile-preflight"]["with"]["publish"]
        for reader in ("size-budget", "web-pipeline"):
            self.assertIn("compile-preflight", router[reader]["needs"])
        self.assertIn("'cmux-next-size-budget.yml'", publish)
        self.assertIn("'pr-pipeline.yml'", publish)
        self.assertIn("'web-browser'", publish)
        workflow = yaml.safe_load(CALLEE.read_text())
        self.assertIs((workflow.get("on") or workflow[True])["workflow_call"]["inputs"]["publish"]["default"], True)
        steps = workflow["jobs"]["web"]["steps"]
        by_name = {step.get("name"): step for step in steps}
        self.assertIn("(inputs.publish || steps.live-web.outputs.build != 'true')",
                      by_name["Build the web bundles (the build NIGHTLY runs)"]["if"])
        self.assertNotIn("inputs.publish", by_name["Validate the different live-base web sources"]["if"])
        for name in ("Bind the artifact to its source key and output bytes", "Select the run artifact transport",
                     "Name this run's web bundles"):
            self.assertIn("inputs.publish", by_name[name]["if"])
        swap_in = by_name["Put the live-base web bundles where the cache save reads"]["run"]
        swap_out = by_name["Put the consumer tree's web bundles back"]["run"]
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "live-web-bundles-out").mkdir()
            (root / "live-web-bundles-out" / "live.js").write_text("live")
            env = dict(os.environ, RUNNER_TEMP=tmp)
            subprocess.run(["bash", "-e", "-c", swap_in], env=env, check=True, stdin=subprocess.DEVNULL)
            self.assertEqual([p.name for p in (root / "web-bundles-out").iterdir()], ["live.js"])
            subprocess.run(["bash", "-e", "-c", swap_out], env=env, check=True, stdin=subprocess.DEVNULL)
            self.assertFalse((root / "web-bundles-out").exists())


class R2WebTransport(unittest.TestCase):
    """Exercise the real archive client with only the remote store replaced."""

    def setUp(self):
        spec = importlib.util.spec_from_file_location(
            "r2_web_artifact", ROOT / ".github/actions/r2-artifact/artifact.py")
        self.client = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(self.client)

    def test_directory_roundtrip_preserves_bundle_and_manifest_layout(self):
        import io
        from unittest import mock

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            source = root / "bundles"
            (source / "webviews/assets").mkdir(parents=True)
            (source / "webviews/assets/app.js").write_text("bundle bytes")
            (source / "manifest.json").write_text('{"source_key":"source"}')
            uploaded = []
            requests = []

            def endpoint(token, body):
                self.assertEqual(token, "test-oidc")
                requests.append(body)
                return {"key": "same-run-product", "put_url": "https://store.invalid/product",
                        "get_url": "https://store.invalid/product"}

            def urlopen(request, timeout):
                self.assertEqual(timeout, 600)
                if request.get_method() == "PUT":
                    uploaded.append(request.data.read())
                    response = io.BytesIO()
                    response.status = 200
                    return response
                self.assertEqual(request.get_method(), "GET")
                return io.BytesIO(uploaded[0])

            inputs = {"INPUT_NAME": "pr-web-bundles-source-1", "INPUT_PATH": str(source),
                      "INPUT_RETENTION_DAYS": "1", "INPUT_IF_NO_FILES_FOUND": "error",
                      "RUNNER_TEMP": str(root), "GITHUB_RUN_ID": "101"}
            with mock.patch.dict(os.environ, inputs, clear=True), \
                    mock.patch.object(self.client, "oidc_token", return_value="test-oidc"), \
                    mock.patch.object(self.client, "endpoint", side_effect=endpoint), \
                    mock.patch.object(self.client.urllib.request, "urlopen", side_effect=urlopen), \
                    mock.patch.object(self.client, "note"):
                self.client.upload()
                os.environ["INPUT_PATH"] = str(root / "downloaded")
                self.client.download()
            self.assertEqual(len(uploaded), 1)
            self.assertEqual(requests, [
                {"op": "put", "name": "pr-web-bundles-source-1", "retention_days": 1},
                {"op": "get", "name": "pr-web-bundles-source-1", "run_id": 101}])
            dest = root / "downloaded"
            self.assertEqual((dest / "webviews/assets/app.js").read_text(), "bundle bytes")
            self.assertEqual((dest / "manifest.json").read_bytes(), (source / "manifest.json").read_bytes())
            self.assertFalse((dest / "bundles").exists())

    def test_archive_traversal_and_links_are_rejected(self):
        import io
        import tarfile
        from unittest import mock

        for kind in ("traversal", "symlink"):
            with self.subTest(kind=kind), tempfile.TemporaryDirectory() as tmp:
                root = Path(tmp)
                archive = root / "unsafe.tar.gz"
                with tarfile.open(archive, "w:gz") as tar:
                    item = tarfile.TarInfo("../escape" if kind == "traversal" else "link")
                    if kind == "symlink":
                        item.type = tarfile.SYMTYPE
                        item.linkname = "../escape"
                        tar.addfile(item)
                    else:
                        item.size = 1
                        tar.addfile(item, io.BytesIO(b"x"))
                with mock.patch.dict(os.environ, {"RUNNER_TEMP": str(root)}), \
                        mock.patch.object(self.client, "note"), self.assertRaises(SystemExit):
                    self.client.extract(archive.as_uri(), root / "dest", "unsafe")
                self.assertFalse((root / "escape").exists())
                self.assertFalse((root / "dest/link").is_symlink())


if __name__ == "__main__":
    unittest.main()
