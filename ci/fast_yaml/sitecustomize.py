"""Use PyYAML's libyaml-backed CSafeLoader / CBaseLoader for yaml loads in CI.

On PYTHONPATH while ci/run executes steps (opt out with CMUX_FAST_YAML=0). Pure-Python
yaml.SafeLoader takes ~4.3 s to parse the workflow tree whereas yaml.CSafeLoader takes
~0.36 s (~12x faster) with identical output.

Installs a lazy sys.meta_path hook so Python processes that never import yaml pay zero
import cost. Leaves yaml.SafeLoader itself untouched so custom subclasses keep working
unchanged. Always chains to any shadowed sitecustomize.py on sys.path.
"""
from __future__ import annotations

import importlib.machinery
import importlib.util
import os
import sys


def _patch_yaml(module) -> None:
    if getattr(module, "_cmux_fast_yaml_installed", False):
        return
    c_safe_loader = getattr(module, "CSafeLoader", None)
    c_base_loader = getattr(module, "CBaseLoader", None)
    py_safe_loader = getattr(module, "SafeLoader", None)
    py_base_loader = getattr(module, "BaseLoader", None)
    orig_load = getattr(module, "load", None)
    orig_load_all = getattr(module, "load_all", None)
    if (c_safe_loader is None and c_base_loader is None) or orig_load is None or orig_load_all is None:
        return

    def _upgrade_loader(loader):
        if c_safe_loader is not None and loader is py_safe_loader:
            return c_safe_loader
        if c_base_loader is not None and loader is py_base_loader:
            return c_base_loader
        return loader

    def fast_load(stream, Loader=None):
        return orig_load(stream, Loader=_upgrade_loader(Loader))

    def fast_load_all(stream, Loader=None):
        return orig_load_all(stream, Loader=_upgrade_loader(Loader))

    module.load = fast_load
    module.load_all = fast_load_all
    if c_safe_loader is not None:
        def safe_load(stream):
            return orig_load(stream, Loader=c_safe_loader)

        def safe_load_all(stream):
            return orig_load_all(stream, Loader=c_safe_loader)

        module.safe_load = safe_load
        module.safe_load_all = safe_load_all
    module._cmux_fast_yaml_installed = True


class _FastYamlLoader:
    def __init__(self, inner) -> None:
        self._inner = inner

    def create_module(self, spec):
        create = getattr(self._inner, "create_module", None)
        return create(spec) if create is not None else None

    def exec_module(self, module) -> None:
        self._inner.exec_module(module)
        _patch_yaml(module)

    def __getattr__(self, name: str):
        return getattr(self._inner, name)


class _FastYamlFinder:
    def __init__(self) -> None:
        self._active = False

    def find_spec(self, fullname: str, path=None, target=None):
        if fullname != "yaml" or self._active:
            return None
        self._active = True
        try:
            for finder in sys.meta_path:
                if finder is self:
                    continue
                find = getattr(finder, "find_spec", None)
                if find is None:
                    continue
                spec = find(fullname, path, target)
                if spec is not None and spec.loader is not None and hasattr(spec.loader, "exec_module"):
                    spec.loader = _FastYamlLoader(spec.loader)
                    return spec
            return None
        finally:
            self._active = False


def _install() -> None:
    if os.environ.get("CMUX_FAST_YAML") == "0":
        return
    if "yaml" in sys.modules:
        _patch_yaml(sys.modules["yaml"])
        return
    if not any(isinstance(f, _FastYamlFinder) for f in sys.meta_path):
        sys.meta_path.insert(0, _FastYamlFinder())


def _chain() -> None:
    """Run the sitecustomize this file shadows, as Python would have."""
    here = os.path.dirname(os.path.abspath(__file__))
    rest = [p for p in sys.path if os.path.abspath(p or ".") != here]
    spec = importlib.machinery.PathFinder.find_spec("sitecustomize", rest)
    if (
        spec is None
        or spec.loader is None
        or not spec.origin
        or os.path.abspath(spec.origin) == os.path.abspath(__file__)
    ):
        return
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)


try:
    _install()
except Exception:  # noqa: BLE001 - optimization only, never break startup
    pass
try:
    _chain()
except Exception:  # noqa: BLE001 - shadowed sitecustomize stays quiet as Python keeps it
    pass
