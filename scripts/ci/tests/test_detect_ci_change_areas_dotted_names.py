#!/usr/bin/env python3
"""A source that names a script's stem only as a dotted name (`sim.stream`) does not run the script.

Packages/Shared/CMUXMobileCore/Tests/CMUXMobileCoreTests/AppLogTests.swift logs "sim.stream state=1".
The helper walk (ci_helper_areas in detect_ci_change_areas.py) read that as naming scripts/nightly-sim/sim.py,
could not place a Swift file, and answered every area for scripts/ci/owned_build_state.py, which reaches
sim.py (cmux tests/test_ci_change_areas.py, test_repository_helpers_route_by_where_they_run, 2026-12-12).
"""
import ast  # the walk's parser, now in ci_source_refs.py; patched on the stdlib module
import multiprocessing.util
import os
import pathlib
import shutil
import subprocess
import sys
import tempfile
import unittest
from unittest import mock

ROOT = pathlib.Path(__file__).resolve().parents[1]
if str(ROOT) not in sys.path:
    sys.path.insert(0, str(ROOT))
import detect_ci_change_areas as module  # noqa: E402

CI_YML = "name: CI\non: pull_request\njobs:\n  noop:\n    runs-on: ubuntu-latest\n    steps:\n      - run: true\n"

HELPER = "scripts/nightly-sim/sim.py"
_DN_TPL = None
_GIT_ENV_ON = False
_GIT_ENV_PATCH = None


def _ensure_dn_tpl():
    global _DN_TPL
    if _DN_TPL is not None and _DN_TPL.exists():
        return _DN_TPL
    tpl = pathlib.Path(tempfile.mkdtemp(prefix="dn-tpl-"))
    owner_pid = os.getpid()
    multiprocessing.util.Finalize(
        None, lambda p=tpl, pid=owner_pid: os.getpid() == pid and shutil.rmtree(p, ignore_errors=True), exitpriority=0
    )
    for path, text in {".github/workflows/ci.yml": CI_YML, HELPER: "print('sim')\n"}.items():
        (tpl / path).parent.mkdir(parents=True, exist_ok=True)
        (tpl / path).write_text(text, encoding="utf-8")
    env = {**module._git_env(), "GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1"}
    for args in (["init", "-q", "--template="], ["add", "-A"]):
        subprocess.run(["git", "-C", str(tpl), "-c", "core.hooksPath=/dev/null", *args], check=True, env=env)
    _DN_TPL = tpl
    return tpl


def _setup_module_env():
    global _GIT_ENV_ON, _GIT_ENV_PATCH
    if _GIT_ENV_ON:
        return
    _GIT_ENV_ON = True
    _GIT_ENV_PATCH = mock.patch.dict(os.environ, {"GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1"})
    _GIT_ENV_PATCH.start()
    _ensure_dn_tpl()


def _teardown_module_env():
    global _GIT_ENV_ON, _GIT_ENV_PATCH
    if not _GIT_ENV_ON:
        return
    _GIT_ENV_ON = False
    if _GIT_ENV_PATCH is not None:
        _GIT_ENV_PATCH.stop()
        _GIT_ENV_PATCH = None


def setUpModule():
    if _GIT_ENV_ON:
        return
    _setup_module_env()


def tearDownModule():
    if not _GIT_ENV_ON:
        return
    _teardown_module_env()
SWIFT = "Packages/Shared/Core/Tests/CoreTests/AppLogTests.swift"


class DottedNames(unittest.TestCase):
    def walk(self, files: dict[str, str]):
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            shutil.copytree(_ensure_dn_tpl(), root, dirs_exist_ok=True)
            if files:
                for path, text in files.items():
                    (root / path).parent.mkdir(parents=True, exist_ok=True)
                    (root / path).write_text(text, encoding="utf-8")
                subprocess.run(["git", "-C", tmp, "-c", "core.hooksPath=/dev/null", "add", "-A"], check=True, env=module._git_env())
            why: list[str] = []
            with module._helper_walk_scope():
                areas = module.ci_helper_areas(HELPER, root, None, why=why)
            return areas, why

    def test_a_swift_log_key_does_not_name_the_script(self):
        areas, why = self.walk({SWIFT: 'log.mirrorAppLine("sim.stream state=1 panel=7")\n'})
        self.assertEqual(areas, module.NO_AREAS, why)

    def test_a_swift_fixture_url_host_does_not_name_the_script(self):
        text = 'URL(string: "http://sim/media/\\(id).png")\nURL(string: "https://sim:8080/x")\n'
        areas, why = self.walk({SWIFT: text})
        self.assertEqual(areas, module.NO_AREAS, why)

    def test_a_swift_quoted_key_prefix_does_not_name_the_script(self):
        # CmuxNextPhone/Live/SimulatorKitRuntime.swift builds a device id as "sim:\(udid)" (cmux#81709).
        areas, why = self.walk({SWIFT: 'return "sim:\\(udid)"\nlet key = \'sim:booted\'\n'})
        self.assertEqual(areas, module.NO_AREAS, why)

    def test_a_swift_source_that_names_the_script_file_still_fails_open(self):
        for text in (
            'let script = "scripts/nightly-sim/sim.py"\n',
            'let script = "sim.py"\n',
            'run("nightly-sim/sim")\n',
            'run("scripts/nightly-sim/sim", "--stream")\n',
        ):
            with self.subTest(text=text):
                areas, why = self.walk({SWIFT: text})
                self.assertIsNone(areas, why)
                self.assertTrue(any(SWIFT in reason for reason in why), why)

    def test_a_swift_bare_word_does_not_name_a_script_with_an_extension(self):
        # cmux#81709: Swift files under Packages/ use `sim` as a variable, in prose and as an argument; a Swift
        # source runs sim.py only by its file name or a path, as an extensionless script is matched only by path.
        for text in (
            'ForEach(sims) { sim in Text(sim["name"]) }\n',
            '.state(SimStreamStateUpdate(status: .deviceUnavailable, detail: "sim shut down"))\n',
            'try CmxIrohResourceID("panel:sim:3")\n',
            'run("sim", "--stream")\n',
        ):
            with self.subTest(text=text):
                areas, why = self.walk({SWIFT: text})
                self.assertEqual(areas, module.NO_AREAS, why)

    def test_a_localization_catalog_does_not_name_the_script(self):
        # CmuxNextPhone/Localizable.xcstrings: Turkish "simülatör" ends the stem at a letter outside [A-Za-z0-9_-].
        catalog = '{"strings": {"x": {"localizations": {"tr": {"stringUnit": {"value": "simülatör sim"}}}}}}\n'
        for path in ("Packages/macOS/CmuxNext/Sources/CmuxNextPhone/Localizable.xcstrings", "Resources/en.lproj/Main.strings"):
            with self.subTest(path=path):
                areas, why = self.walk({path: catalog})
                self.assertEqual(areas, module.NO_AREAS, why)

    def test_a_typescript_bare_word_does_not_name_a_script_with_an_extension(self):
        # backend/packages/ownership/scripts/export-mirror-vectors.ts uses `sim` as an identifier.
        areas, why = self.walk({"backend/packages/ownership/scripts/export-mirror-vectors.ts": "const sim = vectors.map((v) => v);\nwrite(sim);\n"})
        self.assertEqual(areas, module.NO_AREAS, why)

    def test_a_shell_variable_does_not_name_a_script_with_an_extension(self):
        # cmux-next-ios/scripts/switch.sh: `sim` is a variable and a flag value.
        text = 'sim="" device=""\n[[ -n "$sim" ]] && xcrun simctl openurl "$sim" "$link"\n'
        areas, why = self.walk({"cmux-next-ios/scripts/switch.sh": text})
        self.assertEqual(areas, module.NO_AREAS, why)

    def test_a_toml_or_json_word_does_not_name_a_script_with_an_extension(self):
        for path, text in (
            ("cmux-tui/crates/cmux-duress/scenarios/steady-rtt-echo.toml", 'mode = "sim"\n'),
            ("cmux-tui/build-support/notices/target_cfg.json", '{"features": ["sim"]}\n'),
            ("scripts/ci/receipt-inputs/static-checks.txt", "* names cmux-tui/crates/acpmux/tests/sim\n"),
            ("cmux-tui/crates/acpmux/Cargo.toml",
             '[features]\nsim = []\n\n[[test]]\nname = "sim"\npath = "tests/sim.rs"\nrequired-features = ["sim"]\n'),
        ):
            with self.subTest(path=path):
                areas, why = self.walk({path: text})
                self.assertEqual(areas, module.NO_AREAS, why)

    def test_a_name_that_reaches_another_file_of_that_name_does_not_name_the_script(self):
        # cmux#81709: both reach cmux-next-ios/verify/e2e/sim.py, not scripts/nightly-sim/sim.py.
        other = {"cmux-next-ios/verify/e2e/sim.py": "class Sim: pass\n"}
        for path, text in (
            ("cmux-next-ios/verify/agentqa/aq.py",
             'E2E = "verify/e2e"\nimport sys\nsys.path.insert(0, E2E)\n\ndef _sim():\n    from sim import Sim\n    return Sim()\n'),
            ("cmux-next-ios/verify/alignment/run.sh",
             'scp -q "$repo"/cmux-next-ios/verify/e2e/{sim.py,journey.py} "$HOST":tools/\n'),
        ):
            with self.subTest(path=path):
                areas, why = self.walk({**other, path: text})
                self.assertEqual(areas, module.NO_AREAS, why)

    def test_a_relative_import_of_another_file_of_that_stem_does_not_name_the_script(self):
        # cmux#81709: webviews/src/swipeNavigation/install.ts imports "./probe", its sibling probe.ts.
        areas, why = self.walk({
            "webviews/src/swipeNavigation/probe.ts": "export const keepsSwipe = () => true;\n",
            "webviews/src/swipeNavigation/install.ts": 'import { keepsSwipe } from "./sim";\n',
            "webviews/src/swipeNavigation/sim.ts": "export const keepsSwipe = () => true;\n",
        })
        self.assertEqual(areas, module.NO_AREAS, why)

    def test_an_import_after_a_sibling_that_reaches_another_file_does_not_name_the_script(self):
        # cmux#81709: verify/termqa/q11.py imports tq (which adds verify/e2e to sys.path), then sim.
        areas, why = self.walk({
            "cmux-next-ios/verify/e2e/sim.py": "class Sim: pass\n",
            "cmux-next-ios/verify/termqa/tq.py": 'import sys\nsys.path.insert(0, "../e2e")\n',
            "cmux-next-ios/verify/termqa/q11.py": "import tq\nfrom sim import Sim as _Sim\n",
        })
        self.assertEqual(areas, module.NO_AREAS, why)

    def test_an_import_from_a_path_outside_the_checkout_does_not_name_the_script(self):
        path = "cmux-next-ios/verify/imsg-replies/threads/run1.py"
        areas, why = self.walk({path: "import sys; sys.path.insert(0,'/tmp/imsg-parity/tools'); from sim import *\n"})
        self.assertEqual(areas, module.NO_AREAS, why)
        # A computed sys.path entry may be the script's own directory: still reached.
        areas, why = self.walk({path: "import sys; sys.path.insert(0, HERE); from sim import *\n"})
        self.assertNotEqual(areas, module.NO_AREAS, why)

    def test_an_import_with_no_other_file_of_that_name_still_reaches_the_script(self):
        areas, why = self.walk({"cmux-next-ios/verify/agentqa/aq.py": "from sim import Sim\n"})
        self.assertNotEqual(areas, module.NO_AREAS, why)

    def test_a_python_string_word_does_not_name_a_script_with_an_extension(self):
        # cmux#81709: cmux-tui/scripts/test_check_resource_api_boundary.py names a `sim` cargo feature in a string.
        areas, why = self.walk({"cmux-tui/scripts/test_check_resource_api_boundary.py":
                                'FEATURES = ["sim"]\nARGS = ["cargo", "test", "--features", "sim"]\n'})
        self.assertEqual(areas, module.NO_AREAS, why)

    def test_a_python_variable_does_not_name_the_script(self):
        # cmux-next-ios/scripts/handoff_receipt.py: `sim` is a local variable.
        text = 'sim = m.get("simulator") if isinstance(m.get("simulator"), dict) else {}\nprint(sim.get("status"))\n'
        areas, why = self.walk({"cmux-next-ios/scripts/handoff_receipt.py": text})
        self.assertEqual(areas, module.NO_AREAS, why)

    def test_a_minified_vendored_bundle_does_not_name_the_script(self):
        # Resources/markdown-viewer/mermaid.min.js: minified identifiers include `sim`.
        areas, why = self.walk({"Resources/markdown-viewer/mermaid.min.js": 'var sim=function(t){return t};sim("x");\n'})
        self.assertEqual(areas, module.NO_AREAS, why)

    def test_a_nested_script_nothing_runs_is_a_hand_run_dead_end(self):
        # cmux#81709: cmux-next-ios/scripts/review.sh, the hand-off people run by hand, runs a helper by its path.
        review = "cmux-next-ios/scripts/review.sh"
        areas, why = self.walk({review: f'#!/bin/bash\npython3 "$ROOT/{HELPER}" --json\n'})
        self.assertEqual(areas, module.NO_AREAS, why)
        # A prose mention of it runs nothing either.
        areas, why = self.walk({review: f'#!/bin/bash\npython3 "$ROOT/{HELPER}"\n',
                                "docs/handoff.md": f"Run {review} --tag T.\n"})
        self.assertEqual(areas, module.NO_AREAS, why)

    def test_a_nested_script_something_runs_is_followed_through_it(self):
        review = "cmux-next-ios/scripts/review.sh"
        areas, why = self.walk({review: f'#!/bin/bash\npython3 "$ROOT/{HELPER}"\n',
                                "Packages/Runner/run.sh": f"#!/bin/bash\nbash {review} --tag T\n"})
        self.assertIsNone(areas, why)

    def test_a_data_file_hands_a_script_to_its_reader_only_by_a_path(self):
        # cmux#81709: ui_goto/routes.json's prose says "hot-verify.py look opens it"; no reader runs that.
        table = "Packages/Gallery/routes.json"
        areas, why = self.walk({table: '{"about": "sim.py look opens it before its shots"}\n'})
        self.assertEqual(areas, module.NO_AREAS, why)
        for text in ('{"run": "python3 scripts/nightly-sim/sim.py"}\n', '{"run": "./sim.py --stream"}\n'):
            with self.subTest(text=text):
                areas, why = self.walk({table: text})
                self.assertIsNone(areas, why)

    def test_python_that_cannot_run_anything_names_paths_as_data(self):
        # cmux#81709: scripts/ci/select_package_tests.py lists inputs it fingerprints and starts no process.
        table = f'import re\nfrom pathlib import Path\nGLOBAL_INPUTS = (\n    "{HELPER}",\n)\nPATTERN = re.compile("x")\n'
        areas, why = self.walk({"scripts/ci/select_inputs.py": table})
        self.assertEqual(areas, module.NO_AREAS, why)
        # One that can start a process or load a file still names it as a run.
        for head in ("import subprocess\n", "import os\nos.system('true')\n", "import runpy\n", "from . import lane\n",
                     "import helper_module\n"):
            with self.subTest(head=head):
                self.assertNotEqual(module._python_file_can_run(head + table), (False, False))
                self.assertIs(module._python_names(head + table, "sim"), True)
        self.assertEqual(module._python_file_can_run(table), (False, False))

    def test_a_workflow_runs_a_script_by_its_file_not_its_bare_stem(self):
        # cmux#81709: ci-infra-overlay.yml's `main` branch named scripts/cmux-next/classic-migrate/main.ts.
        header = "name: CI\non:\n  push:\n    branches: [sim]\njobs:\n  noop:\n    runs-on: ubuntu-latest\n    steps:\n      - run: true\n"
        # A document names it too, so the walk is not the "nothing names" fail-open.
        docs = {"docs/sim.md": f"Run `{HELPER}`.\n"}
        areas, why = self.walk({".github/workflows/ci.yml": header, **docs})
        self.assertEqual(areas, module.NO_AREAS, why)
        for run in (f"python3 {HELPER}", "python3 sim.py", "python3 -m sim"):
            with self.subTest(run=run):
                areas, why = self.walk({".github/workflows/ci.yml": header + f"      - run: {run}\n", **docs})
                self.assertNotEqual(areas, module.NO_AREAS, why)

    def test_a_file_name_another_file_has_names_the_script_only_by_a_path(self):
        # cmux#81709: file_contents_tests.rs names `main.ts` as data; cloud-ts has its own main.ts files.
        other = {"tools/other/sim.py": "print('other')\n", "docs/sim.md": f"Run `{HELPER}`.\n"}
        areas, why = self.walk({**other, "Native/Probe/src/lib.rs": 'const NAME: &str = "sim.py";\n'})
        self.assertEqual(areas, module.NO_AREAS, why)
        areas, why = self.walk({**other, "Native/Probe/src/lib.rs": 'const NAME: &str = "nightly-sim/sim.py";\n'})
        self.assertNotEqual(areas, module.NO_AREAS, why)
        # With no other file of that name, the bare file name still counts.
        areas, why = self.walk({"docs/sim.md": f"Run `{HELPER}`.\n", "Native/Probe/src/lib.rs": 'const NAME: &str = "sim.py";\n'})
        self.assertNotEqual(areas, module.NO_AREAS, why)

    def test_one_parse_serves_every_question_of_a_referrer(self):
        # cmux#81709: after cmux-infra#6733 the walk parsed each Python referrer about four times (5,200 parses for
        # one helper) and the cmux route test ran 54 minutes.
        text = "import subprocess\nimport sim\nRUN = 'scripts/nightly-sim/sim.py'\n"
        module._parsed_python.cache_clear()
        module._python_file_can_run.cache_clear()
        real = ast.parse
        calls = []
        ast.parse = lambda source, *a, **k: (calls.append(1), real(source, *a, **k))[1]
        try:
            self.assertIs(module._python_names(text, "sim"), True)
            self.assertEqual(module._python_file_can_run(text), (True, False))
            self.assertIs(module._python_imports_or_names_file(text, "sim", {".py"}, {"nightly-sim"}), True)
            self.assertFalse(module._sys_path_only_outside_the_repository(text))
        finally:
            ast.parse = real
        self.assertEqual(len(calls), 1)

    def test_the_router_lists_paths_it_routes_and_runs_none(self):
        # cmux#81709: scripts/ci/cmux_next_route.py lists scripts/ci/owned_build_state.py among its native
        # inputs; focused_tests.py imports the router and ci-web.yml runs it, which made owned_build_state.py a
        # web change. Its lists are paths it routes; an import and a lone module path it loads by file still run.
        router = "scripts/ci/cmux_next_route.py"
        listed = (
            'import subprocess\nINPUTS = ("scripts/nightly-sim/sim.py", "x.sh")\nMORE = ["scripts/nightly-sim/sim.py"]\n'
            'BY = {"scripts/nightly-sim/sim.py": "native"}\nsubprocess.run(["git", "status"])\n'
        )
        self.assertIs(module._python_names(listed, "sim", listed_are_data=True), False)
        self.assertIs(module._python_names(listed, "sim"), True)
        for text in ('import sim\n', 'import subprocess\nLOADED = "scripts/nightly-sim/sim.py"\n'):
            with self.subTest(text=text):
                self.assertIs(module._python_names(text, "sim", listed_are_data=True), True)
        self.assertIn(router, module._ROUTES_THE_PATHS_IT_LISTS)
        # Followed as a script, the router would carry the walk on to cmux_next_route, which nothing names here:
        # every area.
        areas, why = self.walk({router: listed})
        self.assertEqual(areas, module.NO_AREAS, why)

    def test_the_walk_keeps_a_deadline_outside_a_classification(self):
        # cmux#81709: cmux's tests/test_ci_change_areas.py calls ci_helper_areas() with no scope of its own, and
        # with no naming cache and no deadline one helper's walk ran 54 minutes.
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            for path, text in {".github/workflows/ci.yml": CI_YML, HELPER: "print('sim')\n",
                               "scripts/run.sh": "python3 scripts/nightly-sim/sim.py\n"}.items():
                (root / path).parent.mkdir(parents=True, exist_ok=True)
                (root / path).write_text(text, encoding="utf-8")
            for args in (["init", "-q"], ["add", "-A"]):
                subprocess.run(["git", "-C", tmp, "-c", "core.hooksPath=/dev/null", *args], check=True, env=module._git_env())
            old = module.os.environ.get(module.HELPER_WALK_BUDGET_ENV)
            module.os.environ[module.HELPER_WALK_BUDGET_ENV] = "0.000001"
            try:
                why: list[str] = []
                areas = module.ci_helper_areas(HELPER, root, None, why=why)
            finally:
                if old is None:
                    module.os.environ.pop(module.HELPER_WALK_BUDGET_ENV, None)
                else:
                    module.os.environ[module.HELPER_WALK_BUDGET_ENV] = old
            self.assertIsNone(areas, why)
            self.assertTrue(any("budget" in reason for reason in why), why)
            self.assertIsNone(module._naming_cache)

    def test_the_strip_keeps_script_extensions_and_paths(self):
        strip = module._without_dotted_uses
        self.assertEqual(strip('"sim.stream" sim.state', "sim"), '"" ')
        self.assertEqual(strip("sim.py sim.sh sim.ts", "sim"), "sim.py sim.sh sim.ts")
        self.assertEqual(strip("nightly-sim/sim.stream", "sim"), "nightly-sim/sim.stream")
        self.assertEqual(strip("oversim.stream", "sim"), "oversim.stream")
        self.assertEqual(strip('"http://sim/media" "https://sim:1/"', "sim"), '"http:///media" "https://:1/"')
        self.assertEqual(strip("https://host/scripts/nightly-sim/sim.py", "sim"), "https://host/scripts/nightly-sim/sim.py")
        self.assertEqual(strip('"sim:\\(udid)" "sim: x" "sim"', "sim"), '"\\(udid)" "sim: x" "sim"')


import sys as _pool_sys  # noqa: E402
from pathlib import Path as _PoolPath  # noqa: E402
import multiprocessing
import os
import threading
import time
from pathlib import Path
for _parent in _PoolPath(__file__).resolve().parents:
    _tools_dir = _parent / "tools"
    if (_tools_dir / "parallel_unittest.py").is_file():
        if str(_tools_dir) not in _pool_sys.path:
            _pool_sys.path.insert(0, str(_tools_dir))
        break
try:
    import parallel_unittest  # noqa: E402
except ImportError:
    parallel_unittest = None
if parallel_unittest is not None:
    parallel_unittest.install_module_pool(__name__, serial_env="CMUX_TEST_DETECT_CI_CHANGE_AREAS_DOTTED_NAMES_SERIAL", chunksize=1)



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

    _setup_module_env()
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
    finally:
        _teardown_module_env()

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
        and os.environ.get('TEST_DETECT_CI_CHANGE_AREAS_DOTTED_NAMES_SERIAL') != "1"
        and _available_cpus() > 1
        and threading.active_count() == 1
        and not multiprocessing.current_process().daemon
        and "fork" in multiprocessing.get_all_start_methods()
    ):
        sys.exit(_run_parallel_main())
    unittest.main()
