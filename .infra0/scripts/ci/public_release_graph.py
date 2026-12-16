"""Offline public Release graph and unsigned assembly replay. No workflow or publication caller.

All names are relative to a private attempt directory. Inputs are local fixtures,
including the producer pins and normalized ABI and signing policy in the existing
offline planner. This cannot authenticate producers or authorize release reuse.
"""
from __future__ import annotations

import hashlib
import json
import os
from pathlib import Path
import plistlib
import re
import shutil
import subprocess
import sys
import tempfile

# Its siblings are found from its own directory, so the file imports under `python3 -I` and tools/py-isolated too.
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import lipo_merge_app_bundles as merge  # noqa: E402
import nightly_release_product_reuse as products  # noqa: E402
import universal_reuse_plan as replay  # noqa: E402

digest = products.reuse.sha256_file
THIN = replay.ARCHS
ALL = (*THIN, "universal")
MODES = {"all": ALL, "split": THIN, **{v: (v,) for v in ALL}}
MAIN = "Contents/MacOS/cmux"
DWARF = "cmux.app.dSYM/Contents/Resources/DWARF/cmux"
VERSION = ("CFBundleIdentifier", "CFBundleShortVersionString", "CFBundleVersion")


def paths(variant):
    if variant not in ALL:
        raise ValueError(variant)
    suffix = "" if variant == "universal" else "-" + variant
    return (f"work/{variant}", f"unsigned-{variant}.tar.gz", f"cmux-release-variant-{variant}",
            f"cmux-macos{suffix}.dmg", f"appcast-{variant}.xml")


def graph(mode, *, hits=(), tested=(), fallback=False, deltas=()):
    """Dependencies of the next attempt. Only validated hits and tested outputs are reusable."""
    variants = MODES[mode]
    pair = (mode == "all" and not fallback and "universal" not in tested
            and all(a not in tested or a in hits for a in THIN))
    nodes = {}
    for v in variants:
        # A retained DMG can satisfy publish but never assembly.
        if v not in tested or (pair and v in THIN):
            if pair and v == "universal":
                build = "assemble/universal"
                nodes[build] = tuple(f"unsigned/{a}" for a in THIN)
            elif v in THIN and v in hits:
                build = f"restore/{v}"
                nodes[build] = ()
            else:
                build = f"compile/{v}"
                nodes[build] = ("resolve", "helper")
            nodes[f"unsigned/{v}"] = (build,)
        if v in tested:
            nodes[f"retain/{v}"] = ()
            continue
        nodes[f"bundle/{v}"] = (f"unsigned/{v}", "resolve", "helper")
        nodes[f"sign/{v}"] = (f"bundle/{v}",)
        nodes[f"notarize/{v}"] = (f"sign/{v}",)
        nodes[f"verify/{v}"] = (f"notarize/{v}",)
        nodes[f"retain/{v}"] = (f"verify/{v}",)
        if v in deltas:
            nodes[f"delta/{v}"] = (f"verify/{v}",)
    nodes["publish"] = tuple(f"retain/{v}" for v in variants)
    return nodes


def uuids(path, dwarfdump):
    text = subprocess.check_output([dwarfdump, "--uuid", path], text=True)
    rows = re.findall(r"^UUID: ([0-9a-fA-F-]{36}) [(](arm64|x86_64)[)]", text, re.MULTILINE)
    replay.require(rows and len(rows) == len(dict(rows)), "missing or duplicate UUID")
    return set(rows)


def input_key(*, source_root, sdk, deployment, dependencies):
    """Fixture for the closure portion of inputs_sha256, separate from toolchain and flags."""
    replay.require(all(isinstance(v, str) and v for v in (source_root, sdk, deployment))
                   and isinstance(dependencies, dict) and bool(dependencies)
                   and all(replay.digest(v) for v in dependencies.values()), "missing build input")
    data = json.dumps([source_root, sdk, deployment, dependencies], sort_keys=True)
    return hashlib.sha256(data.encode()).hexdigest()


def check_product(root, files, target, arch, lipo):
    app = root / products.APP
    entries = list(root.rglob("*"))
    # Refuse unmodelled links, including links to other products, in this bounded replay.
    replay.require(not any(p.is_symlink() for p in entries), "link outside fixture contract")
    actual = {p.relative_to(app).as_posix(): p for p in app.rglob("*") if p.is_file()}
    replay.require(actual.keys() == files.keys(), "incomplete app inventory")
    for name, path in actual.items():
        item = files[name]
        replay.require(item["bytes"] == path.stat().st_size and digest(path) == item["sha256"], name)
        replay.require("_CodeSignature" not in path.relative_to(app).parts and path.name != "embedded.provisionprofile",
                       "already packaged")
        macho = merge.is_macho_magic(path)
        replay.require(macho == (item["kind"] == "macho"), f"{name} kind")
        if macho:
            replay.require(sorted(merge.lipo_archs(lipo, path)) == item["archs"], f"{name} archs")
    replay.require(files[MAIN].get("archs") == [arch], "expected thin main")
    info = plistlib.loads(actual["Contents/Info.plist"].read_bytes())
    for field in VERSION:
        replay.require(isinstance(info.get(field), str) and info[field] and info[field] == target.get(field), field)
    symbols = {p.relative_to(root) for p in entries if p.is_file() and "DWARF" in p.parts}
    replay.require(Path(DWARF) in symbols and all(merge.lipo_archs(lipo, root / p) == [arch] for p in symbols),
                   "missing or wrong dSYM")
    return symbols


def assemble(document, archives, attempt, *, lipo="lipo", dwarfdump="dwarfdump"):
    """Rehash, unpack and merge into a private copy. Promote a complete tar without replacement."""
    if attempt.is_symlink() or not attempt.is_dir():
        raise ValueError("expected a private attempt directory")
    decision = replay.plan(document)
    if decision["decision"] != "compatible-offline":
        return decision
    target = document["target"]
    try:
        with tempfile.TemporaryDirectory(dir=attempt, prefix=".assemble-") as directory:
            scratch = Path(directory)
            roots = {}
            symbols = {}
            for arch in THIN:
                archive = archives[arch]
                copy = scratch / f"{arch}.tar.gz"
                shutil.copyfile(archive, copy)
                replay.require(digest(copy) == target["producers"][arch]["archive_sha256"], f"{arch} digest")
                roots[arch] = scratch / arch
                products.unpack(copy, roots[arch])
                symbols[arch] = check_product(roots[arch], document[arch]["files"], target, arch, lipo)
            replay.require(symbols["arm64"] == symbols["x86_64"], "unpaired dSYM")
            output = scratch / "universal"
            shutil.copytree(roots["x86_64"], output)
            stats = merge.merge_products(roots["arm64"], output, lipo=lipo)
            replay.require(stats["merged_dsyms"] == len(symbols["arm64"]), "partial dSYM merge")
            # Verify each merged slice against the actual input, including the merger's best-effort dSYMs.
            for arch in THIN:
                merged = set(symbols[arch])
                for name, item in document[arch]["files"].items():
                    rel = Path(products.APP) / name
                    if item["kind"] == "macho" and item["archs"] == [arch] and not name.startswith(replay.RBH):
                        merged.add(rel)
                    else:
                        replay.require(digest(output / rel) == item["sha256"], f"changed {name}")
                for rel in merged:
                    piece = merge.thin_slice(lipo, output / rel, arch, scratch, "slice")
                    replay.require(digest(piece) == digest(roots[arch] / rel), f"changed {arch} {rel}")
                    piece.unlink()
            ids = uuids(output / products.APP / MAIN, dwarfdump)
            replay.require(len(ids) == 2 and {arch for _, arch in ids} == set(THIN)
                           and ids == uuids(output / DWARF, dwarfdump), "dSYM UUID mismatch")
            staged = scratch / "universal.tar.gz"
            packed = products.pack(output, staged)
            replay.require(packed["archive"], packed.get("reason", "packing failed"))
            checksum = digest(staged)
            os.link(staged, attempt / paths("universal")[1])
            return dict(decision="assembled-offline", live_verified=False, sha256=checksum, **stats)
    except FileExistsError:
        raise  # staging conflict: never clean, overwrite or compile into an occupied destination
    except (OSError, ValueError, KeyError, TypeError, plistlib.InvalidFileException, merge.MergeError,
            products.reuse.Miss, subprocess.SubprocessError) as exc:
        return dict(decision="fallback-full-universal", live_verified=False, reason=str(exc))
