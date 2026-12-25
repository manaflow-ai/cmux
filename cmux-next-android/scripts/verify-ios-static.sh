#!/usr/bin/env bash
# Agent-safe iOS verification. No Xcode, Simulator, device, app launch, or focus changes.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$ROOT"

echo "== iOS FlowSuite manifest =="
python3 - <<'PY'
import json
from pathlib import Path

root = Path("cmux-next-ios/FlowSuite")
manifest = json.loads((root / "flows.json").read_text())
flows = list(manifest.get("flows", []))
ids = [f.get("id") for f in flows]
if not all(isinstance(i, str) and i for i in ids):
    raise SystemExit("flows.json contains a flow without a non-empty id")
if len(ids) != len(set(ids)):
    raise SystemExit("flows.json contains duplicate flow ids")
for path in sorted((root / "flows").glob("*.json")):
    flow = json.loads(path.read_text())
    fid = flow.get("id")
    if not isinstance(fid, str) or not fid:
        raise SystemExit(f"{path}: flow has no non-empty id")
    if path.stem != fid:
        raise SystemExit(f"{path}: filename must match flow id {fid!r}")
    if fid in ids:
        raise SystemExit(f"duplicate flow id across manifest and folder: {fid}")
    ids.append(fid)
for f in flows:
    for key in ("source", "kit", "ui", "paths"):
        if key in f and not isinstance(f[key], list):
            raise SystemExit(f"{f['id']}: {key} must be an array")
print(f"flows={len(ids)} manifest={len(flows)} folder={len(ids) - len(flows)}")
PY

# The complete FlowSuite checker follows the Rust FFI closure through Git history and can be slow in a
# checkout with a large object database. Keep it opt-in for agent sessions and bound it so verification
# cannot turn into a polling loop or an unbounded wait.
if [[ "${VERIFY_IOS_FLOWSUITE:-0}" == 1 ]]; then
  echo "== complete FlowSuite checker (bounded) =="
  python3 - <<'PY'
import subprocess, sys
try:
    result = subprocess.run(
        [sys.executable, "-I", "cmux-next-ios/FlowSuite/test_select_flows.py"],
        check=False, text=True,
        timeout=int(__import__("os").environ.get("VERIFY_IOS_FLOWSUITE_TIMEOUT", "120")),
    )
except subprocess.TimeoutExpired:
    raise SystemExit("UNVERIFIED: FlowSuite checker exceeded its bounded timeout")
raise SystemExit(result.returncode)
PY
else
  echo "FlowSuite full checker skipped (set VERIFY_IOS_FLOWSUITE=1 to run it)"
fi

echo "== iOS package manifest parse =="
python3 - <<'PY'
from pathlib import Path
import re

manifest = Path("cmux-next-ios/CmuxMobileKit/Package.swift").read_text()
# Package target declarations are indented eight spaces. Deeper `.target(name:)` entries are dependencies.
targets = re.findall(r"^        \.(?:target|testTarget)\(name:\s*\"([^\"]+)\"", manifest, re.M)
products = re.findall(r"\.library\(name:\s*\"([^\"]+)\"", manifest)
if not targets or not products:
    raise SystemExit("Package.swift did not expose expected targets/products")
if len(targets) != len(set(targets)):
    raise SystemExit("Package.swift contains duplicate target names")
print(f"targets={len(targets)} products={len(products)}")
PY

echo "== iOS source inventory =="
python3 - <<'PY'
from pathlib import Path
root = Path("cmux-next-ios")
swift = list(root.rglob("*.swift"))
ui = [p for p in swift if p.is_relative_to(root / "UITests")]
kit = [p for p in swift if p.is_relative_to(root / "CmuxMobileKit")]
print(f"swift_files={len(swift)} kit_files={len(kit)} ui_test_files={len(ui)}")
if not kit or not ui:
    raise SystemExit("iOS source inventory is unexpectedly empty")
PY

echo "iOS static verification passed"
