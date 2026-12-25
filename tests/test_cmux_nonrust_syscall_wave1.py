"""Unit tests for manaflow-ai/cmux Non-Rust Hot-Path Wave 1."""
from __future__ import annotations

import importlib.util
import json
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parent.parent
SCRIPTS = ROOT / "scripts" / "cmux-next"
if str(SCRIPTS) not in sys.path:
    sys.path.insert(0, str(SCRIPTS))


def _load(name: str, rel: str):
    spec = importlib.util.spec_from_file_location(name, ROOT / rel)
    mod = importlib.util.module_from_spec(spec)
    sys.modules[name] = mod
    spec.loader.exec_module(mod)
    return mod


class DaemonTeardownProcTests(unittest.TestCase):
    def test_synthetic_proc_helpers_and_mock_safety(self) -> None:
        mod = _load("daemon_teardown_t", "scripts/cmux-next/daemon_teardown.py")
        with tempfile.TemporaryDirectory() as tmp:
            proc = Path(tmp)
            # pid 100: daemon; pid 200: terminal host child; pid 201: zombie child; pid 300: tagged app
            for pid, ppid, state, cmd in [
                (100, 1, "S", b"/usr/local/bin/cmux-tui\x00server\x00"),
                (200, 100, "S", b"/usr/local/bin/cmux-tui\x00__terminal-host\x00"),
                (201, 100, "Z", b"/usr/local/bin/cmux-tui\x00__terminal-host\x00"),
                (300, 1, "S", b"/Applications/cmux DEV alpha.app/Contents/MacOS/cmux\x00"),
            ]:
                pdir = proc / str(pid)
                pdir.mkdir()
                (pdir / "stat").write_text(f"{pid} (proc) {state} {ppid} 0 0\n", encoding="utf-8")
                (pdir / "cmdline").write_bytes(cmd)

            self.assertEqual(mod._linux_alive({100, 200, 201, 999}, str(proc)), {100, 200})
            self.assertEqual(mod._linux_terminal_hosts(100, str(proc)), {200, 201})
            self.assertEqual(
                mod._linux_app_binary_for_tag("alpha", str(proc)),
                "/Applications/cmux DEV alpha.app/Contents/Resources/bin/cmux-tui",
            )
            self.assertIsNone(mod._linux_app_binary_for_tag("missing", str(proc)))

        # Mock safety: patching subprocess.run bypasses /proc fast path
        fake = subprocess.CompletedProcess(["ps"], 0, "100 S\n201 Z\n", "")
        with mock.patch.object(subprocess, "run", return_value=fake) as m:
            self.assertEqual(mod.alive({100, 201}), {100})
        self.assertEqual(m.call_count, 1)


class BatchedGitAndPrunedScandirTests(unittest.TestCase):
    def test_check_unbounded_calls_prunes_skip_parts(self) -> None:
        mod = _load("check_unbounded_t", "scripts/cmux-next/check-unbounded-calls.py")
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "node_modules" / "x").mkdir(parents=True)
            (root / "node_modules" / "x" / "a.py").write_text("x=1\n", encoding="utf-8")
            (root / "target" / "y").mkdir(parents=True)
            (root / "target" / "y" / "b.rs").write_text("fn a(){}\n", encoding="utf-8")
            (root / "src").mkdir()
            good = root / "src" / "main.py"
            good.write_text("x=1\n", encoding="utf-8")
            self.assertEqual(mod.files_under([root]), [good])

    def test_string_catalogs_batched_ls_files_and_mock_safety(self) -> None:
        mod = _load("string_catalogs_t", "scripts/cmux-next/string_catalogs.py")
        with tempfile.TemporaryDirectory() as tmp:
            repo = Path(tmp)
            env = {**os.environ, "GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@t",
                   "GIT_COMMITTER_NAME": "t", "GIT_COMMITTER_EMAIL": "t@t"}
            subprocess.run(["git", "-C", str(repo), "init", "-q", "-b", "main"], check=True, env=env)
            d1 = repo / "A" / "Localizable.xcstrings.d"
            d2 = repo / "B" / "Other.xcstrings.d"
            d1.mkdir(parents=True)
            d2.mkdir(parents=True)
            entry = json.dumps({"sourceLanguage": "en", "version": "1.0", "strings": {"hi": {}}})
            (d1 / "hi.xcstrings").write_text(entry, encoding="utf-8")
            (d2 / "hi.xcstrings").write_text(entry, encoding="utf-8")
            # Commit build output beside d2 so check() catches it
            (repo / "B" / "Other.xcstrings").write_text(entry, encoding="utf-8")
            subprocess.run(["git", "-C", str(repo), "add", "."], check=True, env=env)
            subprocess.run(["git", "-C", str(repo), "commit", "-qm", "seed"], check=True, env=env)
            errs = mod.check([d1, d2], repo)
            self.assertEqual(len(errs), 1)
            self.assertIn("B/Other.xcstrings", errs[0])

    def test_check_retry_prompts_batched_changed_lines(self) -> None:
        mod = _load("check_retry_prompts_t", "scripts/cmux-next/check-retry-prompts.py")
        with tempfile.TemporaryDirectory() as tmp:
            repo = Path(tmp)
            env = {**os.environ, "GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@t",
                   "GIT_COMMITTER_NAME": "t", "GIT_COMMITTER_EMAIL": "t@t"}
            src = repo / "Packages" / "macOS" / "CmuxNext" / "Sources"
            src.mkdir(parents=True)
            subprocess.run(["git", "-C", str(repo), "init", "-q", "-b", "main"], check=True, env=env)
            (src / "A.swift").write_text("let x = 1\n", encoding="utf-8")
            (src / "B.swift").write_text("let y = 1\n", encoding="utf-8")
            subprocess.run(["git", "-C", str(repo), "add", "."], check=True, env=env)
            subprocess.run(["git", "-C", str(repo), "commit", "-qm", "base"], check=True, env=env)
            (src / "A.swift").write_text("let x = 1\nlet x2 = 2\n", encoding="utf-8")
            (src / "B.swift").write_text("let y = 1\nlet y2 = 2\nlet y3 = 3\n", encoding="utf-8")
            got = mod.changed_lines(repo, "HEAD")
            self.assertEqual(got, {
                "Packages/macOS/CmuxNext/Sources/A.swift": {2},
                "Packages/macOS/CmuxNext/Sources/B.swift": {2, 3},
            })

    def test_check_daemon_capabilities_batch_rev(self) -> None:
        mod = _load("check_dc_t", "scripts/cmux-next/check-daemon-capabilities-fresh.py")
        with tempfile.TemporaryDirectory() as tmp:
            repo = Path(tmp)
            env = {**os.environ, "GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@t",
                   "GIT_COMMITTER_NAME": "t", "GIT_COMMITTER_EMAIL": "t@t"}
            src = repo / mod.SOURCES
            src.mkdir(parents=True)
            subprocess.run(["git", "-C", str(repo), "init", "-q", "-b", "main"], check=True, env=env)
            (src / "ExtA.swift").write_text("extension DaemonCapability {\n static let a = \"a\"\n}\n", encoding="utf-8")
            (src / "ExtB.swift").write_text("extension DaemonCapability {\n static let b = \"b\"\n}\n", encoding="utf-8")
            (src / "Plain.swift").write_text("struct Plain {}\n", encoding="utf-8")
            subprocess.run(["git", "-C", str(repo), "add", "."], check=True, env=env)
            subprocess.run(["git", "-C", str(repo), "commit", "-qm", "seed"], check=True, env=env)
            wt = mod.extension_sources(repo, None)
            rv = mod.extension_sources(repo, "HEAD")
            self.assertEqual(wt, rv)
            self.assertEqual(set(wt.keys()), {f"{mod.SOURCES}/ExtA.swift", f"{mod.SOURCES}/ExtB.swift"})


if __name__ == "__main__":
    unittest.main()
