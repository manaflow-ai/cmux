#!/usr/bin/env python3
"""Every Cloud op this client can send must be one cmux-platform defines.

Why (2026-12-01): cmux#69333 made the Cloud start send `cloud.machine.place`. It was missing from
the `cmux/cloud` app's served ops, so every production chat start failed with "cmux/cloud has no op
cloud.machine.place" until the revert cmux#70646. cmux#71066 checks the client against this repo's
catalog and manifest. This script checks the other boundary: the client against the server.

Which ops the client can send (this repo):
  - every `cloud.*` op of backend/catalog/cloud-operations.json (cmux-cloud-wire is generated from it),
  - every op the `cmux/cloud` app serves (first-party-apps/cloud/cmux-app.v2.json serves.ops),
  - every hand-written `const NAME|OP|*_OP: &str = "cloud.…"` in non-test Rust under cmux-tui/crates.

Which ops cmux-platform defines (a checkout of it, passed as --platform): the first string argument of
an op definition call (`cloudMutation("cloud.…"`, `cloudRead(`, `vmDef(`, `def(`, `internal(`) or a
`name: "cloud.…"` field, in non-test TypeScript under src/.

cmux-platform is a separate private repo, so a plain test here cannot read it. The workflow
cloud-ops-served-by-platform.yml checks it out with the app token cloud-vm-image-roll.yml already uses,
then runs this script. tests/test_cloud_ops_served_by_platform.py tests the readers on fixtures.

An op the client sends ahead of the server is allowed only in AHEAD_WITH_FALLBACK, with what the
client does when the server says "unknown op". Removing a line once the platform ships the op is
the fix.

It also says when the client's copy of the platform's spec (cmux-tui/crates/cmux-cloud-client/openapi.json) is
behind the platform's own: a notice, never a red, since nothing breaks until a caller needs what is missing. On
2026-12-25 the copy was four weeks old and two routes it lacked were called by hand.
"""

from __future__ import annotations

import argparse
import json
import re
import sys
from pathlib import Path

AHEAD_WITH_FALLBACK: dict[str, str] = {
    "cloud.machine.place": (
        "cmux-platform#3568 retired the op with Cloud v1 chat placement (a deliberate removal), so the client "
        "still sends it first; cmux-cloud-start-core create_flow.rs fallback_op treats an unknown-op answer "
        "(all its wordings) as a cue to send cloud.machine.create with the same args and a key of its own, "
        "cmux#72273"
    ),
    "cloud.agent.record.read": (
        "acpmux hub/earned_events.rs: a contract ahead of the platform (its doc says so); CloudRecords is "
        "built only in tests, so no shipped path sends it yet"
    ),
}

OP = r"cloud\.[a-z0-9_]+(?:\.[a-z0-9_]+)+"
PLATFORM_DEF = re.compile(
    r"\b(?:cloudMutation|cloudRead|cloudQuery|vmDef|def|internal)\(\s*\"(" + OP + r")\"" r"|\bname:\s*\"(" + OP + r")\""
)
RUST_CONST = re.compile(r"\bconst\s+(?:NAME|OP|[A-Z0-9_]+_OP)\s*:\s*&(?:'static\s+)?str\s*=\s*\"(" + OP + r")\"")


def platform_ops(platform: Path) -> set[str]:
    src = platform / "src"
    if not src.is_dir():
        raise SystemExit(f"{platform} has no src/: pass a cmux-platform checkout")
    found: set[str] = set()
    for path in src.rglob("*.ts"):
        if ".test." in path.name or "/test/" in path.as_posix():
            continue
        for a, b in PLATFORM_DEF.findall(path.read_text(encoding="utf-8", errors="replace")):
            found.add(a or b)
    return found


def is_rust_test(path: Path) -> bool:
    parts = path.parts
    return path.name.endswith("_tests.rs") or path.name == "tests.rs" or "tests" in parts or "benches" in parts


def client_ops(root: Path) -> dict[str, str]:
    """op -> where the client names it (first place found)."""
    out: dict[str, str] = {}
    catalog = json.loads((root / "backend/catalog/cloud-operations.json").read_text(encoding="utf-8"))
    for op in catalog["operations"]:
        if op.startswith("cloud."):
            out.setdefault(op, "backend/catalog/cloud-operations.json")
    manifest = json.loads((root / "first-party-apps/cloud/cmux-app.v2.json").read_text(encoding="utf-8"))
    for op in manifest["serves"]["ops"]:
        if op.startswith("cloud."):
            out.setdefault(op, "first-party-apps/cloud/cmux-app.v2.json serves.ops")
    crates = root / "cmux-tui/crates"
    for path in sorted(crates.rglob("*.rs")):
        rel = path.relative_to(root)
        if is_rust_test(rel) or "/generated/" in rel.as_posix():
            continue
        for n, line in enumerate(path.read_text(encoding="utf-8", errors="replace").splitlines(), 1):
            m = RUST_CONST.search(line)
            if m:
                out.setdefault(m.group(1), f"{rel}:{n}")
    return out


def problems(client: dict[str, str], served: set[str]) -> list[str]:
    out = []
    for op, where in sorted(client.items()):
        if op in served or op in AHEAD_WITH_FALLBACK:
            continue
        out.append(f"{op} ({where}) is not an op cmux-platform defines")
    for op in sorted(AHEAD_WITH_FALLBACK):
        if op in served:
            out.append(f"{op} is in AHEAD_WITH_FALLBACK but cmux-platform now defines it: remove the line")
    return out


CLIENT_SPEC = "cmux-tui/crates/cmux-cloud-client"


def operations(spec: dict, tags: set[str]) -> dict[str, str]:
    """"METHOD /path" -> what a caller sends and gets back: parameters, body and 2xx answers, each schema they reach
    written out. Refusals stay out: the client reads them all the same way, whatever their schema."""
    schemas = spec.get("components", {}).get("schemas", {})

    def reached(node, seen: set[str]) -> set[str]:
        for value in node.values() if isinstance(node, dict) else node if isinstance(node, list) else ():
            reached(value, seen)
        ref = node.get("$ref") if isinstance(node, dict) else None
        name = ref.rsplit("/", 1)[-1] if isinstance(ref, str) else None
        if name and name not in seen:
            seen.add(name)
            reached(schemas.get(name), seen)
        return seen

    out = {}
    for path, methods in spec["paths"].items():
        for method, op in methods.items():
            if not isinstance(op, dict) or not set(op.get("tags", [])[:1]) & tags:
                continue
            shape = {"parameters": op.get("parameters"), "body": op.get("requestBody"),
                     "answers": {c: r for c, r in op.get("responses", {}).items() if c.startswith("2")}}
            shape["schemas"] = {n: schemas.get(n) for n in reached(shape, set())}
            out[f"{method.upper()} {path}"] = json.dumps(shape, sort_keys=True)
    return out


def without_words(spec):
    """The spec without its descriptions: rewording one changes no call."""
    if isinstance(spec, dict):
        return {k: without_words(v) for k, v in spec.items() if not (k == "description" and isinstance(v, str))}
    return [without_words(v) for v in spec] if isinstance(spec, list) else spec


def spec_behind(root: Path, platform: Path) -> str | None:
    """How the client's copy differs from the platform's spec, or None when it does not or cannot be compared. The
    names of routes this repo does not have yet stay out: its logs are public and cmux-platform is not."""
    crate = root / CLIENT_SPEC
    try:
        tags = {t for line in (crate / "tags.txt").read_text(encoding="utf-8").splitlines()
                if (t := line.split("#")[0].strip())}
        ours, theirs = (operations(without_words(json.loads(p.read_text(encoding="utf-8"))), tags)
                        for p in (crate / "openapi.json", platform / "openapi.json"))
    except (OSError, ValueError, KeyError, AttributeError) as error:
        return f"the client's spec was not compared: {type(error).__name__}"
    parts = [(f"{len(theirs.keys() - ours.keys())} routes missing here", theirs.keys() - ours.keys(), False),
             ("changed", {r for r in ours.keys() & theirs.keys() if ours[r] != theirs[r]}, True),
             ("gone from the platform", ours.keys() - theirs.keys(), True)]
    said = [what + (f" ({len(routes)}): {', '.join(sorted(routes)[:5])}{', ...' if len(routes) > 5 else ''}"
                    if named else "") for what, routes, named in parts if routes]
    if not said:
        return None
    return (f"{CLIENT_SPEC}/openapi.json is behind cmux-platform's: {'; '.join(said)}. To catch up: "
            f"{CLIENT_SPEC}/scripts/update-spec.sh")


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--platform", type=Path, required=True, help="a cmux-platform checkout")
    parser.add_argument("--root", type=Path, default=Path(__file__).resolve().parents[2])
    args = parser.parse_args(argv)
    served = platform_ops(args.platform)
    if len(served) < 20:
        print(f"read only {len(served)} ops from {args.platform}: the reader no longer matches its op definitions")
        return 1
    behind = spec_behind(args.root, args.platform)
    print(f"::notice title=Cloud client spec::{behind}" if behind else "the client's spec is the platform's")
    client = client_ops(args.root)
    found = problems(client, served)
    print(f"{len(client)} client Cloud ops, {len(served)} cmux-platform ops, {len(found)} problems")
    for line in found:
        print(f"  {line}")
    if found:
        print("Fix: land the op in cmux-platform first (and let it deploy), or give the client a fallback and add it "
              "to AHEAD_WITH_FALLBACK in scripts/ci/cloud_ops_served_by_platform.py with that fallback.")
    return 1 if found else 0


if __name__ == "__main__":
    sys.exit(main())
