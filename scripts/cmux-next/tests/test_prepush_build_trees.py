#!/usr/bin/env python3
"""build_trees() deduplicates identical blobs across base and head in one cat-file read and shares unchanged files.

  python3 scripts/cmux-next/tests/test_prepush_build_trees.py
"""
from __future__ import annotations

import errno
import importlib.util
import os
import shutil
import stat
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

GATE = Path(__file__).resolve().parents[1] / "prepush-gate.py"


def load_gate():
    module = sys.modules.get("prepush_gate")  # one module object per file (tests/test_script_module_loads.py)
    if module is None:
        spec = importlib.util.spec_from_file_location("prepush_gate", GATE)
        module = importlib.util.module_from_spec(spec)
        sys.modules["prepush_gate"] = module
        spec.loader.exec_module(module)
    return module


gate = load_gate()


def sh(repo: Path, *args: str) -> str:
    env = {k: v for k, v in os.environ.items() if not k.startswith("GIT_")}
    return subprocess.check_output(["git", "-C", str(repo), *args], env=env, text=True).strip()


def commit_files(repo: Path, files: dict[str, str | None], message: str) -> str:
    for rel, content in files.items():
        path = repo / rel
        if content is None:
            path.unlink(missing_ok=True)
        else:
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(content, encoding="utf-8")
    sh(repo, "add", "-A")
    sh(repo, "commit", "-q", "-m", message)
    return sh(repo, "rev-parse", "HEAD")


class BuildTreesDedupTest(unittest.TestCase):
    def setUp(self):
        self.root = Path(tempfile.mkdtemp(prefix="prepush-build-trees-")).resolve()
        self.addCleanup(lambda: shutil.rmtree(self.root, ignore_errors=True))
        self.repo = self.root / "repo"
        self.repo.mkdir()
        sh(self.repo, "init", "-q", "-b", "main")
        sh(self.repo, "config", "user.name", "Test")
        sh(self.repo, "config", "user.email", "test@example.com")

        demo_checker = (
            "#!/usr/bin/env python3\n"
            "import sys\n"
            "from pathlib import Path\n"
            "root = Path(sys.argv[1])\n"
            "hits = []\n"
            "for p in sorted((root / 'src').glob('*.txt')):\n"
            "    if 'BAD' in p.read_text(encoding='utf-8'):\n"
            "        hits.append(f'{p.relative_to(root)}:1: BAD')\n"
            "if hits:\n"
            "    print('\\n'.join(hits))\n"
            "    sys.exit(1)\n"
        )
        self.base = commit_files(self.repo, {
            "scripts/cmux-next/check-demo.py": demo_checker,
            "scripts/cmux-next/check-helper.sh": "#!/bin/bash\nexit 0\n",
            "scripts/cmux-next/demo-baseline.tsv": "src/unchanged.txt\t1\n",
            "scripts/cmux-next/lint/rule.yml": "id: demo\n",
            "scripts/swift_source_mask.py": "# masker\n",
            "src/unchanged.txt": "clean line\n",
            "src/edited.txt": "before edit\n",
            "src/deleted.txt": "will be removed\n",
            "src/same_content_a.txt": "duplicate blob payload\n",
            "src/same_content_b.txt": "duplicate blob payload\n",
        }, "base")

        self.head = commit_files(self.repo, {
            "src/edited.txt": "after edit BAD\n",
            "src/added.txt": "brand new file\n",
            "src/deleted.txt": None,
        }, "head")

    def _assert_trees_and_scanner(self, base_tree: Path, head_tree: Path) -> None:
        self.assertEqual((base_tree / "src/unchanged.txt").read_text(), "clean line\n")
        self.assertEqual((head_tree / "src/unchanged.txt").read_text(), "clean line\n")
        self.assertEqual((base_tree / "src/edited.txt").read_text(), "before edit\n")
        self.assertEqual((head_tree / "src/edited.txt").read_text(), "after edit BAD\n")
        self.assertEqual((base_tree / "src/same_content_a.txt").read_text(), "duplicate blob payload\n")
        self.assertEqual((head_tree / "src/same_content_b.txt").read_text(), "duplicate blob payload\n")
        self.assertTrue((base_tree / "src/deleted.txt").is_file())
        self.assertFalse((head_tree / "src/deleted.txt").exists())
        self.assertFalse((base_tree / "src/added.txt").exists())
        self.assertTrue((head_tree / "src/added.txt").is_file())

        # Executable mode on .sh is preserved on both sides and in the git index.
        self.assertTrue(os.stat(base_tree / "scripts/cmux-next/check-helper.sh").st_mode & stat.S_IXUSR)
        self.assertTrue(os.stat(head_tree / "scripts/cmux-next/check-helper.sh").st_mode & stat.S_IXUSR)
        base_stage = sh(base_tree, "ls-files", "--stage")
        head_stage = sh(head_tree, "ls-files", "--stage")
        self.assertIn("100755 ", base_stage)
        self.assertIn("scripts/cmux-next/check-helper.sh", base_stage)
        self.assertIn("src/deleted.txt", base_stage)
        self.assertNotIn("src/added.txt", base_stage)
        self.assertIn("src/added.txt", head_stage)
        self.assertNotIn("src/deleted.txt", head_stage)

        # Scanner run on base_tree vs head_tree produces identical expected diff verdicts.
        b_res = subprocess.run([sys.executable, "-I", str(base_tree / "scripts/cmux-next/check-demo.py"), str(base_tree)],
                               capture_output=True, text=True)
        h_res = subprocess.run([sys.executable, "-I", str(head_tree / "scripts/cmux-next/check-demo.py"), str(head_tree)],
                               capture_output=True, text=True)
        self.assertEqual(b_res.returncode, 0, b_res.stdout + b_res.stderr)
        self.assertEqual(h_res.returncode, 1)
        self.assertIn("src/edited.txt:1: BAD", h_res.stdout)

    def test_deduplicates_cat_file_reads_across_base_and_head(self):
        calls: list[list[str]] = []
        real_batch = gate.git_batch._cat_file_batch

        def spy_batch(repo, specs, env, ids, missing, queries=None):
            calls.append(list(specs))
            return real_batch(repo, specs, env, ids, missing, queries)

        changed = ["src/unchanged.txt", "src/edited.txt", "src/added.txt", "src/deleted.txt",
                   "src/same_content_a.txt", "src/same_content_b.txt"]
        work = self.root / "work-default"
        with mock.patch.object(gate.git_batch, "_cat_file_batch", side_effect=spy_batch):
            base_tree, head_tree = gate.build_trees(self.repo, self.base, self.head, changed, work,
                                                    trusted_scripts=None, index=True)

        self.assertEqual(len(calls), 1, f"expected one combined cat-file --batch call, got {len(calls)}")
        specs = calls[0]
        # Unique blobs: check-demo.py, check-helper.sh, demo-baseline.tsv, lint/rule.yml, swift_source_mask.py,
        # src/unchanged.txt, src/edited.txt (head), src/edited.txt (base), src/added.txt (head),
        # src/deleted.txt (base), and ONE of same_content_{a,b}.txt = 11 unique blobs total.
        self.assertEqual(len(specs), 11, f"unexpected cat-file specs ({len(specs)}): {specs}")
        self._assert_trees_and_scanner(base_tree, head_tree)

    def test_hardlink_path_shares_inodes_for_identical_files(self):
        changed = ["src/unchanged.txt", "src/edited.txt", "src/added.txt", "src/deleted.txt",
                   "src/same_content_a.txt", "src/same_content_b.txt"]
        work = self.root / "work-hardlink"
        with mock.patch.object(gate, "_clone_tree", return_value=False):
            base_tree, head_tree = gate.build_trees(self.repo, self.base, self.head, changed, work,
                                                    trusted_scripts=None, index=True)

        for shared in ("scripts/cmux-next/check-demo.py", "scripts/cmux-next/check-helper.sh",
                       "scripts/cmux-next/demo-baseline.tsv", "scripts/cmux-next/lint/rule.yml",
                       "src/unchanged.txt", "src/same_content_a.txt", "src/same_content_b.txt"):
            self.assertEqual(os.stat(base_tree / shared).st_ino, os.stat(head_tree / shared).st_ino,
                             f"{shared} should be hardlinked across base and head")
        self.assertNotEqual(os.stat(base_tree / "src/edited.txt").st_ino,
                            os.stat(head_tree / "src/edited.txt").st_ino)
        self._assert_trees_and_scanner(base_tree, head_tree)

    def test_os_link_failure_falls_back_to_copy_with_modes_intact(self):
        work = self.root / "work-exdev"
        with mock.patch.object(gate, "_clone_tree", return_value=False), \
                mock.patch.object(gate.os, "link", side_effect=OSError(errno.EXDEV, "cross-device link")):
            base_tree, head_tree = gate.build_trees(self.repo, self.base, self.head,
                                                    ["src/unchanged.txt", "src/edited.txt"], work,
                                                    trusted_scripts=None, index=True)
        self.assertEqual((base_tree / "src/unchanged.txt").read_text(), "clean line\n")
        self.assertEqual((head_tree / "src/unchanged.txt").read_text(), "clean line\n")
        self.assertNotEqual(os.stat(base_tree / "src/unchanged.txt").st_ino,
                            os.stat(head_tree / "src/unchanged.txt").st_ino)
        self.assertTrue(os.stat(base_tree / "scripts/cmux-next/check-helper.sh").st_mode & stat.S_IXUSR)

    def test_trusted_scripts_does_not_hardlink_under_scripts_dir(self):
        trusted = self.root / "trusted"
        trusted.mkdir()
        (trusted / "swift_source_mask.py").write_text("# trusted masker\n", encoding="utf-8")
        (trusted / "demo-baseline.tsv").write_text("trusted-row\t1\n", encoding="utf-8")
        work = self.root / "work-trusted"
        with mock.patch.object(gate, "_clone_tree", return_value=False):
            base_tree, head_tree = gate.build_trees(
                self.repo, self.base, self.head,
                ["scripts/cmux-next/demo-baseline.tsv", "src/unchanged.txt"],
                work, trusted_scripts=trusted, index=False,
            )
        # Non-script unchanged files are still hardlinked.
        self.assertEqual(os.stat(base_tree / "src/unchanged.txt").st_ino,
                         os.stat(head_tree / "src/unchanged.txt").st_ino)
        # Files under scripts/cmux-next/ are never hardlinked when trusted_scripts is active,
        # so in-place mutations to head/scripts/cmux-next/ never affect base.
        self.assertNotEqual(os.stat(base_tree / "scripts/cmux-next/demo-baseline.tsv").st_ino,
                            os.stat(head_tree / "scripts/cmux-next/demo-baseline.tsv").st_ino)


if __name__ == "__main__":
    unittest.main()
