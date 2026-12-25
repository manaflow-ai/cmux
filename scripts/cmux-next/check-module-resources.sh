#!/usr/bin/env bash
# Fails when a CmuxNext target uses `Bundle.module` (or `bundle: .module`) or
# holds resource files (.xcstrings, Resources/) without declaring `resources:`
# in Package.swift. Without the declaration SwiftPM generates no module bundle
# and the build fails with "'module' is inaccessible" only after a full compile.
# Test targets that `@testable import` another module may use that module's
# bundle and are skipped when they hold no resource files of their own.
# Usage: scripts/cmux-next/check-module-resources.sh [package-dir]
set -euo pipefail
pkg="${1:-$(git rev-parse --show-toplevel)/Packages/macOS/CmuxNext}"
exec python3 - "$pkg" <<'PY'
import multiprocessing, os, pathlib, re, sys, threading

pkg = pathlib.Path(sys.argv[1])
manifest = (pkg / "Package.swift").read_text(encoding="utf-8")
uses_module = re.compile(r"Bundle\.module|bundle:\s*\.module")


def code_from_bytes(raw):
    """Source text without // comments, so doc comments that mention Bundle.module do not count."""
    text = raw.decode("utf-8", errors="ignore")
    if "//" not in text:
        return text
    return "\n".join(line.split("//", 1)[0] for line in text.splitlines())


def _scan_module_swift_chunk(items):
    hits = []
    for tidx, full, rel in items:
        try:
            with open(full, "rb") as handle:
                raw = handle.read()
        except OSError:
            continue
        if b".module" not in raw:
            continue
        c = code_from_bytes(raw)
        if uses_module.search(c):
            hits.append((tidx, rel, "@testable import" in c))
    return hits


targets = []
all_swift = []
for m in re.finditer(r'\.(target|testTarget)\(\s*name:\s*"([^"]+)"(.*?)\n        \)', manifest, re.S):
    kind, name, body = m.groups()
    src = pkg / ("Tests" if kind == "testTarget" else "Sources") / name
    if not src.is_dir() or "resources:" in body:
        continue
    # A target on StringCatalogsPlugin builds each `<Table>.xcstrings.d/` (one file per key,
    # scripts/cmux-next/string_catalogs.py) into a table SwiftPM processes as the module's resource:
    # its entry files are plugin inputs, and the plugin's table gives it a module bundle.
    plugin_built = "StringCatalogsPlugin" in body
    src_str = str(src)
    src_prefix = src_str.rstrip(os.sep) + os.sep
    prefix_len = len(src_prefix)
    resources = []
    bundled = False
    tidx = len(targets)
    for dirpath, _dirs, filenames in os.walk(src_str):
        rel_dir = "" if dirpath == src_str else dirpath[prefix_len:]
        dir_parts = rel_dir.split(os.sep) if rel_dir else ()
        in_plugin_dir = plugin_built and any(part.endswith(".xcstrings.d") for part in dir_parts)
        in_resources_dir = "Resources" in dir_parts
        if in_plugin_dir and not in_resources_dir:
            for fn in filenames:
                if not bundled and os.path.isfile(os.path.join(dirpath, fn)):
                    bundled = True
                if fn.endswith(".swift"):
                    full = os.path.join(dirpath, fn)
                    all_swift.append((tidx, full, f"{rel_dir}/{fn}" if rel_dir else fn))
            continue
        for fn in filenames:
            if in_plugin_dir and not bundled and os.path.isfile(os.path.join(dirpath, fn)):
                bundled = True
            if in_resources_dir or (fn.endswith(".xcstrings") and not in_plugin_dir):
                full = os.path.join(dirpath, fn)
                if os.path.isfile(full):
                    resources.append(f"{rel_dir}/{fn}" if rel_dir else fn)
            if fn.endswith(".swift"):
                full = os.path.join(dirpath, fn)
                all_swift.append((tidx, full, f"{rel_dir}/{fn}" if rel_dir else fn))
    targets.append((kind, name, resources, bundled))

users_by_target = [[] for _ in targets]
testable_by_target = [False] * len(targets)
workers = min(os.cpu_count() or 1, 8)
if (
    len(all_swift) >= 256
    and workers >= 2
    and threading.active_count() == 1
    and getattr(sys.modules.get(__name__), "_scan_module_swift_chunk", None) is _scan_module_swift_chunk
):
    chunk_size = max(64, (len(all_swift) + workers * 4 - 1) // (workers * 4))
    chunks = [all_swift[i:i + chunk_size] for i in range(0, len(all_swift), chunk_size)]
    try:
        ctx = multiprocessing.get_context("fork")
        with ctx.Pool(processes=workers) as pool:
            parts = pool.map(_scan_module_swift_chunk, chunks)
            pool.close()
            pool.join()
    except (OSError, ValueError):
        parts = [_scan_module_swift_chunk(all_swift)]
else:
    parts = [_scan_module_swift_chunk(all_swift)]

for part in parts:
    for tidx, rel, has_testable in part:
        users_by_target[tidx].append(rel)
        if has_testable:
            testable_by_target[tidx] = True

failures = []
for tidx, (kind, name, resources, bundled) in enumerate(targets):
    users = users_by_target[tidx]
    testable = kind == "testTarget" and testable_by_target[tidx]
    if resources or (users and not testable and not bundled):
        what = ", ".join(sorted(set(resources or users))[:4])
        failures.append(f"{name}: declares no resources: but has {what}")
for f in failures:
    print(f"check-module-resources: {f}", file=sys.stderr)
if failures:
    print("Add `resources: [.process(...)]` to these targets in Package.swift.", file=sys.stderr)
    sys.exit(1)
print("check-module-resources: ok")
PY
