"""No rust-cache save may archive a cargo target that a warm-target script turned into a symlink.

On 2026-11-29 21:20Z a feat-cmux-next run of cmux-tui-spec.yml's clippy job on a cmux-runner-pool slot restored
rust-cache, then linked cmux-tui/target to that slot's own warm tree (machine-channel-warm-target.sh restore). The
post step's tar -P saved the link as the cmux-tui-pr-clippy entry; every fast-gates compile that restored it failed
in ~25 s with "Not a directory" (job 141504680447).

The detector, over every workflow:
- A job that runs a `*warm-target.sh restore` step on a pool runner and has a saving rust-cache step must gate the
  save on that step's pool disk being empty, or run only off the pool (a blacksmith-only `if`).
- Every reader of the cmux-tui-pr-clippy key runs scripts/ci/drop-linked-cargo-target.sh right after the restore, so
  an entry saved before the fix (or by a path this test misses) can't redden a build.
"""

from __future__ import annotations

import pathlib
import subprocess
import tempfile
import unittest

import yaml

ROOT = pathlib.Path(__file__).resolve().parents[1]
WORKFLOWS = ROOT / ".github/workflows"
GUARD = "scripts/ci/drop-linked-cargo-target.sh"


def jobs():
    for path in sorted(WORKFLOWS.glob("*.yml")):
        text = path.read_text(encoding="utf-8")
        if "Swatinem/rust-cache" not in text:
            continue
        doc = yaml.load(text, Loader=getattr(yaml, "CSafeLoader", yaml.SafeLoader)) or {}
        for name, job in (doc.get("jobs") or {}).items():
            if isinstance(job, dict) and isinstance(job.get("steps"), list):
                yield path.name, name, job


def is_rust_cache(item: dict) -> bool:
    return "Swatinem/rust-cache" in str(item.get("uses", ""))


def saves(item: dict) -> bool:
    return str((item.get("with") or {}).get("save-if", "true")).strip().lower() != "false"


class RustCacheLinkedTargetTest(unittest.TestCase):
    def test_pool_link_jobs_gate_the_save(self) -> None:
        bad = []
        for wf, name, job in jobs():
            steps = job["steps"]
            links = [s for s in steps if "warm-target.sh restore" in str(s.get("run", ""))]
            if not links:
                continue
            for item in steps:
                if not (is_rust_cache(item) and saves(item)):
                    continue
                save_if = str(item["with"].get("save-if", ""))
                gate = str(item.get("if", "")) + " " + str(job.get("if", ""))
                if "outputs.disk == ''" in save_if or "blacksmith" in gate:
                    continue
                bad.append(f"{wf}:{name}:{item.get('name')}")
        self.assertEqual(bad, [], "rust-cache saves a target a warm-target restore may have linked")

    def test_clippy_key_readers_drop_a_linked_target(self) -> None:
        missing, seen = [], 0
        for wf, name, job in jobs():
            steps = job["steps"]
            for index, item in enumerate(steps):
                key = str((item.get("with") or {}).get("shared-key", ""))
                if not (is_rust_cache(item) and key.startswith("cmux-tui-pr-clippy-")):
                    continue
                seen += 1
                after = steps[index + 1] if index + 1 < len(steps) else {}
                if GUARD not in str(after.get("run", "")):
                    missing.append(f"{wf}:{name}:{item.get('name')}")
        self.assertGreaterEqual(seen, 4)
        self.assertEqual(missing, [])

    def test_guard_drops_a_dangling_link_and_keeps_a_live_one(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            base = pathlib.Path(tmp)
            dangling = base / "dangling"
            dangling.symlink_to(base / "gone")
            live_dir = base / "tree"
            live_dir.mkdir()
            live = base / "live"
            live.symlink_to(live_dir)
            real = base / "real"
            real.mkdir()
            for target in (dangling, live, real):
                subprocess.run(["bash", str(ROOT / GUARD), str(target)], check=True, capture_output=True)
            self.assertFalse(dangling.is_symlink() or dangling.exists())
            self.assertTrue(live.is_symlink())
            self.assertTrue(real.is_dir())


if __name__ == "__main__":
    unittest.main()
