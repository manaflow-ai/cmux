#!/usr/bin/env python3
"""Holds the UI shell's scene tables to its hosts (Linux, no Swift build).

Prototypes/UiLayerHost has one executable per host (cmux-ui-layer, the leaf shell; cmux-ui-home, cmux-ui-settings,
cmux-ui-cloud, one heavy module each). Each host's scenes are its `UiShellScene(name: "...")` lines. This check fails
when:

- a scene in scripts/cmux-next/ui-preview-worker.py's tables (SHELL_SCENES, HEAVY_SCENES, HEAVY_HOST_SOURCES,
  SWIFT_SCENES) is drawn by no host, or by another host than the table says;
- a host's scene is in no table (a push to its module would never shoot it);
- a host product (an executable whose target links UiShellShootKit) is missing from scripts/ci/ui-shell-shoot.sh's
  HOST_PRODUCTS, the list the "ui shells build" CI job builds.

`--product-for SCENE` prints the host product that draws SCENE (ui-shell-shoot.sh picks the one product to build).
`--json` prints every host's product, target and scenes.
"""

from __future__ import annotations

import argparse
import importlib.util
import json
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
PRODUCTS_RE = re.compile(r"^HOST_PRODUCTS=\(([^)]*)\)", re.M)


def hosts(package: Path = PACKAGE) -> dict[str, dict]:
    """Each host product: its target, its source folder and the scenes it draws, in source order."""
    manifest = (package / "Package.swift").read_text(encoding="utf-8")
    targets = {name: (body, path) for name, body, path in TARGET_RE.findall(manifest)}
    found: dict[str, dict] = {}
    for product, target in EXECUTABLE_RE.findall(manifest):
        body, path = targets.get(target, ("", ""))
        if '"UiShellShootKit"' not in body:
            continue
        scenes: list[str] = []
        for source in sorted((package / path).rglob("*.swift")):
            code = "\n".join(line for line in source.read_text(encoding="utf-8").splitlines()
                             if not line.lstrip().startswith("//"))
            for name in SCENE_RE.findall(code):
                if name not in scenes:
                    scenes.append(name)
        found[product] = {"target": target, "path": path, "scenes": scenes}
    return found


def ci_products(script: Path = SHOOT_SCRIPT) -> list[str]:
    match = PRODUCTS_RE.search(script.read_text(encoding="utf-8"))
    return match.group(1).split() if match else []


def load_worker():
    spec = importlib.util.spec_from_file_location("ui_preview_worker", WORKER)
    module = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = module
    spec.loader.exec_module(module)
    return module


def problems(found: dict[str, dict], worker, products: list[str]) -> list[str]:
    out: list[str] = []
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
        if product not in found:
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
        print(json.dumps(found, indent=2, sort_keys=True))
        return 0
    bad = problems(found, load_worker(), ci_products())
    for line in bad:
        print(f"check-ui-shell-scenes: {line}", file=sys.stderr)
    if bad:
        return 1
    count = sum(len(host["scenes"]) for host in found.values())
    print(f"check-ui-shell-scenes: {count} scenes in {len(found)} hosts match the worker tables and the CI job")
    return 0


if __name__ == "__main__":
    sys.exit(main())
