"""Use PyYAML's C loaders (CSafeLoader/CBaseLoader) in Python CI test lanes.

PyYAML 6.0.3's CSafeLoader and CBaseLoader are ~11x faster than pure-Python SafeLoader/BaseLoader
across the workflow YAML corpus with identical output. Leaves yaml.SafeLoader and yaml.BaseLoader
untouched for subclasses, honors CMUX_FAST_YAML=0, and chains to any shadowed sitecustomize.py on
sys.path (such as api_call_log).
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
    c_safe = getattr(yaml, "CSafeLoader", None)
    c_base = getattr(yaml, "CBaseLoader", None)
    c_loader = getattr(yaml, "CLoader", None)
    if (c_safe is None and c_base is None and c_loader is None) or getattr(yaml, "_cmux_fast_yaml_installed", False):
        return

    orig_load = yaml.load
    orig_load_all = yaml.load_all
    orig_compose = yaml.compose
    orig_scan = yaml.scan
    orig_parse = yaml.parse
    py_safe = yaml.SafeLoader
    py_base = yaml.BaseLoader
    py_loader = yaml.Loader

    def _upgrade_loader(loader_cls):
        if loader_cls is py_safe and c_safe is not None:
            return c_safe
        if loader_cls is py_base and c_base is not None:
            return c_base
        if loader_cls is py_loader and c_loader is not None:
            return c_loader
        return loader_cls

    def _fast_load(stream, Loader):
        return orig_load(stream, Loader=_upgrade_loader(Loader))

    def _fast_load_all(stream, Loader):
        return orig_load_all(stream, Loader=_upgrade_loader(Loader))

    def _fast_compose(stream, Loader=py_loader):
        return orig_compose(stream, Loader=_upgrade_loader(Loader))

    def _fast_scan(stream, Loader=py_loader):
        return orig_scan(stream, Loader=_upgrade_loader(Loader))

    def _fast_parse(stream, Loader=py_loader):
        return orig_parse(stream, Loader=_upgrade_loader(Loader))

    def _fast_safe_load(stream):
        return yaml.load(stream, Loader=c_safe)

    def _fast_safe_load_all(stream):
        return yaml.load_all(stream, Loader=c_safe)

    yaml.load = _fast_load
    yaml.load_all = _fast_load_all
    yaml.compose = _fast_compose
    yaml.scan = _fast_scan
    yaml.parse = _fast_parse
    if c_safe is not None:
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
