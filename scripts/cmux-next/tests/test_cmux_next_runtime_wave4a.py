#!/usr/bin/env python3
"""Parity and mock-safety tests for scripts/cmux-next/ Wave 4A."""
from __future__ import annotations

import importlib.util
import os
from pathlib import Path
import subprocess
import sys
import tarfile
import tempfile
import time
import unittest
from unittest import mock

ROOT = Path(__file__).resolve().parents[3]


def _load(name: str, rel: str):
    path = ROOT / rel
    if str(path.parent) not in sys.path:
        sys.path.insert(0, str(path.parent))
    spec = importlib.util.spec_from_file_location(name, path)
    mod = importlib.util.module_from_spec(spec)
    sys.modules[name] = mod
    spec.loader.exec_module(mod)
    return mod


class CmuxNextWave4ATests(unittest.TestCase):
    def test_release_notes_batched_reannounced_and_late_pictures_parity(self):
        rn = _load("test_w4a_rn", "scripts/cmux-next/release-notes.py")
        with tempfile.TemporaryDirectory() as td:
            repo = Path(td)
            env = dict(os.environ, GIT_AUTHOR_NAME="t", GIT_AUTHOR_EMAIL="t@t", GIT_COMMITTER_NAME="t", GIT_COMMITTER_EMAIL="t@t")
            subprocess.run(["git", "init", "-q", str(repo)], check=True, env=env, timeout=30)
            hdir = repo / "release-notes" / "next" / "highlights"
            cdir = repo / "release-notes" / "next" / "clips"
            hdir.mkdir(parents=True)
            cdir.mkdir(parents=True)
            for i in range(6):
                (hdir / f"feat-{i:02d}.md").write_text(f"title: Feature {i}\ncategory: new\n\nBody {i}\n", encoding="utf-8")
            (cdir / "feat-00.json").write_text('{"caption": "Demo"}\n', encoding="utf-8")
            subprocess.run(["git", "-C", str(repo), "add", "."], check=True, env=env, timeout=30)
            subprocess.run(["git", "-C", str(repo), "commit", "-q", "-m", "c1"], check=True, env=env, timeout=30)
            since = subprocess.check_output(["git", "-C", str(repo), "rev-parse", "HEAD"], text=True, timeout=30).strip()

            clip_url = rn.CLIP_PREFIX + "feat-01/abcdef012345.webp | " + ("a" * 64)
            (hdir / "feat-01.md").write_text(f"title: Feature 1\ncategory: new\nclip: {clip_url}\n\nBody 1\n", encoding="utf-8")
            (hdir / "feat-02.md").write_text("title: Feature 2 updated\ncategory: new\n\nBody 2\n", encoding="utf-8")
            subprocess.run(["git", "-C", str(repo), "add", "."], check=True, env=env, timeout=30)
            subprocess.run(["git", "-C", str(repo), "commit", "-q", "-m", "c2"], check=True, env=env, timeout=30)
            head = subprocess.check_output(["git", "-C", str(repo), "rev-parse", "HEAD"], text=True, timeout=30).strip()

            prev_cwd = os.getcwd()
            os.chdir(repo)
            try:
                fast_re = rn.reannounced(since, head, set())
                orig_git = rn.git
                with mock.patch.object(rn, "git", side_effect=orig_git):
                    slow_re = rn.reannounced(since, head, set())
                self.assertEqual(fast_re, slow_re)
                self.assertEqual(fast_re, ["release-notes/next/highlights/feat-01.md"])

                idx_file = repo / "_idx.json"
                b1_file = repo / "_b1.json"
                idx_file.write_text('{"builds": [{"build": "1"}]}', encoding="utf-8")
                b1_file.write_text('{"highlights": [{"id": "feat-00", "category": "new", "media": []}]}', encoding="utf-8")
                fixture = {
                    "files": {
                        rn.NOTES_FEED + "index.json": str(idx_file),
                        rn.NOTES_FEED + "1.json": str(b1_file),
                    }
                }
                fast_late = rn.late_pictures(head, set(), time.monotonic() + 30, fixture)
                with mock.patch.object(rn, "git", side_effect=orig_git):
                    slow_late = rn.late_pictures(head, set(), time.monotonic() + 30, fixture)
                self.assertEqual(fast_late, slow_late)
                self.assertIn("release-notes/next/highlights/feat-00.md", fast_late)
            finally:
                os.chdir(prev_cwd)

    def test_cloud_chat_proof_proc_and_mock_safety(self):
        import ast
        import re
        path = ROOT / "scripts/cmux-next/cloud-chat-proof.py"
        tree = ast.parse(path.read_text(encoding="utf-8"), filename=str(path))
        wanted = {"_proc_match_cmdline", "bundle_pids", "process_lines"}
        ns = {"os": os, "Path": Path, "re": re, "subprocess": subprocess, "sys": sys}
        for node in tree.body:
            if isinstance(node, ast.FunctionDef) and node.name in wanted:
                exec(compile(ast.Module(body=[node], type_ignores=[]), str(path), "exec"), ns)
            elif isinstance(node, ast.Assign):
                for t in node.targets:
                    if isinstance(t, ast.Name) and t.id == "_ORIG_SUBPROCESS_RUN":
                        exec(compile(ast.Module(body=[node], type_ignores=[]), str(path), "exec"), ns)
        fake = subprocess.CompletedProcess(["/usr/bin/pgrep"], 0, stdout="12345\n", stderr="")
        with mock.patch.object(subprocess, "run", return_value=fake) as mrun:
            self.assertEqual(ns["bundle_pids"]("/tmp/Demo.app"), [12345])
            mrun.assert_called_once()
        fake_lines = subprocess.CompletedProcess(["/usr/bin/pgrep"], 0, stdout="12345 /tmp/Demo.app/Contents/MacOS/Demo\n", stderr="")
        with mock.patch.object(subprocess, "run", return_value=fake_lines) as mrun:
            self.assertEqual(ns["process_lines"]("Demo"), ["12345 /tmp/Demo.app/Contents/MacOS/Demo"])
            mrun.assert_called_once()
        if sys.platform == "linux":
            self.assertEqual(ns["bundle_pids"]("/nonexistent-bundle-xyz-4a"), [])
            self.assertEqual(ns["process_lines"]("nonexistent-pattern-xyz-4a"), [])

    def test_ui_proof_warm_web_pack_out_tar_parity(self):
        upw = _load("test_w4a_upw", "scripts/cmux-next/ui_proof_warm_web.py")
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            out_dir = root / "out"
            (out_dir / "a" / "nested").mkdir(parents=True)
            (out_dir / "b.txt").write_text("b", encoding="utf-8")
            (out_dir / "a" / "nested" / "c.png").write_bytes(b"PNGDATA")
            os.symlink(str(out_dir / "b.txt"), str(out_dir / "link.txt"))

            t1 = root / "fast.tar"
            t2 = root / "slow.tar"
            upw.pack_out_tar(out_dir, t1)
            orig_rglob = Path.rglob
            with mock.patch.object(Path, "rglob", autospec=True, side_effect=orig_rglob):
                upw.pack_out_tar(out_dir, t2)
            with tarfile.open(t1) as a1, tarfile.open(t2) as a2:
                self.assertEqual(a1.getnames(), a2.getnames())
                self.assertEqual(a1.getnames(), ["a/nested/c.png", "b.txt"])


if __name__ == "__main__":
    unittest.main()
