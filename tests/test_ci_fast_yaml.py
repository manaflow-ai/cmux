#!/usr/bin/env python3
"""ci/fast_yaml/sitecustomize.py upgrades yaml.safe_load to CSafeLoader without breaking SafeLoader subclasses."""
from __future__ import annotations

import importlib.machinery
import importlib.util
import json
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
# Spelled as one path so python-tests-reading-changes (scripts/ci/focused_tests.py) selects this test when the
# sitecustomize changes: it runs in its linux-guard lane, with no step of its own.
SITECUSTOMIZE = ROOT / "ci/fast_yaml/sitecustomize.py"
FAST_YAML_DIR = SITECUSTOMIZE.parent
CI_RUN = ROOT / "ci" / "run"


def _run_py(code: str, *, extra_pythonpath: list[str], extra_env: dict[str, str] | None = None) -> dict:
    env = os.environ.copy()
    env.pop("CMUX_FAST_YAML", None)
    if extra_env:
        env.update(extra_env)
    env["PYTHONPATH"] = os.pathsep.join(extra_pythonpath)
    proc = subprocess.run(
        [sys.executable, "-c", code],
        env=env,
        capture_output=True,
        text=True,
        check=True,
        timeout=30,
    )
    return json.loads(proc.stdout)


class FastYamlSitecustomizeTests(unittest.TestCase):
    def test_upgrades_safe_load_without_importing_yaml_eagerly_and_preserves_subclasses(self) -> None:
        code = r"""
import json, sys
pre_imported = "yaml" in sys.modules
import yaml
installed = bool(getattr(yaml, "_cmux_fast_yaml_installed", False))
has_c = hasattr(yaml, "CSafeLoader")
used_loaders = []
orig_load = yaml.load
def spy_load(stream, Loader=yaml.Loader):
    used_loaders.append(getattr(Loader, "__name__", str(Loader)))
    return orig_load(stream, Loader=Loader)
# Verify safe_load calls CSafeLoader (note: safe_load closed over orig load, so check via data + custom subclass)
class SubLoader(yaml.SafeLoader):
    pass
doc_fast = yaml.safe_load("a: [1, 2]\nb: true\n")
docs_all = list(yaml.safe_load_all("---\nx: 1\n---\ny: 2\n"))
doc_sub = yaml.load("k: v\n", Loader=SubLoader)
print(json.dumps({
    "pre_imported": pre_imported,
    "installed": installed,
    "has_c": has_c,
    "safe_loader_name": yaml.SafeLoader.__name__,
    "doc_fast": doc_fast,
    "docs_all": docs_all,
    "doc_sub": doc_sub,
}))
"""
        res = _run_py(code, extra_pythonpath=[str(FAST_YAML_DIR)])
        self.assertFalse(res["pre_imported"], "sitecustomize must not eagerly import yaml")
        self.assertEqual(res["installed"], res["has_c"])
        self.assertEqual(res["safe_loader_name"], "SafeLoader")
        self.assertEqual(res["doc_fast"], {"a": [1, 2], "b": True})
        self.assertEqual(res["docs_all"], [{"x": 1}, {"y": 2}])
        self.assertEqual(res["doc_sub"], {"k": "v"})

    def test_opt_out_disables_patching(self) -> None:
        code = "import json, yaml; print(json.dumps({\"installed\": bool(getattr(yaml, \"_cmux_fast_yaml_installed\", False))}))"
        res = _run_py(code, extra_pythonpath=[str(FAST_YAML_DIR)], extra_env={"CMUX_FAST_YAML": "0"})
        self.assertFalse(res["installed"])

    def test_chains_with_shadowed_sitecustomize_in_both_orders(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            other = Path(tmp) / "other"
            other.mkdir()
            (other / "sitecustomize.py").write_text(
                "import importlib.machinery, importlib.util, os, sys\n"
                "sys._other_sitecustomize_ran = True\n"
                "here = os.path.dirname(os.path.abspath(__file__))\n"
                "rest = [p for p in sys.path if os.path.abspath(p or \".\") != here]\n"
                "spec = importlib.machinery.PathFinder.find_spec(\"sitecustomize\", rest)\n"
                "if spec and spec.loader and spec.origin and os.path.abspath(spec.origin) != os.path.abspath(__file__):\n"
                "    mod = importlib.util.module_from_spec(spec); spec.loader.exec_module(mod)\n",
                encoding="utf-8",
            )
            code = (
                "import json, sys, yaml\n"
                "print(json.dumps({\"other\": bool(getattr(sys, \"_other_sitecustomize_ran\", False)), "
                "\"fast\": bool(getattr(yaml, \"_cmux_fast_yaml_installed\", False)), \"has_c\": hasattr(yaml, \"CSafeLoader\")}))\n"
            )
            for order in ([str(FAST_YAML_DIR), str(other)], [str(other), str(FAST_YAML_DIR)]):
                res = _run_py(code, extra_pythonpath=order)
                self.assertTrue(res["other"], f"shadowed sitecustomize did not run for order={order}")
                self.assertEqual(res["fast"], res["has_c"], f"fast_yaml did not run for order={order}")

    def test_ci_run_prepends_fast_yaml_to_pythonpath(self) -> None:
        loader = importlib.machinery.SourceFileLoader("ci_run_mod", str(CI_RUN))
        spec = importlib.util.spec_from_loader(loader.name, loader)
        assert spec is not None
        mod = importlib.util.module_from_spec(spec)
        loader.exec_module(mod)

        env: dict[str, str] = {}
        mod.enable_fast_yaml(environ=env, fast_yaml_dir=FAST_YAML_DIR)
        self.assertEqual(env["PYTHONPATH"], str(FAST_YAML_DIR))

        # Idempotent and preserves existing PYTHONPATH entries.
        env2 = {"PYTHONPATH": "/existing/dir"}
        mod.enable_fast_yaml(environ=env2, fast_yaml_dir=FAST_YAML_DIR)
        self.assertEqual(env2["PYTHONPATH"], f"{FAST_YAML_DIR}{os.pathsep}/existing/dir")
        mod.enable_fast_yaml(environ=env2, fast_yaml_dir=FAST_YAML_DIR)
        self.assertEqual(env2["PYTHONPATH"], f"{FAST_YAML_DIR}{os.pathsep}/existing/dir")

        # Opt-out respected.
        env3 = {"CMUX_FAST_YAML": "0", "PYTHONPATH": "/existing/dir"}
        mod.enable_fast_yaml(environ=env3, fast_yaml_dir=FAST_YAML_DIR)
        self.assertEqual(env3["PYTHONPATH"], "/existing/dir")


    def test_upgrades_exact_base_and_safe_loaders_without_breaking_subclasses(self) -> None:
        code = r"""
import json, yaml
class SubBase(yaml.BaseLoader):
    pass
class SubSafe(yaml.SafeLoader):
    pass
sample = "on: yes\nflag: true\nnum: 42\n"
doc_base = yaml.load(sample, Loader=yaml.BaseLoader)
doc_safe = yaml.load(sample, Loader=yaml.SafeLoader)
docs_base_all = list(yaml.load_all("---\non: yes\n---\nno: false\n", Loader=yaml.BaseLoader))
docs_safe_all = list(yaml.load_all("---\nx: 1\n---\ny: 2\n", Loader=yaml.SafeLoader))
doc_sub_base = yaml.load(sample, Loader=SubBase)
doc_sub_safe = yaml.load(sample, Loader=SubSafe)
print(json.dumps({
    "base_loader_name": yaml.BaseLoader.__name__,
    "doc_base": doc_base,
    "doc_safe": {str(k): v for k, v in doc_safe.items()},
    "docs_base_all": docs_base_all,
    "docs_safe_all": docs_safe_all,
    "doc_sub_base": doc_sub_base,
    "doc_sub_safe": {str(k): v for k, v in doc_sub_safe.items()},
}))
"""
        res = _run_py(code, extra_pythonpath=[str(FAST_YAML_DIR)])
        self.assertEqual(res["base_loader_name"], "BaseLoader")
        # BaseLoader must keep YAML 1.1 booleans and ints as raw strings.
        self.assertEqual(res["doc_base"], {"on": "yes", "flag": "true", "num": "42"})
        self.assertEqual(res["docs_base_all"], [{"on": "yes"}, {"no": "false"}])
        self.assertEqual(res["doc_sub_base"], {"on": "yes", "flag": "true", "num": "42"})
        self.assertEqual(res["doc_safe"], {"True": True, "flag": True, "num": 42})
        self.assertEqual(res["docs_safe_all"], [{"x": 1}, {"y": 2}])
        self.assertEqual(res["doc_sub_safe"], {"True": True, "flag": True, "num": 42})


if __name__ == "__main__":
    unittest.main()
