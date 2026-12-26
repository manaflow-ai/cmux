#!/usr/bin/env python3
"""scripts/ios-live/host.sh: the warm keeper builds nothing when nothing its build reads changed (warm_same).

In one week 701 of 1,292 warm builds ran at a tip whose app, packages, FFI crates and build scripts were the ones the slot
was already built from. warm_same decides it, here from host.sh itself against a scratch mirror; anything it cannot tell is
a build. Installing the kept app needs a simulator, so that half (_carry) is not run here.
"""
from __future__ import annotations

import json
import os
import re
import shutil
import subprocess
import tempfile
import tomllib
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
HOST = (ROOT / "scripts" / "ios-live" / "host.sh").read_text()
OUTSIDE = re.search(r"^ffi_outside=\((.*)\)$", HOST, re.M).group(1).split()
# The fixed paths warm_same compares, as host.sh writes them (globs left out).
NAMED = [p for p in re.search(r'"\$\{ffi_outside\[@\]\}" (.*?) >/dev/null', HOST, re.S).group(1).replace("\\\n", " ").split() if "'" not in p]
GIT = ["git", "-c", "user.name=t", "-c", "user.email=t@t", "-c", "commit.gpgsign=false"]


def manifest(crate: str) -> dict:
    return tomllib.loads((ROOT / crate / "Cargo.toml").read_text())


def ffi_crates() -> set[str]:
    """The phone library's crates: cmux-next-ios/rust's own and every path crate they build with (not dev-dependencies)."""
    todo = [str(p.parent.relative_to(ROOT)) for p in (ROOT / "cmux-next-ios/rust/crates").glob("*/Cargo.toml")]
    seen: set[str] = set()
    while todo:
        crate = todo.pop()
        if crate in seen:
            continue
        seen.add(crate)
        data = manifest(crate)
        tables = [data, *data.get("target", {}).values()]
        for name, spec in ((n, s) for t in tables for k in ("dependencies", "build-dependencies") for n, s in t.get(k, {}).items()):
            base = crate
            if isinstance(spec, dict) and spec.get("workspace"):
                base = next(str(p) for p in Path(crate).parents if (ROOT / p / "Cargo.toml").exists() and "workspace" in manifest(str(p)))
                spec = manifest(base)["workspace"]["dependencies"][name]
            if isinstance(spec, dict) and "path" in spec:
                todo.append(os.path.normpath(os.path.join(base, spec["path"])))
    return seen


def outside_files(crates: set[str]) -> set[str]:
    """Repository files outside every crate and the folders warm_same compares anyway (NAMED) that the crates' sources include or their build scripts name."""
    found = set()
    for crate in crates:
        for source in [*(ROOT / crate / "src").rglob("*.rs"), ROOT / crate / "build.rs"]:
            name = str(source.relative_to(ROOT))
            if not source.exists() or re.search(r"(^|/|_)tests?(\.rs$|/)", name):
                continue
            text = re.sub(r"(?m)^\s*//.*$", "", source.read_text())
            hits = [os.path.join(os.path.dirname(name), m) for m in re.findall(r'include(?:_str|_bytes)?!\(\s*"([^"]+)"', text)]
            hits += [crate + "/" + m.lstrip("/") for m in re.findall(r'CARGO_MANIFEST_DIR"\)\s*,\s*"([^"]+)"', text)]
            if source.name == "build.rs":
                hits += [crate + "/" + m for m in re.findall(r'"((?:\.\./)+[^"]+)"', text)]
            for path in map(os.path.normpath, hits):
                if not any(path == c or path.startswith(c + "/") for c in [*crates, *NAMED]):
                    found.add(path)
    return found


class WarmSameApp(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = Path(tempfile.mkdtemp(prefix="ios-live-same-"))
        self.addCleanup(shutil.rmtree, self.tmp, True)
        self.src = self.tmp / "src"
        subprocess.run([*GIT, "init", "-q", "-b", "main", str(self.src)], check=True)
        self.first = self.commit("cmux-next-ios/App/a.swift", "cmux-tui/crates/cmux-egress/src/lib.rs", "web/x.ts")
        self.slot = self.tmp / "root" / "slots" / "1"
        for folder in ("logs", "src", "dd/Build", "test-src", "test-dd/Build"):
            (self.slot / folder).mkdir(parents=True)
        self.state(dd_base=self.first, base=self.first)
        (self.slot / "logs" / "warm.tested").write_text(self.first + "\n")
        (self.slot / "logs" / "ffi-inputs.json").write_text(json.dumps(
            {"trees": {"cmux-next-ios/rust": "1", "cmux-tui/crates/cmux-egress": "2"}}))

    def commit(self, *paths: str) -> str:
        for path in paths:
            f = self.src / path
            f.parent.mkdir(parents=True, exist_ok=True)
            f.write_text((f.read_text() if f.exists() else "") + "x\n")
        subprocess.run([*GIT, "-C", str(self.src), "add", "-A"], check=True)
        subprocess.run([*GIT, "-C", str(self.src), "commit", "-qm", "c"], check=True)
        return subprocess.run([*GIT, "-C", str(self.src), "rev-parse", "HEAD"], check=True, capture_output=True,
                              text=True).stdout.strip()

    def state(self, **values: str) -> None:
        (self.slot / "state.json").write_text(json.dumps(values))

    def same(self, tip: str, mirror: str = "", cache: str = "1") -> str:
        body = f'ffi_outside=({" ".join(OUTSIDE)})\n' + re.search(r"^warm_same\(\) \{\n.*?^\}\n", HOST, re.S | re.M).group(0)
        script = f'set -euo pipefail\nbase_root="{self.tmp}/root" mirror="{mirror or self.src}" app_cache_mode={cache}\n{body}'
        p = subprocess.run(["bash", "-c", script + f'if from="$(warm_same 1 {tip})"; then echo "$from"; else echo build; fi'],
                           capture_output=True, text=True)
        self.assertEqual((p.returncode, p.stderr), (0, ""))
        return p.stdout.strip()

    def test_a_tip_that_changes_no_input_keeps_the_build(self) -> None:
        self.assertEqual(self.same(self.commit("web/x.ts", "cmux-tui/crates/acpmux/src/lib.rs", "docs/y.md")), self.first)

    def test_every_input_is_a_build(self) -> None:
        for path in ("cmux-next-ios/App/a.swift", "cmux-next-ios/project.yml", "cmux-tui/crates/cmux-egress/src/lib.rs",
                     "Packages/Shared/CmuxTheme/T.swift", "Packages/iOS/CmuxTabsKit/T.swift", "vendor/sdk/a.swift",
                     "AppIcon.icon/icon.json", ".xcode-version", "cmux-tui/Cargo.toml", "scripts/ios-live/host.sh",
                     "scripts/ci/cmux-next-ios-sim.sh", "scripts/ci/ios_ffi_cache.py", *OUTSIDE):
            with self.subTest(path):
                tip = self.commit(path)
                self.assertEqual(self.same(tip), "build")
                self.state(dd_base=tip, base=tip)
                (self.slot / "logs" / "warm.tested").write_text(tip + "\n")
                self.assertEqual(self.same(self.commit("web/x.ts")), tip)

    def test_the_list_names_every_file_the_ffi_crates_compile_in_from_outside(self) -> None:
        self.assertEqual(sorted(OUTSIDE), sorted(outside_files(ffi_crates())))

    def test_a_slot_whose_build_the_disk_trim_removed_is_built(self) -> None:
        tip = self.commit("web/x.ts")
        for folder in ("src", "dd", "test-src", "test-dd"):
            with self.subTest(folder):
                self.assertEqual(self.same(tip), self.first)
                (self.slot / folder).rename(self.tmp / "aside")
                self.assertEqual(self.same(tip), "build")
                (self.tmp / "aside").rename(self.slot / folder)

    def test_every_doubt_is_a_build(self) -> None:
        tip = self.commit("web/x.ts")
        self.assertEqual(self.same(tip), self.first)
        self.assertEqual(self.same("f" * 40), "build", "a tip the mirror lacks")
        self.assertEqual(self.same(tip, mirror=str(self.tmp / "none")), "build", "no mirror")
        self.assertEqual(self.same(tip, cache="0"), "build", "the app cache is off")
        for name in ("logs/warm.tested", "logs/ffi-inputs.json", "state.json"):
            kept = (self.slot / name).read_text()
            for text in (None, "", "{}"):
                with self.subTest(file=name, text=text):
                    (self.slot / name).unlink(missing_ok=True)
                    if text is not None:
                        (self.slot / name).write_text(text)
                    self.assertEqual(self.same(tip), "build")
            (self.slot / name).write_text(kept)
        self.assertEqual(self.same(tip), self.first)


if __name__ == "__main__":
    unittest.main()
