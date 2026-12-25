#!/usr/bin/env python3
"""Holds the UI shell's scene tables to its hosts (Linux, no Swift build).

Prototypes/UiLayerHost has one executable per host (cmux-ui-layer, the leaf shell; cmux-ui-home, cmux-ui-settings,
cmux-ui-cloud, one heavy module each). Each host's scenes are its `UiShellScene(name: "...")` lines. This check fails
when:

- a scene in scripts/cmux-next/ui-preview-worker.py's tables (SHELL_SCENES, HEAVY_SCENES, HEAVY_HOST_SOURCES,
  SWIFT_SCENES) is drawn by no host, or by another host than the table says;
- a host's scene is in no table (a push to its module would never shoot it);
- a host product (an executable whose target links UiShellShootKit) is missing from scripts/ci/ui-shell-shoot.sh's
  HOST_PRODUCTS, the list the "ui shells build" CI job builds;
- the gallery (cmux-ui-gallery, every host's scenes in one app) leaves out a host's scenes.

A host's scenes are read from its own folder and from the folders of the local library targets it depends on (each
host's scenes are a `Ui*Scenes` library, so the gallery links the same ones).

`--product-for SCENE` prints the host product that draws SCENE (ui-shell-shoot.sh picks the one product to build).
`--json` prints every host's product, target and scenes.
"""

from __future__ import annotations

import argparse
import importlib.util
import json
import os
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
PACKAGE = ROOT / "Prototypes" / "UiLayerHost"
SHOOT_SCRIPT = ROOT / "scripts" / "ci" / "ui-shell-shoot.sh"
WORKER = ROOT / "scripts" / "cmux-next" / "ui-preview-worker.py"

SCENE_RE = re.compile(r'UiShellScene\(\s*name:\s*"([^"]+)"')
EXECUTABLE_RE = re.compile(r'\.executable\(\s*name:\s*"([^"]+)"\s*,\s*targets:\s*\[\s*"([^"]+)"')
TARGET_RE = re.compile(r'\.executableTarget\(\s*name:\s*"([^"]+)"(.*?)path:\s*"([^"]+)"', re.S)
LIBRARY_RE = re.compile(r'\.target\(\s*name:\s*"([^"]+)"(.*?)path:\s*"([^"]+)"', re.S)
GALLERY_PRODUCT = "cmux-ui-gallery"
PRODUCTS_RE = re.compile(r"^HOST_PRODUCTS=\(([^)]*)\)", re.M)


def scenes_in(folder: Path) -> list[str]:
    """The `UiShellScene(name: "...")` names in FOLDER's Swift files (comments skipped), in source order."""
    scenes: list[str] = []
    swift_paths: list[str] = []
    stack = [os.fspath(folder)]
    while stack:
        cur = stack.pop()
        try:
            with os.scandir(cur) as it:
                for entry in it:
                    try:
                        if entry.is_dir(follow_symlinks=False):
                            stack.append(entry.path)
                        elif entry.name.endswith(".swift"):
                            swift_paths.append(entry.path)
                    except OSError:
                        pass
        except OSError:
            pass
    swift_paths.sort(key=lambda p: p.split("/"))
    for full_path in swift_paths:
        with open(full_path, "rb") as fh:
            raw = fh.read()
        if b"UiShellScene" not in raw:
            continue
        code = "\n".join(line for line in raw.decode("utf-8").splitlines()
                         if not line.lstrip().startswith("//"))
        for name in SCENE_RE.findall(code):
            if name not in scenes:
                scenes.append(name)
    return scenes


def manifest_targets(package: Path = PACKAGE) -> tuple[str, dict[str, tuple[str, str]], dict[str, tuple[str, str]]]:
    manifest = (package / "Package.swift").read_text(encoding="utf-8")
    executables = {name: (body, path) for name, body, path in TARGET_RE.findall(manifest)}
    libraries = {name: (body, path) for name, body, path in LIBRARY_RE.findall(manifest)}
    return manifest, executables, libraries


def target_scenes(body: str, path: str, libraries: dict[str, tuple[str, str]], package: Path) -> list[str]:
    """A target's scenes: its own folder's, then each local library it depends on (a `Ui*Scenes` target)."""
    scenes = scenes_in(package / path)
    for library, (_, library_path) in libraries.items():
        if f'"{library}"' in body:
            scenes += [name for name in scenes_in(package / library_path) if name not in scenes]
    return scenes


def hosts(package: Path = PACKAGE) -> dict[str, dict]:
    """Each host product: its target, its source folder and the scenes it draws, in source order. The gallery is
    not a host (it draws every host's scenes): see gallery()."""
    manifest, targets, libraries = manifest_targets(package)
    found: dict[str, dict] = {}
    for product, target in EXECUTABLE_RE.findall(manifest):
        body, path = targets.get(target, ("", ""))
        if '"UiShellShootKit"' not in body or product == GALLERY_PRODUCT:
            continue
        found[product] = {"target": target, "path": path, "scenes": target_scenes(body, path, libraries, package)}
    return found


def gallery(package: Path = PACKAGE) -> dict | None:
    """The gallery product's target and the scenes it links, or None when the manifest has no gallery."""
    manifest, targets, libraries = manifest_targets(package)
    for product, target in EXECUTABLE_RE.findall(manifest):
        if product == GALLERY_PRODUCT:
            body, path = targets.get(target, ("", ""))
            return {"target": target, "path": path, "scenes": target_scenes(body, path, libraries, package)}
    return None


def ci_products(script: Path = SHOOT_SCRIPT) -> list[str]:
    match = PRODUCTS_RE.search(script.read_text(encoding="utf-8"))
    return match.group(1).split() if match else []


def load_worker():
    spec = importlib.util.spec_from_file_location("ui_preview_worker", WORKER)
    module = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = module
    spec.loader.exec_module(module)
    return module


def problems(found: dict[str, dict], worker, products: list[str], gallery_host: dict | None = None) -> list[str]:
    out: list[str] = []
    if gallery_host is not None:
        for product, host in found.items():
            missing = [scene for scene in host["scenes"] if scene not in gallery_host["scenes"]]
            if missing:
                out.append(f"the gallery {GALLERY_PRODUCT} does not link {product}'s scenes {missing}: add its "
                           f"Ui*Scenes library to the {gallery_host['target']} target and UiGalleryCatalog")
    drawn_by = {scene: product for product, host in found.items() for scene in host["scenes"]}
    shell = worker.SHELL_PRODUCT
    if shell not in found:
        out.append(f"the leaf shell {shell} is not a UiShellShootKit host in {PACKAGE.relative_to(ROOT)}/Package.swift")
    for scene in worker.SHELL_SCENES:
        if drawn_by.get(scene) != shell:
            out.append(f"SHELL_SCENES {scene!r} is drawn by {drawn_by.get(scene) or 'no host'}, not {shell}")
    for scene, product in worker.HEAVY_SCENES.items():
        if drawn_by.get(scene) != product:
            out.append(f"HEAVY_SCENES {scene!r} is drawn by {drawn_by.get(scene) or 'no host'}, not {product}")
    targets = {host["target"]: product for product, host in found.items()}
    for target, scenes in worker.HEAVY_HOST_SOURCES.items():
        for scene in scenes:
            if target not in targets or scene not in found[targets[target]]["scenes"]:
                out.append(f"HEAVY_HOST_SOURCES {target} has no scene {scene!r}")
    mapped = {scene for scenes in worker.SWIFT_SCENES.values() for scene in scenes}
    for module, scenes in worker.SWIFT_SCENES.items():
        for scene in scenes:
            if scene not in drawn_by:
                out.append(f"SWIFT_SCENES[{module!r}] {scene!r} is drawn by no host")
    tabled = set(worker.SHELL_SCENES) | set(worker.HEAVY_SCENES)
    for scene, product in drawn_by.items():
        if scene not in tabled:
            out.append(f"{product}'s scene {scene!r} is in neither SHELL_SCENES nor HEAVY_SCENES")
        if scene not in mapped:
            out.append(f"{product}'s scene {scene!r} is in no SWIFT_SCENES module: no push would shoot it")
    for product in found:
        if product not in products:
            out.append(f"host {product} is not in {SHOOT_SCRIPT.relative_to(ROOT)} HOST_PRODUCTS (the CI job builds those)")
    for product in products:
        if product not in found and product != GALLERY_PRODUCT:
            out.append(f"HOST_PRODUCTS {product} is not a UiShellShootKit host")
    return out


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--product-for", metavar="SCENE")
    parser.add_argument("--json", action="store_true")
    args = parser.parse_args(argv)
    found = hosts()
    if args.product_for:
        for product, host in found.items():
            if args.product_for in host["scenes"]:
                print(product)
                return 0
        known = ", ".join(scene for host in found.values() for scene in host["scenes"])
        print(f"check-ui-shell-scenes: no host draws {args.product_for!r}; scenes: {known}", file=sys.stderr)
        return 2
    if args.json:
        print(json.dumps({**found, **({GALLERY_PRODUCT: gallery()} if gallery() else {})}, indent=2, sort_keys=True))
        return 0
    bad = problems(found, load_worker(), ci_products(), gallery())
    for line in bad:
        print(f"check-ui-shell-scenes: {line}", file=sys.stderr)
    if bad:
        return 1
    count = sum(len(host["scenes"]) for host in found.values())
    print(f"check-ui-shell-scenes: {count} scenes in {len(found)} hosts match the worker tables and the CI job")
    return 0


if __name__ == "__main__":
    sys.exit(main())
