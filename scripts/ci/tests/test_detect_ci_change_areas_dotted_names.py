#!/usr/bin/env python3
"""A source that names a script's stem only as a dotted name (`sim.stream`) does not run the script.

Packages/Shared/CMUXMobileCore/Tests/CMUXMobileCoreTests/AppLogTests.swift logs "sim.stream state=1".
The helper walk (ci_helper_areas in detect_ci_change_areas.py) read that as naming scripts/nightly-sim/sim.py,
could not place a Swift file, and answered every area for scripts/ci/owned_build_state.py, which reaches
sim.py (cmux tests/test_ci_change_areas.py, test_repository_helpers_route_by_where_they_run, 2026-12-12).
"""
import pathlib
import subprocess
import sys
import tempfile
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[1]
if str(ROOT) not in sys.path:
    sys.path.insert(0, str(ROOT))
import detect_ci_change_areas as module  # noqa: E402

CI_YML = "name: CI\non: pull_request\njobs:\n  noop:\n    runs-on: ubuntu-latest\n    steps:\n      - run: true\n"
HELPER = "scripts/nightly-sim/sim.py"
SWIFT = "Packages/Shared/Core/Tests/CoreTests/AppLogTests.swift"


class DottedNames(unittest.TestCase):
    def walk(self, files: dict[str, str]):
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            for path, text in {".github/workflows/ci.yml": CI_YML, HELPER: "print('sim')\n", **files}.items():
                (root / path).parent.mkdir(parents=True, exist_ok=True)
                (root / path).write_text(text, encoding="utf-8")
            for args in (["init", "-q"], ["add", "-A"]):
                subprocess.run(["git", "-C", tmp, *args], check=True, env=module._git_env())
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
            'run("sim", "--stream")\n',
        ):
            with self.subTest(text=text):
                areas, why = self.walk({SWIFT: text})
                self.assertIsNone(areas, why)
                self.assertTrue(any(SWIFT in reason for reason in why), why)

    def test_the_strip_keeps_script_extensions_and_paths(self):
        strip = module._without_dotted_uses
        self.assertEqual(strip('"sim.stream" sim.state', "sim"), '"" ')
        self.assertEqual(strip("sim.py sim.sh sim.ts", "sim"), "sim.py sim.sh sim.ts")
        self.assertEqual(strip("nightly-sim/sim.stream", "sim"), "nightly-sim/sim.stream")
        self.assertEqual(strip("oversim.stream", "sim"), "oversim.stream")
        self.assertEqual(strip('"http://sim/media" "https://sim:1/"', "sim"), '"http:///media" "https://:1/"')
        self.assertEqual(strip("https://host/scripts/nightly-sim/sim.py", "sim"), "https://host/scripts/nightly-sim/sim.py")
        self.assertEqual(strip('"sim:\\(udid)" "sim: x" "sim"', "sim"), '"\\(udid)" "sim: x" "sim"')


if __name__ == "__main__":
    unittest.main()
