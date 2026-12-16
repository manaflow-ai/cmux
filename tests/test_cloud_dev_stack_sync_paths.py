#!/usr/bin/env python3
"""cloud-dev-stack.sh syncs every file its Workers import.

`up` copies only SYNC_PATHS of scripts/cmux-next/cloud-dev-stack.sh to the dev VM, then builds the three Workers
that scripts/cmux-next/cloud-dev-stack/vm_stack.py names in PROJECTS. A Worker source that imports a file outside
SYNC_PATHS fails that build on the VM ("Could not resolve"), and the tag's stack never comes up.

This walks each Worker's imports from its wrangler `main`: relative specifiers, and bare ones that name a workspace
package inside SYNC_PATHS (through its package.json exports, main or module). Each resolved file must lie inside
SYNC_PATHS. Tests are not walked: the stack does not run them. No VM, no network. Run directly:
python3 tests/test_cloud_dev_stack_sync_paths.py
"""
from __future__ import annotations

import json
import pathlib
import posixpath
import re
import shlex
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts/cmux-next/cloud-dev-stack.sh"
HELPER = ROOT / "scripts/cmux-next/cloud-dev-stack/vm_stack.py"

SOURCE_EXTS = (".ts", ".tsx", ".mts", ".cts", ".js", ".mjs", ".cjs", ".jsx")
RESOLVE_EXTS = ("", *SOURCE_EXTS, ".json")
SPECIFIER = re.compile(
    r"""(?:\bfrom\s*|\bimport\s*\(?\s*|\brequire\s*\(\s*)["']([^"'\n]+)["']"""
)


def sync_paths() -> list[str]:
    for line in SCRIPT.read_text().splitlines():
        if line.startswith("SYNC_PATHS=("):
            return shlex.split(line[len("SYNC_PATHS=(") : line.rindex(")")])
    raise AssertionError("cloud-dev-stack.sh names no SYNC_PATHS=(...)")


def worker_dirs() -> dict[str, tuple[str, str]]:
    """PROJECTS of vm_stack.py: name -> (repo-relative directory, wrangler config file)."""
    text = HELPER.read_text()
    block = re.search(r"^PROJECTS = \{(.*?)^\}", text, re.S | re.M)
    if not block:
        raise AssertionError("vm_stack.py names no PROJECTS = {...}")
    found = re.findall(r'"(\w+)":\s*\("src/([^"]+)",\s*"([^"]+)"\)', block.group(1))
    if not found:
        raise AssertionError("vm_stack.py PROJECTS has no entries this test can read")
    return {name: (d, cfg) for name, d, cfg in found}


def wrangler_main(config: pathlib.Path) -> str:
    text = config.read_text()
    m = re.search(r'^\s*"main"\s*:\s*"([^"]+)"', text, re.M) or re.search(r'^main\s*=\s*"([^"]+)"', text, re.M)
    if not m:
        raise AssertionError(f"{config.relative_to(ROOT)} names no main")
    return m.group(1)


def inside(path: str, roots: list[str]) -> bool:
    return any(path == r or path.startswith(r + "/") for r in roots)


def resolve_file(rel: str) -> str | None:
    """A repo-relative path as a bundler would take it: exact, with an extension, or a directory's index."""
    for ext in RESOLVE_EXTS:
        if (ROOT / (rel + ext)).is_file():
            return rel + ext
    for ext in SOURCE_EXTS:
        if (ROOT / rel / ("index" + ext)).is_file():
            return f"{rel}/index{ext}"
    return None


def export_targets(value: object) -> list[str]:
    if isinstance(value, str):
        return [value]
    if isinstance(value, dict):
        return [t for v in value.values() for t in export_targets(v)]
    if isinstance(value, list):
        return [t for v in value for t in export_targets(v)]
    return []


def workspace_packages(roots: list[str]) -> dict[str, tuple[str, dict]]:
    """Package name -> (repo-relative directory, package.json) for every package.json inside the synced roots."""
    packages: dict[str, tuple[str, dict]] = {}
    for root in roots:
        for pj in (ROOT / root).rglob("package.json"):
            if "node_modules" in pj.parts:
                continue
            data = json.loads(pj.read_text())
            if isinstance(data.get("name"), str):
                packages[data["name"]] = (pj.parent.relative_to(ROOT).as_posix(), data)
    return packages


def package_entries(spec: str, packages: dict[str, tuple[str, dict]]) -> list[str] | None:
    """Repo-relative entry paths a bare specifier can reach in a workspace package, or None if it names none."""
    parts = spec.split("/")
    name = "/".join(parts[:2]) if spec.startswith("@") else parts[0]
    if name not in packages:
        return None
    pkg_dir, data = packages[name]
    sub = spec[len(name) :].lstrip("/")
    exports = data.get("exports")
    if isinstance(exports, dict) and any(k.startswith(".") for k in exports):
        key = "./" + sub if sub else "."
        targets = export_targets(exports[key]) if key in exports else export_targets(exports)
    elif exports is not None and not sub:
        targets = export_targets(exports)
    elif sub:
        targets = [sub]
    else:
        targets = [t for t in (data.get("module"), data.get("main")) if isinstance(t, str)] or ["index"]
    return [posixpath.normpath(posixpath.join(pkg_dir, t)) for t in targets if not t.endswith(".d.ts")]


def escapes(roots: list[str]) -> dict[str, list[str]]:
    """Worker name -> 'importer -> specifier (resolved)' lines for each import that leaves the synced roots."""
    packages = workspace_packages(roots)
    found: dict[str, list[str]] = {}
    for name, (wdir, cfg) in worker_dirs().items():
        bad: list[str] = []
        entry = posixpath.join(wdir, wrangler_main(ROOT / wdir / cfg))
        if not inside(entry, roots):
            bad.append(f"wrangler main {entry} is outside SYNC_PATHS")
        queue, seen = [entry], set()
        while queue:
            rel = queue.pop()
            if rel in seen:
                continue
            seen.add(rel)
            if not rel.endswith(SOURCE_EXTS) or not (ROOT / rel).is_file():
                continue
            for spec in SPECIFIER.findall((ROOT / rel).read_text(errors="replace")):
                if spec.startswith("."):
                    candidates = [posixpath.normpath(posixpath.join(posixpath.dirname(rel), spec))]
                else:
                    candidates = package_entries(spec, packages) or []
                for target in candidates:
                    if not inside(target, roots):
                        bad.append(f"{rel} -> {spec} ({target})")
                        continue
                    resolved = resolve_file(target)
                    if resolved:
                        queue.append(resolved)
        if bad:
            found[name] = sorted(set(bad))
    return found


class SyncPathsCoverWorkerImports(unittest.TestCase):
    def test_every_worker_import_is_synced(self) -> None:
        roots = sync_paths()
        bad = escapes(roots)
        if bad:
            self.fail(
                "cloud-dev-stack.sh does not sync files its Workers import; add their directory to SYNC_PATHS "
                f"(now {' '.join(roots)}):\n"
                + "\n".join(f"  {w}: {line}" for w, lines in bad.items() for line in lines)
            )

    def test_walk_reaches_each_worker(self) -> None:
        """The walk is not vacuous: each Worker's entry exists and reaches more than itself."""
        for name, (wdir, cfg) in worker_dirs().items():
            entry = ROOT / wdir / wrangler_main(ROOT / wdir / cfg)
            self.assertTrue(entry.is_file(), f"{name}: {entry} is missing")
            self.assertTrue(SPECIFIER.search(entry.read_text()), f"{name}: {entry} imports nothing this test reads")

    def test_detects_an_escape(self) -> None:
        """Dropping the mobile Worker's directory's sibling contract/ from the roots must report it."""
        roots = [r for r in sync_paths() if r != "cmux-next-ios/contract"]
        bad = escapes(roots)
        self.assertIn("mobile", bad)
        self.assertTrue(any("contract/telemetry/" in line for line in bad["mobile"]), bad["mobile"])


if __name__ == "__main__":
    unittest.main()
