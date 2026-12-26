#!/usr/bin/env python3
"""ci-target-graph.py records a test target's literal reads in their on-disk case.

On macOS the default filesystem ignores case, so a fixture string such as
"app/README.md" exists there because the repository tracks App/README.md. The
Mac regeneration then wrote "app/" into ci-target-graph.json while the Linux
autofix removed it again, and each run of either one flipped the committed
graph. A literal counts as a read only when every path segment matches an
entry on disk exactly.

The case-insensitive filesystem is simulated, so the test bites on Linux too.
"""

from __future__ import annotations

import functools
import importlib.util
import io
import json
import multiprocessing
import os
import subprocess
import sys
import tempfile
import threading
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts" / "cmux-next" / "ci-target-graph.py"


def load_graph_module():
    spec = importlib.util.spec_from_file_location("ci_target_graph", SCRIPT)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def case_insensitive(real):
    """Path.exists/is_dir as APFS answers them: any spelling of a real entry."""

    def lookup(path: Path) -> Path | None:
        path = Path(os.path.abspath(path))
        current = Path(path.anchor)
        for part in path.parts[1:]:
            try:
                names = os.listdir(current)
            except OSError:
                return None
            match = next((name for name in names if name.lower() == part.lower()), None)
            if match is None:
                return None
            current = current / match
        return current

    def patched(self, *args, **kwargs):
        found = lookup(self)
        return found is not None and real(found, *args, **kwargs)

    return patched


class LiteralReadsCase(unittest.TestCase):
    def setUp(self):
        self.graph = load_graph_module()
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        root = Path(self.tmp.name).resolve()
        (root / "App").mkdir()
        (root / "App" / "README.md").write_text("app\n", encoding="utf-8")
        (root / ".git").mkdir()
        (root / ".git" / "config").write_text("[core]\n", encoding="utf-8")
        (root / ".claude").mkdir()
        (root / ".claude" / "settings.json").write_text("{}\n", encoding="utf-8")
        (root / ".codex").mkdir()
        (root / ".codex" / "hooks.json").write_text("{}\n", encoding="utf-8")
        (root / "schemas" / "settings").mkdir(parents=True)
        (root / "schemas" / "settings" / "schema.json").write_text("{}\n", encoding="utf-8")
        package = root / "Packages" / "macOS" / "CmuxNext"
        self.tests = package / "Tests" / "SomeTests"
        self.tests.mkdir(parents=True)
        (self.tests / "SomeTests.swift").write_text(
            'let fixture = "app/README.md"\n'
            'let schema = "schemas/settings/schema.json"\n'
            'let checkoutState = ".git/config"\n'
            'let home = ".claude/settings.json"\n'
            'let codexHome = ".codex/hooks.json"\n'
            # AppWebPaneTests' rejected roots: a "." segment names no repository file ("./web" made
            # every web/ pull request a Mac one).
            'let rejectedRoot = "./schemas"\n'
            'let real = "App/README.md"\n',
            encoding="utf-8",
        )
        for name, value in (("ROOT", root), ("PACKAGE", package)):
            patcher = mock.patch.object(self.graph, name, value)
            patcher.start()
            self.addCleanup(patcher.stop)
        for method in ("exists", "is_dir"):
            patcher = mock.patch.object(Path, method, case_insensitive(getattr(Path, method)))
            patcher.start()
            self.addCleanup(patcher.stop)

    def test_a_literal_in_another_case_is_not_a_read(self):
        self.assertEqual(
            self.graph.literal_reads(self.tests),
            ["App/README.md", "schemas/settings/schema.json"],
        )

    def test_a_non_input_marker_only_applies_to_the_next_literal(self):
        source = self.tests / "SomeTests.swift"
        source.write_text(
            'let values = [/* ci-target-graph: non-input */ "schemas/settings", "App/README.md"]\n'
            'let mockPath = /* ci-target-graph: non-input */ "schemas/settings/schema.json"\n'
            'let actualPath = "schemas/settings/schema.json"\n',
            encoding="utf-8",
        )
        self.assertEqual(self.graph.literal_reads(self.tests), ["App/README.md", "schemas/settings/schema.json"])


class DotSlashReadsCase(unittest.TestCase):
    """A leading "./" is no path segment: AppWebPaneTests' rejected app root "./web" named the whole
    web/ folder a read of CmuxNextAppsTests, and every web-only pull request then ran the Mac tier."""

    def setUp(self):
        self.graph = load_graph_module()
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        root = Path(self.tmp.name).resolve()
        (root / "web" / "app").mkdir(parents=True)
        (root / "web" / "app" / "page.tsx").write_text("x\n", encoding="utf-8")
        (root / "schemas" / "settings").mkdir(parents=True)
        (root / "schemas" / "settings" / "schema.json").write_text("{}\n", encoding="utf-8")
        package = root / "Packages" / "macOS" / "CmuxNext"
        self.tests = package / "Tests" / "AppsTests"
        self.tests.mkdir(parents=True)
        (self.tests / "AppsTests.swift").write_text(
            'for root in ["./web", "././web/"] {}\n'
            'let schema = "./schemas/settings/schema.json"\n',
            encoding="utf-8",
        )
        for name, value in (("ROOT", root), ("PACKAGE", package)):
            patcher = mock.patch.object(self.graph, name, value)
            patcher.start()
            self.addCleanup(patcher.stop)

    def test_a_dot_slash_folder_is_not_a_read(self):
        self.assertEqual(self.graph.literal_reads(self.tests), ["schemas/settings/schema.json"])


class GlobReadsCase(unittest.TestCase):
    """A literal with `*` (PageDevServerTests' "webviews/src/pages/*/main.tsx") is recorded as that
    pattern when it matches a file in its exact case, and dropped when it matches none."""

    def setUp(self):
        self.graph = load_graph_module()
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        root = Path(self.tmp.name).resolve()
        for page in ("settings", "files"):
            (root / "webviews" / "src" / "pages" / page).mkdir(parents=True)
            (root / "webviews" / "src" / "pages" / page / "main.tsx").write_text("x\n", encoding="utf-8")
        package = root / "Packages" / "macOS" / "CmuxNext"
        self.tests = package / "Tests" / "PagesTests"
        self.tests.mkdir(parents=True)
        (self.tests / "PagesTests.swift").write_text(
            'let entries = "webviews/src/pages/*/main.tsx"\n'
            'let none = "webviews/src/pages/*/missing.tsx"\n'
            'let wrongCase = "Webviews/src/pages/*/main.tsx"\n'
            'let git = ".git/*/config"\n',
            encoding="utf-8",
        )
        for name, value in (("ROOT", root), ("PACKAGE", package)):
            patcher = mock.patch.object(self.graph, name, value)
            patcher.start()
            self.addCleanup(patcher.stop)

    def test_a_pattern_literal_is_a_pattern_read(self):
        self.assertEqual(self.graph.literal_reads(self.tests), ["webviews/src/pages/*/main.tsx"])


class DroppedTargetCase(unittest.TestCase):
    """A dump that lacks a target the manifest still declares writes nothing (exit 3).

    The base autofix at 22c399fcf71e (0355502c4020) wrote a graph from a dump of another manifest:
    CmuxNextFeedbackTests left the graph while Package.swift kept it, and no check ran its tests.
    """

    MANIFEST = (
        'let package = Package(\n'
        '    name: "CmuxNext",\n'
        '    targets: [\n'
        '        .target(name: "Core"),\n'
        '        .target(\n'
        '            name: "Feedback",\n'
        '            dependencies: ["Core"]\n'
        '        ),\n'
        '        .testTarget(\n'
        '            // Help > Send Feedback\n'
        '            name: "FeedbackTests",\n'
        '            dependencies: ["Feedback"]\n'
        '        ),\n'
        '    ]\n'
        ')\n'
    )

    def setUp(self):
        self.graph = load_graph_module()
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name).resolve()
        self.package = self.root / "Packages" / "macOS" / "CmuxNext"
        (self.package / "Tests" / "FeedbackTests").mkdir(parents=True)
        (self.package / "Package.swift").write_text(self.MANIFEST, encoding="utf-8")
        self.path = self.package / "ci-target-graph.json"
        for name, value in (("ROOT", self.root), ("PACKAGE", self.package), ("GRAPH", self.path)):
            patcher = mock.patch.object(self.graph, name, value)
            patcher.start()
            self.addCleanup(patcher.stop)
        full = self.dump(("Core", "regular", []), ("Feedback", "regular", ["Core"]),
                         ("FeedbackTests", "test", ["Feedback"]), ("Removed", "regular", []))
        self.assertEqual(self.graph.main(["--dump", str(full)]), 0)
        self.committed = self.path.read_text(encoding="utf-8")

    def dump(self, *targets) -> Path:
        manifest = {"dependencies": [], "targets": [
            {"name": name, "type": kind, "dependencies": [{"byName": [d, None]} for d in deps]}
            for name, kind, deps in targets
        ]}
        path = self.root / f"dump-{len(targets)}-{targets[-1][0]}.json"
        path.write_text(json.dumps(manifest), encoding="utf-8")
        return path

    def test_a_dump_without_a_declared_target_writes_nothing(self):
        stale = self.dump(("Core", "regular", []), ("Feedback", "regular", ["Core"]))
        with mock.patch("sys.stderr", new_callable=io.StringIO) as err:
            self.assertEqual(self.graph.main(["--dump", str(stale)]), self.graph.REFUSED)
            self.assertEqual(self.graph.main(["--check", "--dump", str(stale)]), self.graph.REFUSED)
        self.assertIn("FeedbackTests", err.getvalue())
        self.assertNotIn("Removed", err.getvalue())
        self.assertEqual(self.path.read_text(encoding="utf-8"), self.committed)

    def test_a_target_the_manifest_no_longer_declares_leaves_the_graph(self):
        current = self.dump(("Core", "regular", []), ("Feedback", "regular", ["Core"]), ("FeedbackTests", "test", ["Feedback"]))
        self.assertEqual(self.graph.main(["--dump", str(current)]), 0)
        targets = json.loads(self.path.read_text(encoding="utf-8"))["targets"]
        self.assertEqual(sorted(targets), ["Core", "Feedback", "FeedbackTests"])

    def test_every_target_call_counts_as_a_declaration(self):
        text = (
            '.target(name: "A") .testTarget(\n /* why */ name: "B") .plugin(name: "C", capability: .buildTool())\n'
            '.executableTarget(name: "D") .binaryTarget(name: "E", path: "e") .systemLibrary(name: "F")\n'
            'let appleOnly: Set<String> = ["G"]\n'
        )
        self.assertEqual(self.graph.missing_declared({"targets": {}}, text),
                         ["A", "B", "C", "D", "E", "F"])

    def test_a_commented_out_target_is_not_declared(self):
        text = (
            '// .testTarget(name: "Line"),\n'
            '/* .target(\n    name: "Block") */\n'
            '.target(name: "Kept", url: "https://example.com/x") // .target(name: "Trailing")\n'
        )
        self.assertEqual(self.graph.missing_declared({"targets": {}}, text), ["Kept"])

    def test_a_new_target_missing_from_dump_is_refused(self):
        manifest = self.MANIFEST + '\nlet leaf = Target.target(name: "NewLeaf")\n'
        (self.package / "Package.swift").write_text(manifest, encoding="utf-8")
        stale = self.dump(("Core", "regular", []), ("Feedback", "regular", ["Core"]),
                          ("FeedbackTests", "test", ["Feedback"]))
        with mock.patch("sys.stderr", new_callable=io.StringIO) as err:
            self.assertEqual(self.graph.main(["--dump", str(stale)]), self.graph.REFUSED)
            self.assertEqual(self.graph.main(["--check", "--dump", str(stale)]), self.graph.REFUSED)
            self.assertEqual(self.graph.main(["--reach", "--dump", str(stale)]), self.graph.REFUSED)
            self.assertEqual(self.graph.main(["--matrix", "--dump", str(stale)]), self.graph.REFUSED)
        self.assertIn("NewLeaf", err.getvalue())
        self.assertEqual(self.path.read_text(encoding="utf-8"), self.committed)
        self.path.unlink()
        with mock.patch("sys.stderr", new_callable=io.StringIO):
            self.assertEqual(self.graph.main(["--dump", str(stale)]), self.graph.REFUSED)
        self.assertFalse(self.path.exists())

    def test_a_local_package_the_dump_lost_is_refused(self):
        """The 2026-12-15 base autofix (3bb7b9f28d2) dumped fileSystem paths outside its checkout, so
        local_packages dropped all 21 and every package change routed to no target."""
        manifest = '.package(path: "../Shared/Kept"),\n// .package(path: "../Shared/Gone"),\n.package(path: "../Shared/Lost")'
        self.assertEqual(self.graph.missing_packages({"packages": {"Kept": "Packages/Shared/Kept"}}, manifest), ["Lost"])
        self.assertEqual(self.graph.missing_packages({"packages": {"Kept": "k", "Lost": "l"}}, manifest), [])

    def test_the_committed_graph_keeps_every_declared_local_package(self):
        package = ROOT / "Packages/macOS/CmuxNext"
        graph = json.loads((package / "ci-target-graph.json").read_text(encoding="utf-8"))
        manifest = (package / "Package.swift").read_text(encoding="utf-8")
        self.assertEqual(self.graph.missing_packages(graph, manifest), [])

    def test_linux_only_ffi_is_not_required_in_apple_graph(self):
        manifest = '.binaryTarget(name: "CCmuxAppFFI")\n.systemLibrary(name: "CCmuxAppFFILinux")'
        self.assertEqual(self.graph.missing_declared({"targets": {"CCmuxAppFFI": {}}}, manifest), [])

    def test_dump_package_ignores_ambient_target_selection(self):
        selection = {"CMUX_SWIFTPM_TARGET_LINUX": "1",
                     "CMUX_SWIFTPM_TEST_TARGETS": "CmuxNextAgentPanePlacementTests"}
        with mock.patch.dict(self.graph.os.environ, selection):
            with mock.patch.object(self.graph.subprocess, "run", return_value=mock.Mock(stdout='{"targets": []}')) as run:
                self.assertEqual(self.graph.dump_package(None), {"targets": []})
            for key, value in selection.items():
                self.assertNotIn(key, run.call_args.kwargs["env"])
                self.assertEqual(self.graph.os.environ[key], value)

    def test_reach_uses_the_supplied_dump_without_writing_graph(self):
        current = self.dump(("Core", "regular", []), ("Feedback", "regular", ["Core"]),
                            ("FeedbackTests", "test", ["Feedback"]))
        files = ["Packages/macOS/CmuxNext/Sources/Core/a.swift",
                 "Packages/macOS/CmuxNext/Sources/Feedback/b.swift",
                 "Packages/macOS/CmuxNext/Tests/FeedbackTests/test.swift"]
        with mock.patch.object(self.graph, "tracked_swift_inventory", return_value=files):
            with mock.patch("sys.stdout", new_callable=io.StringIO) as out:
                self.assertEqual(self.graph.main(["--reach", "--dump", str(current)]), 0)
        report = json.loads(out.getvalue())
        self.assertEqual(report["targets"][0]["target"], "Core")
        self.assertEqual(report["targets"][0]["reachable_swift_files"], 2)
        self.assertEqual(self.path.read_text(encoding="utf-8"), self.committed)

    def test_matrix_uses_the_supplied_dump_without_writing_graph(self):
        current = self.dump(("Core", "regular", []), ("Feedback", "regular", ["Core"]),
                            ("FeedbackTests", "test", ["Feedback"]))
        files = ["Packages/macOS/CmuxNext/Sources/Core/a.swift",
                 "Packages/macOS/CmuxNext/Sources/Feedback/b.swift"]
        with mock.patch.object(self.graph, "tracked_swift_inventory", return_value=files):
            with mock.patch("sys.stdout", new_callable=io.StringIO) as out:
                self.assertEqual(self.graph.main(["--matrix", "--dump", str(current)]), 0)
        rows = {row["changed_target"]: row for row in json.loads(out.getvalue())["cases"]}
        self.assertEqual(rows["Core"]["affected_test_targets"], ["FeedbackTests"])
        self.assertEqual(rows["Core"]["affected_swift_files"], 2)
        self.assertEqual(self.path.read_text(encoding="utf-8"), self.committed)

    def test_reporting_plugin_edges_leave_committed_graph_unchanged(self):
        current = self.dump(("Core", "regular", []), ("Feedback", "regular", ["Core"]),
                            ("FeedbackTests", "test", ["Feedback"]), ("Generator", "plugin", []))
        manifest = json.loads(current.read_text(encoding="utf-8"))
        manifest["targets"][0]["pluginUsages"] = [{"plugin": ["Generator", None]}]
        current.write_text(json.dumps(manifest), encoding="utf-8")
        self.assertEqual(self.graph.main(["--dump", str(current)]), 0)
        generated = self.path.read_text(encoding="utf-8")
        self.assertEqual(json.loads(generated)["targets"]["Core"]["targets"], [])
        with mock.patch.object(self.graph, "tracked_swift_inventory", return_value=[]):
            with mock.patch("sys.stdout", new_callable=io.StringIO) as out:
                self.assertEqual(self.graph.main(["--matrix", "--dump", str(current)]), 0)
        rows = {row["changed_target"]: row for row in json.loads(out.getvalue())["cases"]}
        self.assertEqual(rows["Generator"]["affected_test_targets"], ["FeedbackTests"])
        self.assertEqual(self.path.read_text(encoding="utf-8"), generated)
        self.assertEqual(self.graph.main(["--check", "--dump", str(current)]), 0)

    def test_the_refusal_is_not_argparse_usage_status(self):
        self.assertNotEqual(self.graph.REFUSED, 2)


class SourceReachCase(unittest.TestCase):
    def test_diamond_counts_files_once_and_excludes_tests_and_plugins(self):
        graph = {"targets": {
            "Base": {"kind": "regular", "path": "Sources/Base", "targets": []},
            "Left": {"kind": "regular", "path": "Sources/Left", "targets": ["Base"]},
            "Right": {"kind": "regular", "path": "Sources/Right", "targets": ["Base"]},
            "App": {"kind": "executable", "path": "Sources/App", "targets": ["Left", "Right"]},
            "Alone": {"kind": "regular", "path": "Sources/Alone", "targets": []},
            "Tests": {"kind": "test", "path": "Tests/Tests", "targets": ["Base"]},
            "Plugin": {"kind": "plugin", "path": "Plugins/Plugin", "targets": ["Base"]},
        }}
        files = [
            "Sources/Base/a.swift", "Sources/Base/nested/b.swift",
            "Sources/Left/c.swift", "Sources/Right/d.swift", "Sources/App/e.swift",
            "Sources/Alone/f.swift", "Tests/Tests/t.swift", "Plugins/Plugin/p.swift",
            "Sources/Base/README.md", "Sources/BaseExtra/stray.swift",
        ]
        report = load_graph_module().source_reach(graph, files + files)
        rows = {row["target"]: row for row in report["targets"]}
        self.assertEqual(report["total_unique_swift_files"], 6)
        self.assertEqual(set(rows), {"Base", "Left", "Right", "App", "Alone"})
        self.assertEqual(report["targets"][0]["target"], "Base")
        self.assertEqual(rows["Base"]["own_swift_files"], 2)
        self.assertEqual(rows["Base"]["direct_dependents"], ["Left", "Right"])
        self.assertEqual(rows["Base"]["reachable_targets"], ["App", "Base", "Left", "Right"])
        self.assertEqual(rows["Base"]["reachable_swift_files"], 5)
        self.assertEqual(rows["Left"]["reachable_swift_files"], 2)
        self.assertEqual(rows["App"]["reachable_swift_files"], 1)
        self.assertEqual(rows["Alone"]["reachable_swift_files"], 1)

    def test_empty_and_overlapping_source_directories(self):
        module = load_graph_module()
        self.assertEqual(module.source_reach({"targets": {}}, [])["total_unique_swift_files"], 0)
        graph = {"targets": {
            "A": {"kind": "regular", "path": "Sources/A", "targets": []},
            "B": {"kind": "regular", "path": "Sources/A/B", "targets": ["A"]},
        }}
        result = module.source_reach(graph, ["Sources/A/a.swift", "Sources/A/B/b.swift"])
        self.assertEqual(result["total_unique_swift_files"], 2)
        self.assertEqual(result["targets"][0]["reachable_swift_files"], 2)



class PluginDependencyCase(unittest.TestCase):
    def test_plugin_and_its_tool_are_in_the_test_dependency_closure(self):
        manifest = {"dependencies": [], "targets": [
            {"name": "Core", "type": "regular", "dependencies": [],
             "pluginUsages": [{"plugin": ["Generator", None]}, {"plugin": ["Generator", None]}]},
            {"name": "Generator", "type": "plugin", "dependencies": [{"byName": ["Helper", None]}]},
            {"name": "Helper", "type": "executable", "dependencies": []},
            {"name": "CoreTests", "type": "test", "dependencies": [{"byName": ["Core", None]}]},
        ]}
        module = load_graph_module()
        with mock.patch.object(module, "literal_reads", return_value=[]):
            targets = module.build_graph(manifest, include_plugins=True)["targets"]
        self.assertEqual(targets["Core"]["targets"], ["Generator"])
        self.assertEqual(targets["Generator"]["targets"], ["Helper"])
        self.assertEqual(targets["CoreTests"]["targets"], ["Core"])

    def test_explicit_package_plugin_is_not_a_same_named_local_target(self):
        manifest = {"dependencies": [], "targets": [
            {"name": "Core", "type": "regular", "dependencies": [],
             "pluginUsages": [{"plugin": ["Generator", "External"]},
                              {"plugin": ["LocalGenerator", "LocalTools"]}]},
            {"name": "Generator", "type": "plugin", "dependencies": []},
        ]}
        module = load_graph_module()
        with mock.patch.object(module, "local_packages", return_value={"LocalTools": "Packages/LocalTools"}):
            entry = module.build_graph(manifest, include_plugins=True)["targets"]["Core"]
        self.assertEqual(entry["targets"], [])
        self.assertEqual(entry["packages"], ["LocalTools"])

    def test_missing_local_plugin_refuses_incomplete_dump(self):
        manifest = {"dependencies": [], "targets": [
            {"name": "Core", "type": "regular", "dependencies": [],
             "pluginUsages": [{"plugin": ["Missing", None]}]},
        ]}
        with self.assertRaisesRegex(SystemExit, "Core: plugin Missing"):
            load_graph_module().build_graph(manifest, include_plugins=True)

    def test_null_plugin_usages_are_empty(self):
        manifest = {"dependencies": [], "targets": [
            {"name": "Core", "type": "regular", "dependencies": [], "pluginUsages": None},
        ]}
        self.assertEqual(load_graph_module().build_graph(manifest, include_plugins=True)["targets"]["Core"]["targets"], [])

    def test_default_graph_generation_is_unchanged_by_plugin_metadata(self):
        manifest = {"dependencies": [], "targets": [
            {"name": "Core", "type": "regular", "dependencies": [],
             "pluginUsages": [{"plugin": ["Generator", None]}]},
            {"name": "Generator", "type": "plugin", "dependencies": [{"byName": ["Helper", None]}]},
            {"name": "Helper", "type": "executable", "dependencies": []},
            {"name": "CoreTests", "type": "test", "dependencies": [{"byName": ["Core", None]}]},
        ]}
        module = load_graph_module()
        without_plugins = {"dependencies": [], "targets": [
            {key: value for key, value in target.items() if key != "pluginUsages"}
            for target in manifest["targets"]
        ]}
        with mock.patch.object(module, "literal_reads", return_value=[]):
            self.assertEqual(module.render(module.build_graph(manifest)),
                             module.render(module.build_graph(without_plugins)))
            graph = module.build_graph(manifest, include_plugins=True)
        rows = {row["changed_target"]: row for row in module.change_matrix(graph, [])["cases"]}
        self.assertEqual(rows["Helper"]["affected_test_targets"], ["CoreTests"])


class ChangeMatrixCase(unittest.TestCase):
    def test_all_single_target_edits_include_tools_and_tests(self):
        graph = {"targets": {
            "Tool": {"kind": "executable", "path": "Sources/Tool", "targets": []},
            "Gen": {"kind": "plugin", "path": "Plugins/Gen", "targets": ["Tool"]},
            "Core": {"kind": "regular", "path": "Sources/Core", "targets": ["Gen"]},
            "App": {"kind": "regular", "path": "Sources/App", "targets": ["Core"]},
            "Tests": {"kind": "test", "path": "Tests/Tests", "targets": ["App", "Core"]},
            "Alone": {"kind": "regular", "path": "Sources/Alone", "targets": []},
        }}
        files = ["Sources/Tool/tool.swift", "Plugins/Gen/plugin.swift", "Sources/Core/core.swift",
                 "Sources/App/app.swift", "Tests/Tests/test.swift", "Sources/Alone/alone.swift"]
        cases = load_graph_module().change_matrix(graph, files + files)["cases"]
        rows = {row["changed_target"]: row for row in cases}
        self.assertEqual(len(rows), len(graph["targets"]))
        self.assertEqual(rows["Tool"]["affected_targets"], ["App", "Core", "Gen", "Tests", "Tool"])
        self.assertEqual(rows["Tool"]["affected_swift_files"], 3)
        self.assertEqual(rows["Gen"]["affected_buildable_targets"], ["App", "Core"])
        self.assertEqual(rows["Core"]["affected_test_targets"], ["Tests"])
        self.assertEqual(rows["Tests"]["affected_buildable_targets"], [])
        self.assertEqual(rows["Alone"]["affected_test_targets"], [])
        self.assertEqual(rows["Alone"]["affected_swift_files"], 1)

    def test_forward_build_closures_count_shared_dependencies_once(self):
        graph = {"targets": {
            "Tool": {"kind": "executable", "path": "Sources/Tool", "targets": []},
            "Gen": {"kind": "plugin", "path": "Plugins/Gen", "targets": ["Tool"]},
            "Wire": {"kind": "regular", "path": "Sources/Wire", "targets": []},
            "FFI": {"kind": "system", "path": "Sources/FFI", "targets": []},
            "Daemon": {"kind": "regular", "path": "Sources/Daemon", "targets": ["Wire", "Gen", "FFI"],
                       "packages": ["external-local"]},
            "App": {"kind": "regular", "path": "Sources/App", "targets": ["Wire", "Daemon"]},
            "DaemonTests": {"kind": "test", "path": "Tests/DaemonTests", "targets": ["App", "Daemon"]},
            "WireTests": {"kind": "test", "path": "Tests/WireTests", "targets": ["Wire"]},
        }}
        files = ["Sources/Tool/tool.swift", "Plugins/Gen/plugin.swift", "Sources/Wire/wire.swift",
                 "Sources/Daemon/daemon.swift", "Sources/App/app.swift", "Tests/DaemonTests/test.swift",
                 "Tests/WireTests/test.swift", "Sources/FFI/header.h"]
        rows = load_graph_module().change_matrix(graph, files + files)["test_build_closures"]
        self.assertEqual(rows["DaemonTests"]["total_tracked_swift_files"], 6)
        self.assertEqual(rows["DaemonTests"]["production_and_tool_swift_files"], 4)
        self.assertEqual(rows["DaemonTests"]["plugin_swift_files"], 1)
        self.assertEqual(rows["DaemonTests"]["test_swift_files"], 1)
        self.assertIn("FFI", rows["DaemonTests"]["local_targets"])
        self.assertEqual(rows["DaemonTests"]["local_packages"], ["external-local"])
        self.assertEqual(rows["WireTests"]["local_targets"], ["Wire", "WireTests"])
        self.assertEqual(rows["WireTests"]["total_tracked_swift_files"], 2)
        self.assertEqual(load_graph_module().change_matrix({"targets": {}}, [])["test_build_closures"], {})

    def test_missing_dependency_or_cycle_refuses_simulation(self):
        module = load_graph_module()
        for edges, message in [({"A": ["B"], "B": ["A"]}, "cycle"),
                               ({"A": ["B"]}, "missing dependency B")]:
            with self.subTest(edges=edges):
                graph = {"targets": {name: {"kind": "regular", "path": "Sources/" + name, "targets": deps}
                                     for name, deps in edges.items()}}
                with self.assertRaisesRegex(ValueError, message):
                    module.change_matrix(graph, [])

    def test_empty_graph(self):
        self.assertEqual(load_graph_module().change_matrix({"targets": {}}, [])["cases"], [])




class ImpactConsistencyCase(unittest.TestCase):
    def test_tool_reaches_consumer_through_plugin(self):
        graph = {"targets": {
            "Tool": {"kind": "executable", "path": "Sources/Tool", "targets": []},
            "Gen": {"kind": "plugin", "path": "Plugins/Gen", "targets": ["Tool"]},
            "Core": {"kind": "regular", "path": "Sources/Core", "targets": ["Gen"]},
            "App": {"kind": "regular", "path": "Sources/App", "targets": ["Core"]},
            "Tests": {"kind": "test", "path": "Tests/Tests", "targets": ["App", "Core"]},
            "Alone": {"kind": "regular", "path": "Sources/Alone", "targets": []},
        }}
        files = ["Sources/Tool/tool.swift", "Plugins/Gen/plugin.swift", "Sources/Core/core.swift",
                 "Sources/App/app.swift", "Tests/Tests/test.swift", "Sources/Alone/alone.swift"]
        module = load_graph_module()
        reach = {row["target"]: row for row in module.source_reach(graph, files)["targets"]}
        matrix = {row["changed_target"]: row for row in module.change_matrix(graph, files)["cases"]}
        self.assertEqual(reach["Tool"]["reachable_targets"], ["App", "Core", "Tool"])
        self.assertEqual(reach["Tool"]["reachable_swift_files"], 3)
        self.assertEqual(reach["Tool"]["direct_dependents"], [])
        self.assertEqual(matrix["Tool"]["affected_test_targets"], ["Tests"])
        for name, row in reach.items():
            self.assertEqual(row["reachable_targets"], matrix[name]["affected_buildable_targets"])
            self.assertEqual(row["reachable_swift_files"], matrix[name]["affected_swift_files"])

    def test_both_reports_reject_malformed_graphs(self):
        module = load_graph_module()
        for report in (module.source_reach, module.change_matrix):
            for edges, message in [({"A": ["B"], "B": ["A"]}, "cycle"),
                                   ({"A": ["B"]}, "missing dependency B")]:
                with self.subTest(report=report, edges=edges):
                    graph = {"targets": {name: {"kind": "regular", "path": "Sources/" + name, "targets": deps}
                                         for name, deps in edges.items()}}
                    with self.assertRaisesRegex(ValueError, message):
                        report(graph, [])




class PartitionReportCase(unittest.TestCase):
    def setUp(self):
        self.graph = {"targets": {
            "Core": {"kind": "regular", "path": "Sources/Core", "targets": []},
            "App": {"kind": "regular", "path": "Sources/App", "targets": ["Core"]},
            "CoreTests": {"kind": "test", "path": "Tests/CoreTests", "targets": ["Core"]},
            "Other": {"kind": "regular", "path": "Sources/Other", "targets": []},
        }}
        self.files = ["Sources/Core/leaf/a.swift", "Sources/Core/leaf/b.swift", "Sources/Core/c.swift",
                      "Sources/App/app.swift", "Tests/CoreTests/test.swift", "Sources/Other/x.swift", "Package.swift"]
        self.plan = {
            "targets": {"Leaf": {"kind": "regular", "path": "Sources/Leaf", "targets": []},
                        "Core": {"targets": ["Leaf"]}},
            "moves": {"Sources/Core/leaf/": "Sources/Leaf/"},
            "edits": [{"paths": ["Sources/Core/c.swift"], "weight": 5},
                      {"paths": ["Sources/Core/leaf/a.swift", "Sources/Core/c.swift"]},
                      {"paths": ["Sources/Other/x.swift"], "weight": 2}],
        }

    def report(self):
        return load_graph_module().partition_report(self.graph, self.files, self.plan)

    def test_weighted_partition_and_multi_file_deduplication(self):
        report = self.report()
        self.assertEqual(report["total_weight"], 8)
        self.assertEqual(report["weighted_swift_files_before"], 26)
        self.assertEqual(report["weighted_swift_files_after"], 16)
        self.assertEqual(report["weighted_swift_files_saved"], 10)
        self.assertEqual(report["cases"][1]["after"]["swift_files"], 4)
        self.assertEqual(report["cases"][1]["after"]["test_targets"], ["CoreTests"])
        self.assertEqual(self.graph["targets"]["Core"]["targets"], [])

    def test_invalid_plans_refused(self):
        for update, message in [({"moves": {"Sources/Core/leaf/": "Sources/App/", "Sources/Core/leaf/a.swift": "Sources/Other/a.swift"}}, "overlapping moves"),
                                ({"moves": {"Sources/Core/c.swift": "Sources/App/app.swift"}}, "collide"),
                                ({"moves": {"Sources/Missing/": "Sources/Leaf/"}}, "matches no tracked"),
                                ({"moves": {"Sources/Core/leaf/": "../Elsewhere/"}}, "invalid move"),
                                ({"moves": {"Sources/Core/leaf/": "Sources/Unknown/"}}, "unowned"),
                                ({"moves": {"Sources/Core/leaf/": "Tests/CoreTests/"}}, "kind changed"),
                                ({"targets": {"Core": {"targets": ["App"]}}}, "cycle"),
                                ({"edits": [{"paths": ["Package.swift"]}]}, "unowned source"),
                                ({"edits": [{"paths": ["Sources/Core/c.swift"], "weight": 0}]}, "positive integer"),
                                ({"edits": []}, "at least one")]:
            with self.subTest(message=message), self.assertRaisesRegex(ValueError, message):
                load_graph_module().partition_report(self.graph, self.files, {**self.plan, **update})

    def test_direct_consumers_can_narrow_test_reach(self):
        self.plan["targets"]["Core"] = {"targets": []}
        self.plan["targets"]["App"] = {"targets": ["Core", "Leaf"]}
        self.plan["edits"] = [{"paths": ["Sources/Core/leaf/a.swift"]}]
        row = self.report()["cases"][0]
        self.assertEqual(row["before"]["test_targets"], ["CoreTests"])
        self.assertEqual(row["after"]["test_targets"], [])
        self.assertEqual(row["after"]["swift_files"], 3)

    def test_partition_reports_test_dependency_reductions_and_new_suites(self):
        self.plan["targets"]["Core"] = {"targets": []}
        self.plan["targets"]["CoreTests"] = {"targets": ["Leaf"]}
        self.plan["targets"]["LeafTests"] = {"kind": "test", "path": "Tests/LeafTests", "targets": ["Leaf"]}
        self.plan["edits"] = [{"paths": ["Sources/Core/leaf/a.swift"]}]
        rows = self.report()["test_build_closure_changes"]
        self.assertEqual(set(rows), {"CoreTests", "LeafTests"})
        self.assertEqual(rows["CoreTests"]["before"]["local_targets"], ["Core", "CoreTests"])
        self.assertEqual(rows["CoreTests"]["before"]["total_tracked_swift_files"], 4)
        self.assertEqual(rows["CoreTests"]["after"]["local_targets"], ["CoreTests", "Leaf"])
        self.assertEqual(rows["CoreTests"]["after"]["total_tracked_swift_files"], 3)
        self.assertIsNone(rows["LeafTests"]["before"])
        self.assertEqual(rows["LeafTests"]["after"]["local_targets"], ["Leaf", "LeafTests"])
        self.assertEqual(rows["LeafTests"]["after"]["total_tracked_swift_files"], 2)

    def test_overlap_is_ambiguous(self):
        self.plan["targets"]["Leaf"]["path"] = "Sources/Core/leaf"
        self.plan["moves"] = {}
        with self.assertRaisesRegex(ValueError, "ambiguous source ownership"):
            self.report()



def _usable_cpus() -> int:
    try:
        return len(os.sched_getaffinity(0))
    except (AttributeError, OSError):
        return os.cpu_count() or 1


_FORK_RESULTS: dict[tuple[str, str], tuple[str, str] | None] = {}
_FORK_CLASSES: dict[str, type[unittest.TestCase]] = {}


def _fork_case(fn):
    @functools.wraps(fn)
    def wrapper(self):
        if getattr(self, "_running_in_pool", False):
            return fn(self)
        key = (type(self).__name__, fn.__name__)
        if key not in _FORK_RESULTS:
            return fn(self)
        outcome = _FORK_RESULTS[key]
        if outcome is not None:
            kind, detail = outcome
            if kind == "skip":
                self.skipTest(detail)
            self.fail(detail)

    wrapper._is_fork_case = True
    return wrapper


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


def _run_cases_in_fork_pool(*classes: type[unittest.TestCase]) -> None:
    if sys.platform == "win32" or threading.active_count() != 1:
        return
    if getattr(sys.modules.get(__name__), "_run_fork_case", None) is not _run_fork_case:
        return
    items = []
    for cls in classes:
        _FORK_CLASSES[cls.__name__] = cls
        for name, val in vars(cls).items():
            if getattr(val, "_is_fork_case", False) and (cls.__name__, name) not in _FORK_RESULTS:
                items.append((cls.__name__, name))
    if len(items) < 2:
        return
    workers = min(len(items), _usable_cpus())
    if workers < 2:
        return
    try:
        ctx = multiprocessing.get_context("fork")
    except ValueError:
        return
    try:
        pool = ctx.Pool(processes=workers)
    except (OSError, ValueError):
        return
    try:
        results = pool.map(_run_fork_case, items)
        pool.close()
        pool.join()
    except BaseException:
        pool.terminate()
        pool.join()
        raise
    for key, outcome in results:
        _FORK_RESULTS[key] = outcome


class HistoryEditSetsCase(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        _run_cases_in_fork_pool(cls)

    def setUp(self):
        if not getattr(self, "_running_in_pool", False) and (type(self).__name__, self._testMethodName) in _FORK_RESULTS:
            return
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        self.git("init", "-q")
        self.git("config", "user.name", "Fixture")
        self.git("config", "user.email", "fixture@example.invalid")
        self.graph = {"targets": {"Core": {"path": "Package/Sources/Core"}}}
        self.a = "Package/Sources/Core/a space.swift"
        self.b = "Package/Sources/Core/b.swift"
        self.old = "Package/Sources/Core/old.swift"
        self.note = "Package/Package.swift"
        self.doc = "Package/README.md"
        self.write(self.a, "a")
        self.write(self.b, "b")
        self.write(self.old, "old")
        self.commit("base")
        self.base = self.git("rev-parse", "HEAD").strip()

    def git(self, *args):
        return subprocess.run(["git", *args], cwd=self.root, check=True, capture_output=True, text=True, timeout=60).stdout

    def write(self, path, content):
        p = self.root / path
        p.parent.mkdir(parents=True, exist_ok=True)
        p.write_text(content)

    def commit(self, message):
        self.git("add", "-A")
        self.git("commit", "-qm", message)

    @_fork_case
    def test_actual_git_history_groups_edits_and_reports_omissions(self):
        self.write(self.a, "a1")
        self.write(self.b, "b1")
        self.commit("both")
        self.write(self.a, "a2")
        self.write(self.b, "b2")
        self.write(self.doc, "doc")
        self.commit("both with non-swift input")
        (self.root / self.old).unlink()
        self.write(self.a, "a3")
        self.commit("one edit and deleted historical source")
        self.write(self.note, "manifest only")
        self.commit("unowned Swift")
        edits, stats = load_graph_module().history_edit_sets(self.graph, [self.a, self.b, self.note], self.base + "..HEAD",
                                         self.root, "Package")
        self.assertEqual(edits, [{"paths": [self.a], "weight": 1}, {"paths": [self.a, self.b], "weight": 2}])
        self.assertEqual(stats["package_commits"], 4)
        self.assertEqual(stats["retained_commits"], 3)
        self.assertEqual(stats["partially_projected_commits"], 2)
        self.assertEqual(stats["omitted_swift_path_occurrences"], 2)
        self.assertEqual(stats["omitted_non_swift_path_occurrences"], 1)

    @_fork_case
    def test_first_parent_merge_counts_landed_edit_once(self):
        main = self.git("branch", "--show-current").strip()
        self.git("checkout", "-qb", "side")
        self.write(self.a, "side change")
        self.commit("side")
        self.git("checkout", "-q", main)
        self.write(self.b, "main change")
        self.commit("main")
        self.git("merge", "--no-ff", "-qm", "merge side", "side")
        edits, stats = load_graph_module().history_edit_sets(self.graph, [self.a, self.b, self.old], self.base + "..HEAD",
                                         self.root, "Package")
        self.assertEqual(edits, [{"paths": [self.a], "weight": 1}, {"paths": [self.b], "weight": 1}])
        self.assertEqual(stats["retained_commits"], 2)

    @_fork_case
    def test_empty_and_invalid_ranges(self):
        edits, stats = load_graph_module().history_edit_sets(self.graph, [self.a], self.base + "..HEAD", self.root, "Package")
        self.assertEqual(edits, [])
        self.assertEqual(stats["package_commits"], 0)
        for invalid in ("HEAD", "..HEAD", "HEAD...HEAD", "HEAD.."):
            with self.subTest(invalid=invalid), self.assertRaisesRegex(ValueError, "explicit BASE..TIP"):
                load_graph_module().history_edit_sets(self.graph, [self.a], invalid, self.root, "Package")


class LocalPackageDumpedInAnotherCheckoutCase(unittest.TestCase):
    """A dump made in another checkout still names this checkout's local packages."""

    def setUp(self):
        self.graph = load_graph_module()
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name).resolve()
        self.package = self.root / "Packages" / "macOS" / "CmuxNext"
        self.package.mkdir(parents=True)
        for local in ("Packages/Shared/CmuxTheme", "Packages/macOS/CmuxUpdater"):
            (self.root / local).mkdir(parents=True)
            (self.root / local / "Package.swift").write_text("// swift-tools-version:6.0\n", encoding="utf-8")
        for name, value in (("ROOT", self.root), ("PACKAGE", self.package)):
            patcher = mock.patch.object(self.graph, name, value)
            patcher.start()
            self.addCleanup(patcher.stop)

    @staticmethod
    def manifest(*paths: str) -> dict:
        return {
            "dependencies": [{"fileSystem": [{"identity": Path(p).name.lower(), "path": p}]} for p in paths],
            "targets": [{"name": "Design", "type": "regular",
                         "dependencies": [{"product": ["CmuxTheme", "CmuxTheme", None, None]}]}],
        }

    def test_a_package_dumped_under_another_checkout_is_this_checkouts(self):
        manifest = self.manifest("/home/runner/_work/cmux/cmux/Packages/Shared/CmuxTheme",
                                 str(self.root / "Packages/macOS/CmuxUpdater"))
        self.assertEqual(self.graph.local_packages(manifest), {
            "CmuxTheme": "Packages/Shared/CmuxTheme", "CmuxUpdater": "Packages/macOS/CmuxUpdater"})
        self.assertEqual(self.graph.build_graph(manifest)["targets"]["Design"]["packages"], ["CmuxTheme"])

    def test_a_package_in_no_directory_of_this_checkout_writes_nothing(self):
        with self.assertRaisesRegex(SystemExit, "/elsewhere/Vendor/NotHere"):
            self.graph.local_packages(self.manifest("/elsewhere/Vendor/NotHere"))


if __name__ == "__main__":
    sys.exit(unittest.main())
