#!/usr/bin/env python3
"""Keep the dev profile's build-time-only packages at opt-level 0.

`[profile.dev.package."*"] opt-level = 3` in Cargo.toml optimizes every dependency, and
Cargo ranks a `package."*"` entry above `build-override`, so proc macros, build scripts and
everything only they use (syn, serde_derive, bindgen, naga, ...) were optimized too. They run
for seconds in a build, but optimizing them cost most of a cold build's unit time
(2026-11-30, acpmux + cmux-tui-core cold dev build on a 16-core lane VM: see the PR).

A named `[profile.dev.package.NAME]` beats `"*"`, so this script writes one opt-level 0 entry
per package that the workspace only ever compiles for the host (never into a binary or test).
A package compiled for both sides keeps opt-level 3: a profile entry applies to both.

    scripts/dev-host-opt0.py           # rewrite the block in Cargo.toml
    scripts/dev-host-opt0.py --check   # exit 1 if the block is stale (new or dropped macro)
"""

import json
import pathlib
import subprocess
import sys

ROOT = pathlib.Path(__file__).resolve().parent.parent
MANIFEST = ROOT / "Cargo.toml"
BEGIN = "# >>> dev-host-opt0 (scripts/dev-host-opt0.py writes this block; do not edit by hand) >>>"
END = "# <<< dev-host-opt0 <<<"


def unit_graph():
    out = subprocess.run(
        ["cargo", "build", "--workspace", "--all-targets", "--unit-graph", "-Z", "unstable-options"],
        cwd=ROOT,
        env={**__import__("os").environ, "RUSTC_BOOTSTRAP": "1"},
        check=True,
        capture_output=True,
        text=True,
    ).stdout
    return json.loads(out)


def host_only_packages(graph):
    units = graph["units"]

    def pkg(i):
        spec = units[i]["pkg_id"].split("#")[-1]
        name, _, version = spec.rpartition("@")
        return name.split("/")[-1] or spec, version

    # Everything reachable from the roots without crossing into a proc macro or build script is
    # compiled for the target (binaries, libraries, tests); whatever remains is build-time only.
    target_side, stack = set(), list(graph["roots"])
    while stack:
        i = stack.pop()
        if i in target_side or units[i]["target"]["kind"] in (["proc-macro"], ["custom-build"]):
            continue
        target_side.add(i)
        stack.extend(d["index"] for d in units[i]["dependencies"])
    on_target = {pkg(i) for i in target_side}
    every = {pkg(i) for i in range(len(units))}
    local = {pkg(i) for i in range(len(units)) if units[i]["pkg_id"].startswith("path+")}
    host = every - on_target - local
    specs = set()
    for name, version in host:
        # A name with a version on the target (syn 2 in the source-scan tests) gets only its
        # build-time versions, by exact version; otherwise the bare name survives bumps.
        if any(n == name for n, _ in on_target):
            specs.add(f"{name}@{version}")
        else:
            specs.add(name)
    return sorted(specs)


def block(names):
    lines = [BEGIN]
    for n in names:
        lines += [f'[profile.dev.package."{n}"]', "opt-level = 0", ""]
    lines[-1] = END
    return "\n".join(lines)


def main():
    text = MANIFEST.read_text()
    want = block(host_only_packages(unit_graph()))
    if BEGIN in text:
        head, rest = text.split(BEGIN, 1)
        new = head + want + rest.split(END, 1)[1]
    else:
        new = text.rstrip("\n") + "\n\n" + want + "\n"
    if "--check" in sys.argv:
        if new != text:
            print("dev-host-opt0: Cargo.toml's block is stale; run cmux-tui/scripts/dev-host-opt0.py", file=sys.stderr)
            return 1
        return 0
    MANIFEST.write_text(new)
    return 0


if __name__ == "__main__":
    sys.exit(main())
