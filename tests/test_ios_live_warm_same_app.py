#!/usr/bin/env python3
"""scripts/ios-live/host.sh: the warm keeper builds nothing when nothing its build reads changed (warm_same).

In one week 701 of 1,292 warm builds ran at a tip whose app, packages, FFI crates and build scripts were the ones the slot
was already built from. warm_same decides it, here from host.sh itself against a scratch mirror; anything it cannot tell is
a build. Installing the kept app needs a simulator, so that half (_carry) is not run here.
"""
from __future__ import annotations

import json
import re
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

HOST = (Path(__file__).resolve().parents[1] / "scripts" / "ios-live" / "host.sh").read_text()
GIT = ["git", "-c", "user.name=t", "-c", "user.email=t@t", "-c", "commit.gpgsign=false"]


class WarmSameApp(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = Path(tempfile.mkdtemp(prefix="ios-live-same-"))
        self.addCleanup(shutil.rmtree, self.tmp, True)
        self.src = self.tmp / "src"
        subprocess.run([*GIT, "init", "-q", "-b", "main", str(self.src)], check=True)
        self.first = self.commit("cmux-next-ios/App/a.swift", "cmux-tui/crates/cmux-egress/src/lib.rs", "web/x.ts")
        self.slot = self.tmp / "root" / "slots" / "1"
        (self.slot / "logs").mkdir(parents=True)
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
        body = re.search(r"^warm_same\(\) \{\n.*?^\}\n", HOST, re.S | re.M).group(0)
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
                     "scripts/ci/cmux-next-ios-sim.sh", "scripts/ci/ios_ffi_cache.py"):
            with self.subTest(path):
                tip = self.commit(path)
                self.assertEqual(self.same(tip), "build")
                self.state(dd_base=tip, base=tip)
                (self.slot / "logs" / "warm.tested").write_text(tip + "\n")
                self.assertEqual(self.same(self.commit("web/x.ts")), tip)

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
