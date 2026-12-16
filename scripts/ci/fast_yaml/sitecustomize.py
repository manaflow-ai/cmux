"""Use PyYAML's C loader (CSafeLoader) for yaml.safe_load/safe_load_all in Python CI test lanes.

PyYAML 6.0.3's CSafeLoader is ~11x faster than pure-Python SafeLoader across the workflow YAML corpus
with identical output. Leaves yaml.SafeLoader untouched for subclasses, honors CMUX_FAST_YAML=0, and
chains to any shadowed sitecustomize.py on sys.path (such as api_call_log).
"""
from __future__ import annotations

import importlib.machinery
import importlib.util
import os
import sys


def _install() -> None:
    if os.environ.get("CMUX_FAST_YAML") == "0":
        return
    try:
        import yaml
    except Exception:  # noqa: BLE001
        return
    loader = getattr(yaml, "CSafeLoader", None)
    if loader is None or getattr(yaml, "_cmux_fast_yaml_installed", False):
        return

    def _fast_safe_load(stream):
        return yaml.load(stream, Loader=loader)

    def _fast_safe_load_all(stream):
        return yaml.load_all(stream, Loader=loader)

    yaml.safe_load = _fast_safe_load
    yaml.safe_load_all = _fast_safe_load_all
    yaml._cmux_fast_yaml_installed = True


def _chain() -> None:
    here = os.path.dirname(os.path.abspath(__file__))
    rest = [p for p in sys.path if os.path.abspath(p or ".") != here]
    spec = importlib.machinery.PathFinder.find_spec("sitecustomize", rest)
    if spec is None or spec.loader is None or not spec.origin or os.path.abspath(spec.origin) == os.path.abspath(__file__):
        return
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)


try:
    _install()
except Exception:  # noqa: BLE001
    pass
try:
    _chain()
except Exception:  # noqa: BLE001
    pass
