"""Pack registry and dynamic loader for cmux-doctor."""
from __future__ import annotations

import importlib.util
import pathlib
from typing import Iterable

from engine import DoctorPack
from packs.rust import PACK as RUST_PACK
from packs.swift import PACK as SWIFT_PACK
from packs.webviews import PACK as WEBVIEWS_PACK

BUILTIN_PACKS: dict[str, DoctorPack] = {
    "webviews": WEBVIEWS_PACK,
    "swift": SWIFT_PACK,
    "rust": RUST_PACK,
}


def load_external_packs(pack_dirs: Iterable[pathlib.Path]) -> dict[str, DoctorPack]:
    loaded: dict[str, DoctorPack] = {}
    for pack_dir in pack_dirs:
        if not pack_dir.is_dir():
            continue
        for py_file in sorted(pack_dir.glob("*.py")):
            if py_file.name.startswith("_"):
                continue
            mod_name = f"cmux_doctor_ext_{py_file.stem}"
            spec = importlib.util.spec_from_file_location(mod_name, py_file)
            if spec is None or spec.loader is None:
                continue
            module = importlib.util.module_from_spec(spec)
            spec.loader.exec_module(module)
            pack = getattr(module, "PACK", None)
            if isinstance(pack, DoctorPack):
                loaded[pack.name] = pack
    return loaded


def resolve_packs(selection: str, extra_dirs: Iterable[pathlib.Path] = ()) -> list[DoctorPack]:
    registry = dict(BUILTIN_PACKS)
    registry.update(load_external_packs(extra_dirs))
    if selection == "all":
        return list(registry.values())
    names = [s.strip() for s in selection.split(",") if s.strip()]
    out: list[DoctorPack] = []
    for name in names:
        if name not in registry:
            available = ", ".join(sorted(registry))
            raise ValueError(f"Unknown pack {name!r}. Available packs: {available}, all")
        out.append(registry[name])
    return out
