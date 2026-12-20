#!/usr/bin/env python3
"""Tests for fast_yaml/sitecustomize.py and run_python_test_lane.py PYTHONPATH wiring."""
from __future__ import annotations

import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
FAST_YAML_DIR = ROOT / "scripts/ci/fast_yaml"
RUNNER = ROOT / "scripts/ci/run_python_test_lane.py"


class FastYamlSitecustomizeTest(unittest.TestCase):
    def _run_py(self, code: str, *, extra_pythonpath: list[str], extra_env: dict[str, str] | None = None) -> str:
        env = os.environ.copy()
        env["PYTHONPATH"] = os.pathsep.join(extra_pythonpath)
        env.pop("CMUX_FAST_YAML", None)
        if extra_env:
            env.update(extra_env)
        proc = subprocess.run(
            [sys.executable, "-c", code],
            env=env,
            capture_output=True,
            text=True,
            check=True,
            timeout=30,
        )
        return proc.stdout.strip()

    def test_safe_load_and_safe_load_all_use_csafeloader_and_preserve_safeloader_subclass(self) -> None:
        out = self._run_py(
            """
import yaml
assert getattr(yaml, "_cmux_fast_yaml_installed", False) == hasattr(yaml, "CSafeLoader")
assert yaml.safe_load("a: [1, 2]\\nb: true\\n") == {"a": [1, 2], "b": True}
assert list(yaml.safe_load_all("a: 1\\n---\\nb: 2\\n")) == [{"a": 1}, {"b": 2}]
class Sub(yaml.SafeLoader):
    pass
assert yaml.load("k: v", Loader=Sub) == {"k": "v"}
assert yaml.load("on: true\\nn: 1\\n", Loader=yaml.BaseLoader) == {"on": "true", "n": "1"}
class BaseSub(yaml.BaseLoader):
    pass
assert yaml.load("on: true\\n", Loader=BaseSub) == {"on": "true"}
node = yaml.compose("k: v\\n", Loader=yaml.SafeLoader)
assert node is not None and node.start_mark.line == 0
node_default = yaml.compose("k: v\\n")
assert node_default is not None and node_default.start_mark.line == 0
tokens = list(yaml.scan("a: &x 1\\nb: *x\\n"))
assert any(isinstance(t, yaml.tokens.AliasToken) for t in tokens)
events = list(yaml.parse("k: hello\\n"))
assert any(isinstance(e, yaml.events.ScalarEvent) and e.value == "hello" for e in events)
print("OK")
""",
            extra_pythonpath=[str(FAST_YAML_DIR)],
        )
        self.assertEqual(out, "OK")

    def test_opt_out_env_leaves_yaml_untouched(self) -> None:
        out = self._run_py(
            """
import yaml
assert not getattr(yaml, "_cmux_fast_yaml_installed", False)
print("OPT_OUT_OK")
""",
            extra_pythonpath=[str(FAST_YAML_DIR)],
            extra_env={"CMUX_FAST_YAML": "0"},
        )
        self.assertEqual(out, "OPT_OUT_OK")

    def test_chains_to_shadowed_sitecustomize(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            td = Path(tmp)
            shadow = td / "shadow"
            shadow.mkdir()
            marker = td / "chained.txt"
            (shadow / "sitecustomize.py").write_text(
                f"from pathlib import Path\nPath({str(marker)!r}).write_text('CHAINED')\n",
                encoding="utf-8",
            )
            out = self._run_py(
                "import yaml; print(getattr(yaml, '_cmux_fast_yaml_installed', False))",
                extra_pythonpath=[str(FAST_YAML_DIR), str(shadow)],
            )
            self.assertEqual(marker.read_text(encoding="utf-8"), "CHAINED")
            self.assertIn(out, ("True", "False"))

    def test_run_python_test_lane_wires_fast_yaml_into_child_env(self) -> None:
        text = RUNNER.read_text(encoding="utf-8")
        self.assertIn("FAST_YAML_DIR", text)
        self.assertIn("CMUX_FAST_YAML", text)


if __name__ == "__main__":
    unittest.main()
