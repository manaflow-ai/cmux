#!/usr/bin/env python3
"""scripts/ci/affected_tests.py: the fleet steps `cmux-ci test --affected` runs for a change.

Runs against this checkout's own tree (the maps are derived from it), with explicit
changed paths, and needs only git and python3 (no cargo, swift or bun).
"""
from __future__ import annotations

import json
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts" / "ci"))
import affected_tests  # noqa: E402

BASE = "a" * 40
HEAD = "b" * 40


def plan(files, everything=False, shards=4):
    return affected_tests.plan(ROOT, BASE, HEAD, files, shards, everything)


def names(result):
    return [u["name"] for u in result["units"]]


class AffectedTests(unittest.TestCase):
    def test_rust_change_sends_the_affected_scope_with_shards(self):
        result = plan(["cmux-tui/crates/cmux-config/src/lib.rs"])
        self.assertFalse(result["all"], result["reasons"])
        rust = [u for u in result["units"] if u["kind"] == "rust"]
        self.assertEqual(len(rust), 1)
        argv = rust[0]["argv"]
        self.assertIn(f"--arg=@affected={BASE}", argv)
        self.assertIn("--arg=test", argv)
        self.assertEqual(argv[argv.index("--os") + 1], "linux")
        self.assertEqual(argv[argv.index("--shards") + 1], "4")
        self.assertEqual(argv[argv.index("--ref") + 1], HEAD)

    def test_one_shard_sends_no_shards_flag(self):
        units = plan(["cmux-tui/crates/cmux-config/src/lib.rs"], shards=1)["units"]
        argv = next(u for u in units if u["kind"] == "rust")["argv"]
        self.assertNotIn("--shards", argv)

    def test_docs_run_the_guards_and_the_rust_step(self):
        # A cmux-tui-core test walks the whole tree (cargo_affected.py maps "." to it), so the Rust
        # step goes with every change and picks the crates itself.
        result = plan(["plans/cmux-next/STATUS.md"])
        self.assertFalse(result["all"])
        self.assertEqual(names(result)[:2], ["guards", "rust"])
        # Plus the Cargo workspaces rust-workspaces.yml plans for it (they use that crate by path).
        self.assertEqual({u["why"] for u in result["units"][2:]},
                         {f"{w}/Cargo.toml" for w in affected_tests.rust_workspaces(ROOT, ["plans/cmux-next/STATUS.md"])})

    def test_nothing_changed_runs_nothing(self):
        self.assertEqual(plan([])["units"], [])

    def test_a_doc_a_python_test_names_selects_it(self):
        # tests/test_base_red_excuse.py reads plans/cmux-next/rust-panic-free.md.
        argv = [a for u in plan(["plans/cmux-next/rust-panic-free.md"])["units"] for a in u["argv"]]
        self.assertIn("tests/test_base_red_excuse.py", argv)

    def test_every_code_change_runs_the_guards_it_reaches(self):
        # Guards such as the short-timeout ratchet read every file and always run; the rest run when the
        # change reaches their inputs (run_ci_guards.py --affected from the plan's base).
        for path in ("cmux-tui/crates/cmux-config/src/lib.rs", "webviews/src/agent-session/acpmux/App.tsx"):
            with self.subTest(path=path):
                guards = [u for u in plan([path])["units"] if u["kind"] == "guards"]
                self.assertEqual(len(guards), 1)
                argv = guards[0]["argv"]
                self.assertIn(affected_tests.GUARDS_SCRIPT, argv)
                self.assertIn("--all", argv)
                self.assertEqual(argv[argv.index("--affected") + 1], BASE)
        self.assertTrue(affected_tests.guard_tests(ROOT))

    def test_an_everything_plan_runs_every_guard_step(self):
        guards = [u for u in plan(["scripts/ci/guards-local.sh"])["units"] if u["kind"] == "guards"]
        self.assertEqual(len(guards), 1)
        self.assertNotIn("--affected", guards[0]["argv"])

    def test_webviews_source_change_runs_every_web_test_with_the_browser_lane(self):
        # Browser and gallery tests load the whole app through vite, not through imports.
        web = [u for u in plan(["webviews/src/agent-session/acpmux/App.tsx"])["units"] if u["kind"] == "web"]
        self.assertEqual(len(web), 1)
        self.assertIn("CMUX_BROWSER_TESTS=1", web[0]["argv"])
        self.assertFalse(any(a.startswith("CMUX_WEB_TEST_FILES=") for a in web[0]["argv"]))

    def test_web_lists_stay_within_the_controllers_bound(self):
        files = [t for t in affected_tests.web_tests(ROOT) if affected_tests.WEB_FILE_OK.match(t)][:200]
        p = affected_tests.Planner(ROOT, BASE, HEAD, 2)
        p.web(files)
        sent = []
        for u in p.units:
            env = next(a for a in u["argv"] if a.startswith("CMUX_WEB_TEST_FILES="))
            part = env.split("=", 1)[1].splitlines()
            self.assertLessEqual(len(part), affected_tests.WEB_FILES_PER_STEP)
            self.assertTrue(all(affected_tests.WEB_FILE_OK.match(f) for f in part))
            sent += part
        self.assertEqual(sorted(sent), sorted(files))
        self.assertEqual(len({u["name"] for u in p.units}), len(p.units))

    def test_unit_keys_change_with_the_request(self):
        a = affected_tests.plan(ROOT, BASE, HEAD, ["cmux-tui/crates/cmux-config/src/lib.rs"], 4, False)
        b = affected_tests.plan(ROOT, "c" * 40, HEAD, ["cmux-tui/crates/cmux-config/src/lib.rs"], 2, False)
        key = lambda r: next(u["argv"][u["argv"].index("--key") + 1] for u in r["units"] if u["kind"] == "rust")
        self.assertNotEqual(key(a), key(b))

    def test_a_cmux_tui_tree_input_outside_cmux_tui_sends_the_rust_step(self):
        self.assertIn("rust", names(plan(["scripts/ci/macos_stubs.py"])))

    def test_a_skill_a_crate_embeds_sends_the_rust_step(self):
        # acpmux include_str!s skills/cmux-computer-use/SKILL.md.
        self.assertIn("rust", names(plan(["skills/cmux-computer-use/SKILL.md"])))

    def test_a_file_outside_cmux_tui_a_crate_reads_sends_the_rust_step(self):
        # cmux-tui crates read these by "../" path; the planner used to skip Rust for every path
        # under Packages/, webviews/, plans/ and docs/.
        for path in ("plans/cmux-next/action-surfaces.json",
                     "Packages/macOS/CmuxNext/Tests/CmuxNextSidebarTests/Fixtures/sidebar-layout-cases.json",
                     "docs/remote-agents-and-cloud.md"):
            self.assertIn("rust", names(plan([path])), path)

    def test_no_merge_base_runs_everything(self):
        out = subprocess.run([sys.executable, str(ROOT / "scripts/ci/affected_tests.py"), "--base", "no-such-ref-zz", "--head", "HEAD",
                              "--files", "cmux-tui/AGENTS.md"], cwd=ROOT, check=True, capture_output=True, text=True).stdout
        data = json.loads(out)
        self.assertTrue(data["all"])
        self.assertIn("no merge base", data["reasons"][0])

    def test_an_unmapped_webviews_file_runs_every_web_test_not_every_suite(self):
        result = plan(["webviews/scripts/" + "zz-unmapped-baseline.jsonl"])
        self.assertFalse(result["all"], result["reasons"])
        web = [u for u in result["units"] if u["kind"] == "web"]
        self.assertEqual(len(web), 1)
        self.assertFalse(any(a.startswith("CMUX_WEB_TEST_FILES=") for a in web[0]["argv"]))

    def test_unit_names_are_unique_and_web_plans_take_the_web_workflows_python_tests(self):
        for files in (["webviews/src/agent-session/acpmux/App.tsx"], ["cmux-tui/crates/cmux-config/src/lib.rs"], []):
            with self.subTest(files=files):
                result = plan(files, everything=not files)
                self.assertEqual(len(names(result)), len(set(names(result))))
        result = plan(["webviews/src/agent-session/acpmux/App.tsx"])
        # A Cargo workspace root (scripts/journeys/tui-kit/rust) runs through rust-workspaces.py, as its workflow does.
        argv = [a for u in result["units"] if affected_tests.RUST_WORKSPACES not in u["argv"] for a in u["argv"]]
        listed = [n["what"] for n in result["not_run"]]
        for test in affected_tests.web_workflow_python_tests(ROOT):
            self.assertTrue(test in argv or test in listed, test)  # on the lane, or left to the web workflow

    def test_no_empty_web_unit(self):
        for u in plan(["plans/cmux-next/actions.md"])["units"]:
            for a in u["argv"]:
                self.assertNotEqual(a, "CMUX_WEB_TEST_FILES=")

    def test_a_plans_file_a_swift_test_reads_selects_that_target(self):
        # ActionSurfaceParityTests reads plans/cmux-next/actions.md by path.
        swift = [u for u in plan(["plans/cmux-next/actions.md"])["units"] if u["kind"] == "swift"]
        self.assertTrue(any("--arg=CmuxNextActionsTests" in ",".join(u["argv"]) or
                            any("CmuxNextActionsTests" in a for a in u["argv"]) for u in swift), swift)

    def test_unmapped_path_runs_everything(self):
        # Built at run time, so no test file (this one included) names the path.
        result = plan(["/".join(("zz-unmapped", "nothing", "names" + "-this.bin"))])
        self.assertTrue(result["all"])
        self.assertTrue(any("no rule maps it" in r for r in result["reasons"]), result["reasons"])
        self.assertIn("rust", names(result))
        rust = next(u for u in result["units"] if u["kind"] == "rust")
        self.assertNotIn(f"--arg=@affected={BASE}", rust["argv"])

    def test_a_change_to_the_planner_runs_everything(self):
        for path in ("scripts/ci/affected_tests.py", "scripts/ci/cargo_affected.py", "scripts/ci/cmux-tui-rust-check.sh"):
            with self.subTest(path=path):
                self.assertTrue(plan([path])["all"])

    def test_all_is_every_suite(self):
        result = plan([], everything=True)
        self.assertEqual(result["reasons"], ["--all"])
        kinds = {u["kind"] for u in result["units"]}
        self.assertTrue({"rust", "swift", "web", "python"} <= kinds, kinds)
        swift = [u for u in result["units"] if u["kind"] == "swift"]
        cmux_next = [u for u in swift if "--arg=Packages/macOS/CmuxNext" in u["argv"]]
        listed = {t for u in cmux_next for t in u["argv"][-1].removeprefix("--arg=").split(",")}
        self.assertEqual(listed, set(affected_tests.swift_test_targets(ROOT, "Packages/macOS/CmuxNext")))

    def test_the_every_suite_plan_runs_every_cargo_workspace_beside_cmux_tui(self):
        # It once listed no native unit at all (an absolute path never starts with "Native/") and
        # never the rust-workspaces.yml workspaces (cmux-next-ios/rust, the cloud server, ...).
        result = plan([], everything=True)
        whys = {u["why"] for u in result["units"] if u["kind"] == "native"}
        self.assertIn("Native/OptChat/optchat-chief/Cargo.toml", whys)
        self.assertIn("cmux-next-ios/rust/Cargo.toml", whys)
        self.assertIn("native-optchat-chief", names(result))  # its macOS step mode, not a plain cargo test

    def test_a_cmux_tui_crate_runs_the_workspaces_that_use_it_by_path(self):
        # optchat-chief depends on cmux-tui/crates/cmux-chief by path: a change there can break it.
        manifest = (ROOT / "Native/OptChat/optchat-chief/Cargo.toml").read_text()
        self.assertIn("cmux-tui/crates/cmux-chief", manifest)
        result = plan(["cmux-tui/crates/cmux-chief/src/lib.rs"])
        self.assertFalse(result["all"])
        self.assertIn("rust", names(result))
        self.assertIn("native-optchat-chief", names(result))

    def test_a_file_in_a_cargo_workspace_runs_that_workspace_not_every_suite(self):
        result = plan(["cmux-next-ios/rust/crates/cmux-mobile-host/src/activity.rs"])
        self.assertFalse(result["all"], result["reasons"])
        unit = next(u for u in result["units"] if u["name"] == "workspace-cmux-next-ios-rust")
        self.assertEqual(unit["argv"][-3:], [affected_tests.RUST_WORKSPACES, "run", "cmux-next-ios/rust"])

    def test_web_app_tests_run_on_a_web_change_and_on_a_path_they_read(self):
        # A replay of base reds (tap history since 2026-10-25) found 10 of 10 web/ reds in no plan:
        # next-docs.test.ts and docs-shortcuts.test.ts read the action catalog outside web/.
        self.assertIn("web-app-1of4", names(plan(["web/app/page.tsx"])))
        native_token = plan(["web/app/api/native/token/handler.ts"])
        self.assertFalse(native_token["all"], native_token["reasons"])
        self.assertIn("web-app-1of4", names(native_token))
        self.assertIn("web-app-1of4", names(plan(["plans/cmux-next/action-surfaces.json"])))
        catalog = "Packages/macOS/CmuxNext/Sources/CmuxNextActions/NewTabActions.xcstrings"
        self.assertTrue(any(n.startswith("web-app") for n in names(plan([catalog]))))
        self.assertIn("web-app-4of4", names(plan([], everything=True)))
        # acpmux is no negative: vm-cmux-tui.test.ts reads its cli/hosts.rs.
        self.assertFalse(any(n.startswith("web-app") for n in names(plan(["cmux-tui/crates/ghostty-vt/src/alternate_replay_tests.rs"]))))

    def test_too_many_paths_runs_everything(self):
        files = [f"cmux-tui/AGENTS-{i}.md" for i in range(affected_tests.MAX_FILES + 1)]
        self.assertTrue(plan(files)["all"])

    def test_changed_python_test_runs_itself_on_the_linux_lane(self):
        result = plan(["tests/test_short_timeout_guard.py"])
        py = [u for u in result["units"] if u["kind"] == "python" and u["name"] == "python"]
        self.assertEqual(len(py), 1)
        argv = py[0]["argv"]
        self.assertEqual(argv[:4], ["test", "--setup", "none", "--"])
        self.assertIn("tests/test_short_timeout_guard.py", argv)
        self.assertEqual(argv[argv.index("--lane") + 1], "linux-guard")

    def test_python_on_a_macos_lane_is_listed_not_dropped(self):
        lanes = affected_tests.python_lane_tests(ROOT)
        mac = sorted(p for p, lane in lanes.items() if lane.startswith("macos-"))
        self.assertTrue(mac)
        result = plan([mac[0]])
        self.assertIn(mac[0], [n["what"] for n in result["not_run"]])

    def test_webviews_source_runs_the_tests_that_import_it(self):
        # A file the controller can list (scripts/**.test.mjs sorts first and runs only in the whole lane).
        tests = [t for t in affected_tests.web_tests(ROOT) if affected_tests.WEB_FILE_OK.match(t)]
        self.assertTrue(tests)
        target = "webviews/" + tests[0]
        result = plan([target])
        web = [u for u in result["units"] if u["kind"] == "web"]
        self.assertTrue(web)
        files = "\n".join(arg for u in web for arg in u["argv"] if arg.startswith("CMUX_WEB_TEST_FILES="))
        self.assertIn(tests[0], files)

    def test_a_deferred_swift_selection_keeps_every_dependent_package(self):
        # The CmuxNext manifest defers focused_tests' Swift selection (it comes back empty); the
        # CmuxVNC change still reaches CmuxScreenKit and CmuxRemote, whose suites must run.
        files = ["Packages/macOS/CmuxNext/Package.swift", "Packages/Shared/CmuxVNC/Sources/CmuxVNC/Client/VNCClient.swift"]
        result = plan(files)
        self.assertFalse(result["all"], result["reasons"])
        selected = {}
        for unit in result["units"]:
            if unit["kind"] == "swift":
                _, package, targets = unit["argv"][-3:]
                selected.setdefault(package[len("--arg="):], set()).update(targets[len("--arg="):].split(","))
        for package in affected_tests.swift_packages(ROOT):
            self.assertEqual(selected.get(package, set()), set(affected_tests.swift_test_targets(ROOT, package)), package)

    def test_a_capped_environment_does_not_truncate_the_swift_selection(self):
        out = subprocess.run([sys.executable, "-c", "import sys, os; sys.path.insert(0, 'scripts/ci'); import affected_tests, focused_tests; "
                              "print(focused_tests.SWIFT_CAP, focused_tests.WEB_CAP)"],
                             cwd=ROOT, env={**os.environ, "FOCUSED_SWIFT_CAP": "8", "FOCUSED_WEB_CAP": "8"},
                             check=True, capture_output=True, text=True).stdout.split()
        self.assertEqual(out, ["100000", "100000"])

    def test_a_script_selects_the_tests_that_import_it_by_module_name(self):
        # Tests reach scripts/ci modules through sys.path and `import gh_expressions`, naming no
        # path; before the import edge a gh_expressions.py change selected 3 tests of 55.
        import focused_tests
        picked = {p["path"] for p in focused_tests.plan(ROOT, ["scripts/ci/gh_expressions.py"])["python"]}
        direct = "tests/test_ci_pr_runs_cancel_superseded.py"  # `import gh_expressions`
        self.assertNotIn("gh_expressions.py", (ROOT / direct).read_text())
        self.assertIn(direct, picked)
        # Transitively: test_cmux_next_route imports cmux_next_route, which imports gh_expressions.
        self.assertIn("gh_expressions", focused_tests.python_imports((ROOT / "scripts/ci/cmux_next_route.py").read_text()))
        self.assertIn("tests/test_cmux_next_route.py", picked)
        # A tests/ helper module the same way: `import blacksmith_linux_sizes`.
        helper = {p["path"] for p in focused_tests.plan(ROOT, ["tests/blacksmith_linux_sizes.py"])["python"]}
        importer = "tests/test_cmux_tui_artifacts_linux_runner_set.py"
        self.assertNotIn("blacksmith_linux_sizes.py", (ROOT / importer).read_text())
        self.assertIn(importer, helper)

    def test_a_tour_file_selects_the_test_that_loads_every_tour(self):
        # test_cmux_next_tour.py globs the tours folder and names no tour file. Without a route a
        # tour edit ran no load test: #47325 merged `"optional": true` (not a reason), and every
        # nightly media tour then failed its --check and recorded no clip (run 45180082844).
        import focused_tests
        tour = "scripts/cmux-next/media/tours/extension-toolbar-button.json"
        self.assertTrue((ROOT / tour).is_file())
        picked = {p["path"] for p in focused_tests.plan(ROOT, [tour])["python"]}
        self.assertIn("tests/test_cmux_next_tour.py", picked)

    def test_python_imports_reads_every_import_form(self):
        import focused_tests
        text = "import a.b, c as d\nfrom e import (f,\n    g)\nfrom h.i import j\n    import k\n"
        self.assertTrue({"a", "b", "c", "e", "f", "h", "i", "j", "k"} <= focused_tests.python_imports(text))

    def test_a_changed_scripts_tests_test_is_listed_for_its_workflow(self):
        # scripts/tests holds tests the lane registry does not list: listed, never dropped silently.
        test = "scripts/tests/test_pr_scoped_webviews_checks.py"
        self.assertIn(test, [n["what"] for n in plan([test])["not_run"]])

    def test_a_registry_change_runs_the_whole_linux_lane(self):
        result = plan(["tests/test-execution.d/ci.toml"])
        python = [u for u in result["units"] if u["kind"] == "python" and not u["name"].startswith("python-extra")]
        self.assertTrue(python, result["units"])
        self.assertTrue(all("--path" not in u["argv"] for u in python), python)

    def test_the_guard_runner_is_a_selection_input(self):
        self.assertTrue(plan(["scripts/ci/guards-local.sh"])["all"])

    def test_the_everything_plan_runs_no_unregistered_test(self):
        # Their workflows set up what they need: tests_v2 a built CLI and a socket, the CUA bench Bun.
        result = plan([], everything=True)
        # A Cargo workspace root (scripts/journeys/tui-kit/rust) runs through rust-workspaces.py, as its workflow does.
        argv = [a for u in result["units"] if affected_tests.RUST_WORKSPACES not in u["argv"] for a in u["argv"]]
        self.assertFalse([a for a in argv if a.startswith(("tests_v2/", "scripts/journeys/", "tests/automation-bench/"))])
        self.assertTrue(any("outside the lane registry" in n["what"] for n in result["not_run"]), result["not_run"])

    def test_a_changed_test_that_needs_an_app_is_listed_not_run(self):
        result = plan(["tests_v2/test_tmux_compat_matrix.py"])
        self.assertIn("tests_v2/test_tmux_compat_matrix.py", [n["what"] for n in result["not_run"]])
        self.assertFalse([u for u in result["units"] if "tests_v2/test_tmux_compat_matrix.py" in u["argv"]])

    def test_a_webviews_build_input_runs_every_web_test(self):
        # vite configs, package.json and the lockfile change every test, though no test imports them.
        for path in ("webviews/vite.config.gallery.ts", "webviews/package.json", "webviews/bun.lock"):
            with self.subTest(path=path):
                web = [u for u in plan([path])["units"] if u["kind"] == "web"]
                self.assertEqual(len(web), 1, web)
                self.assertFalse(any(a.startswith("CMUX_WEB_TEST_FILES=") for a in web[0]["argv"]))
                self.assertIn("CMUX_BROWSER_TESTS=1", web[0]["argv"])

    def test_swift_shards_split_targets_without_loss(self):
        targets = affected_tests.swift_test_targets(ROOT, "Packages/macOS/CmuxNext")
        parts = affected_tests.split(targets, 4)
        self.assertEqual(len(parts), 4)
        self.assertEqual(sorted(t for part in parts for t in part), targets)
        self.assertEqual(affected_tests.split(["a"], 4), [["a"]])

    def test_cli_prints_json(self):
        out = subprocess.run([sys.executable, str(ROOT / "scripts/ci/affected_tests.py"), "--base", "HEAD", "--head", "HEAD",
                              "--files", "plans/cmux-next/STATUS.md"], cwd=ROOT, check=True, capture_output=True, text=True).stdout
        data = json.loads(out)
        self.assertEqual([u["name"] for u in data["units"]][:2], ["guards", "rust"])
        self.assertEqual({u["kind"] for u in data["units"][2:]} - {"native"}, set())
        self.assertRegex(data["head"], r"^[0-9a-f]{40}$")


class Replay(unittest.TestCase):
    def setUp(self):
        import affected_tests_replay
        self.replay = affected_tests_replay

    def test_python_extra_selects_only_its_files(self):
        unit = {"kind": "python", "argv": ["test", "--setup", "none", "--", "bash", "-c", "s", "affected", "tests/test_a.py"]}
        sel = self.replay.selected({"all": False, "units": [unit]})
        self.assertEqual(sel["python"], {"tests/test_a.py"})

    def test_head_graph_reads_member_edges_from_the_manifests(self):
        graph = self.replay.head_graph("HEAD")
        self.assertIsNotNone(graph)
        self.assertIn("acpmux-build-id", graph["acpmux"])
        self.assertNotIn("anyhow", graph["acpmux"])  # an outside crate is no member edge

    def test_a_head_with_another_crate_graph_is_told_apart(self):
        graph = self.replay.head_graph("HEAD")
        ids = {name: f"{name} 0.0.0" for name in graph}
        meta = {"workspace_members": list(ids.values()),
                "packages": [{"id": ids[n], "name": n, "dependencies": [{"name": d} for d in sorted(deps)]}
                             for n, deps in graph.items()]}
        self.assertEqual(self.replay.meta_graph(meta), graph)
        edge = next(p for p in meta["packages"] if p["dependencies"])
        edge["dependencies"].pop()  # metadata from a commit before an edge was added
        self.assertNotEqual(self.replay.meta_graph(meta), graph)
        meta["packages"].append({"id": "new 0.0.0", "name": "new", "dependencies": []})
        meta["workspace_members"].append("new 0.0.0")  # or before a crate was removed
        self.assertNotIn("new", graph)
        self.assertIn("new", self.replay.meta_graph(meta))

    def test_a_rust_workspaces_job_is_judged_by_its_workspace_unit(self):
        f = {"workflow": "rust-workspaces.yml", "job": "cmux-next-ios/rust", "kind": "rust", "test": "cmux-mobile-host"}
        self.assertEqual(self.replay.rust_workspace_job(f), "cmux-next-ios/rust")
        self.assertEqual(self.replay.rust_workspace_job({**f, "job": "rust workspaces"}), "")
        self.assertEqual(self.replay.rust_workspace_job({**f, "workflow": "cmux-tui-spec.yml"}), "")
        unit = {"kind": "native", "why": "cmux-next-ios/rust/Cargo.toml", "argv": []}
        self.assertEqual(self.replay.selected({"all": True, "units": [unit]})["native"], {"cmux-next-ios/rust/Cargo.toml"})

    def test_a_tap_regression_is_a_pass_then_two_fails_and_names_its_candidates(self):
        order = ["c0", "c1", "c2", "c3", "c4", "c5"]
        ev = lambda **o: {sha: {"outcome": out} for sha, out in o.items()}  # noqa: E731
        rows = [
            {"workflow": "w", "job": "j", "test": "red", "events": ev(c0="pass", c3="fail", c4="fail")},
            {"workflow": "w", "job": "j", "test": "flake", "events": ev(c0="pass", c1="fail", c2="pass")},
            {"workflow": "w", "job": "j", "test": "unconfirmed", "events": ev(c0="pass", c5="fail")},
            {"workflow": "w", "job": "j", "test": "off-base", "events": ev(x="pass", c1="fail", c2="fail")},
        ]
        found = self.replay.tap_regressions(rows, order)
        self.assertEqual([(r["test"], r["candidates"]) for r in found], [("red", ["c1", "c2", "c3"])])

    def test_tap_rows_map_to_replay_kinds(self):
        kind = self.replay.tap_kind
        self.assertEqual(kind("cmux-next web", "react-apps-check", "test/a.test.ts > it works"), ("web", "test/a.test.ts"))
        self.assertEqual(kind("cmux-next web", "Web tests", "tests/b.test.ts > x"), ("web-app", "web/tests/b.test.ts"))
        self.assertEqual(kind("rust workspaces", "cmux-next-ios/rust", "t"), ("rust", "t"))
        self.assertEqual(kind("cmux-next guards", "tooling-tests", "test_x (__main__.C.test_x)"), ("python-name", "test_x"))

    def test_an_open_window_lists_runs_from_since(self):
        # `created=SINCE..9999` (the --until default) made GitHub answer total_count 0 for every
        # workflow; `>=SINCE` lists them (ci.yml: 0 vs 256 failed runs since 2026-11-17).
        self.assertEqual(self.replay.created_range("2026-11-17T00:00:00Z", "9999"), ">=2026-11-17T00:00:00Z")
        self.assertEqual(self.replay.created_range("2026-11-17T00:00:00Z", "2026-11-18T10:00:00Z"),
                         "2026-11-17T00:00:00Z..2026-11-18T10:00:00Z")

    def test_per_head_metadata_is_the_heads_own_graph_or_none(self):
        from unittest import mock
        with mock.patch.object(self.replay.shutil, "which", return_value=None):
            self.assertIsNone(self.replay.head_metadata(ROOT))  # no cargo: the verdict stays unknown
        if not self.replay.shutil.which("cargo"):
            self.skipTest("no cargo here")
        meta = self.replay.head_metadata(ROOT)
        self.assertEqual(self.replay.meta_graph(meta), self.replay.head_graph("HEAD"))

    def test_guard_runner_summary_names_each_red_guard(self):
        log = "##[group]Run x\nfailed: workflow-guard-tests / ci: Validate A; workflow-guard-tests / ci: Validate B\n"
        found = {(f["kind"], f["test"]) for f in self.replay.failures_in_log(log)}
        self.assertEqual(found, {("guard", "workflow-guard-tests / ci: Validate A"), ("guard", "workflow-guard-tests / ci: Validate B")})


class RustCheckAffectedScope(unittest.TestCase):
    SCRIPT = ROOT / "scripts/ci/cmux-tui-rust-check.sh"

    def run_script(self, *args):
        env = {**os.environ, "CMUX_CI_STEP_KEY": "unit-test"}
        return subprocess.run(["bash", str(self.SCRIPT), *args], cwd=ROOT, env=env, capture_output=True, text=True,
                              timeout=60)

    def test_refuses_a_short_base(self):
        result = self.run_script("test", "@affected=abc")
        self.assertEqual(result.returncode, 2, result.stderr)
        self.assertIn("40-hex", result.stderr)

    def test_refuses_another_mode(self):
        result = self.run_script("clippy", f"@affected={BASE}")
        self.assertEqual(result.returncode, 2, result.stderr)


class RustCheckPruneScope(unittest.TestCase):
    """prune_target lists the artifacts to keep with `cargo test --no-run`: in an affected run that
    listing takes the run's own crates, never --workspace (which would compile every skipped crate)."""

    def run_prune(self, scope):
        text = (ROOT / "scripts/ci/cmux-tui-rust-check.sh").read_text(encoding="utf-8")
        start = text.index("prune_target() {")
        body = text[start:text.index("\n}\n", text.index("\nPY\n", start)) + len("\n}\n")]
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp).resolve()
            target = root / ".build/cmux-tui-rust-target"
            (target / "debug/deps").mkdir(parents=True)
            log = root / "cargo-args"
            script = (f'cargo() {{ printf "%s\\n" "$*" >>"{log}"; }}\n{body}\n'
                      f'root="{root}"; fleet_target_helper=""; mode=test; CARGO_TARGET_DIR="{target}"; '
                      f'test_scope=({" ".join(scope)}); prune_target\n')
            subprocess.run(["bash", "-c", script], check=True, capture_output=True, text=True, timeout=60)
            return log.read_text().splitlines()

    def test_an_affected_run_lists_only_its_crates(self):
        calls = self.run_prune(["-p", "cmux-encode", "-p", "cmux-tui"])
        self.assertEqual(len(calls), 1, calls)
        self.assertTrue(calls[0].startswith("test -p cmux-encode -p cmux-tui --locked --no-run"), calls)
        self.assertNotIn("--workspace", calls[0])

    def test_a_whole_workspace_run_lists_the_workspace(self):
        calls = self.run_prune(["--workspace"])
        self.assertTrue(calls[0].startswith("test --workspace --locked --no-run"), calls)


class PythonLanePaths(unittest.TestCase):
    RUNNER = ROOT / "scripts/ci/run_python_test_lane.py"

    def test_path_limits_the_lane(self):
        out = subprocess.run([sys.executable, str(self.RUNNER), "--lane", "linux-guard", "--list",
                              "--path", "tests/test_short_timeout_guard.py"], cwd=ROOT, check=True,
                             capture_output=True, text=True).stdout.split()
        self.assertEqual(out, ["tests/test_short_timeout_guard.py"])

    def test_unknown_path_fails(self):
        result = subprocess.run([sys.executable, str(self.RUNNER), "--lane", "linux-guard", "--list",
                                 "--path", "tests/no_such_test.py"], cwd=ROOT, capture_output=True, text=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("tests/no_such_test.py", result.stderr)


if __name__ == "__main__":
    unittest.main()
