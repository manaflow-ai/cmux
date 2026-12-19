"""Load a repository script by path as the one module object for its file.

Load this module by path, never `import script_module` (like tests/git_fixture_env.py: `python3 -I` puts no folder on
sys.path). load() returns the object sys.modules already holds for the file, whatever name it was registered under
(an `import name` after the folder went on sys.path, or another test's load), and otherwise registers a new one
under its file's stem before running it (a @dataclass reads its module from sys.modules). So two test files sharing a
script share one object, and a patch through either is seen by both (tests/test_script_module_loads.py).
"""
from __future__ import annotations

import importlib.util
import os
import sys
import types


def load(path, name: str | None = None) -> types.ModuleType:
    """name is the caller's old spec name, kept for reading; the module registers under its file's stem, the name an
    `import` by name would use, so a later import finds this object."""
    real = os.path.realpath(path)
    for module in list(sys.modules.values()):
        file = getattr(module, "__file__", None) if isinstance(module, types.ModuleType) else None
        if file and os.path.realpath(file) == real:
            return module
    name = os.path.basename(real)[:-3].replace("-", "_").replace(".", "_")
    if name in sys.modules:  # another file holds the name: keep it, register this one beside it
        name = f"{name}__{os.path.basename(os.path.dirname(real))}"
    # As a by-name import would find it: the script's own folder is on sys.path for its sibling imports
    # (scripts/ci/*.py import pr_head_ref, git_tree, test_reds by name). Appended, so it never shadows a test's own.
    folder = os.path.dirname(real)
    if folder not in sys.path:
        sys.path.append(folder)
    spec = importlib.util.spec_from_file_location(name, real)
    module = importlib.util.module_from_spec(spec)
    sys.modules[name] = module
    try:
        spec.loader.exec_module(module)
    except BaseException:
        sys.modules.pop(name, None)
        raise
    return module
