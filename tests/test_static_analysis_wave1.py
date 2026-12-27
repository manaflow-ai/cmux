#!/usr/bin/env python3
"""Parity and regression tests for scripts/static-analysis Wave 1 optimizations."""
from __future__ import annotations

import contextlib
import importlib.util
import io
import json
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]


def _load(rel: str, name: str):
    spec = importlib.util.spec_from_file_location(name, str(ROOT / rel))
    mod = importlib.util.module_from_spec(spec)
    sys.modules[name] = mod
    spec.loader.exec_module(mod)
    return mod


ratchet = _load("scripts/static-analysis/ratchet.py", "sa_ratchet_w1")
daily = _load("scripts/static-analysis/daily_findings.py", "sa_daily_w1")
ag_filter = _load("scripts/static-analysis/ast-grep/filter.py", "sa_ag_filter_w1")


class StaticAnalysisWave1Tests(unittest.TestCase):
    def test_batch_git_blobs_and_missing_error(self) -> None:
        with tempfile.TemporaryDirectory(prefix="sa-w1-git.") as td:
            repo = Path(td)
            subprocess.run(["git", "init", "-q", str(repo)], check=True)
            subprocess.run(["git", "-C", str(repo), "config", "user.email", "t@t"], check=True)
            subprocess.run(["git", "-C", str(repo), "config", "user.name", "t"], check=True)
            (repo / ".github/workflows").mkdir(parents=True)
            (repo / ".github/workflows/a.yml").write_bytes(b"name: A\non: push\n")
            (repo / ".github/workflows/b with space.yml").write_bytes(b"name: B\non: pull_request\n")
            subprocess.run(["git", "-C", str(repo), "add", "-A"], check=True)
            subprocess.run(["git", "-C", str(repo), "commit", "-q", "-m", "init"], check=True)
            head = subprocess.check_output(["git", "-C", str(repo), "rev-parse", "HEAD"], text=True).strip()

            with mock.patch.object(ratchet, "ROOT", repo):
                self.assertEqual(ratchet._batch_git_blobs(head, []), {})
                blobs = ratchet._batch_git_blobs(head, [".github/workflows/a.yml", ".github/workflows/b with space.yml"])
                self.assertEqual(blobs[".github/workflows/a.yml"], b"name: A\non: push\n")
                self.assertEqual(blobs[".github/workflows/b with space.yml"], b"name: B\non: pull_request\n")
                with self.assertRaises(subprocess.CalledProcessError):
                    ratchet._batch_git_blobs(head, [".github/workflows/nonexistent.yml"])

    def test_zizmor_empty_base_skips_base_tool_and_sets_skip_plain(self) -> None:
        with tempfile.TemporaryDirectory(prefix="sa-w1-ziz.") as td:
            repo = Path(td)
            subprocess.run(["git", "init", "-q", str(repo)], check=True)
            subprocess.run(["git", "-C", str(repo), "config", "user.email", "t@t"], check=True)
            subprocess.run(["git", "-C", str(repo), "config", "user.name", "t"], check=True)
            wf = repo / ".github/workflows/new.yml"
            wf.parent.mkdir(parents=True)
            wf.write_text("on: pull_request_target\njobs:\n  b:\n    steps:\n      - uses: actions/checkout@v4\n        with:\n          ref: ${{ github.event.pull_request.head.sha }}\n")
            subprocess.run(["git", "-C", str(repo), "add", "-A"], check=True)
            subprocess.run(["git", "-C", str(repo), "commit", "-q", "-m", "add wf"], check=True)
            head = subprocess.check_output(["git", "-C", str(repo), "rev-parse", "HEAD"], text=True).strip()

            calls = []

            def fake_run_tool(script, out_dir, extra_env):
                calls.append(dict(extra_env))
                out_dir.mkdir(parents=True, exist_ok=True)
                finding = {
                    "ident": "dangerous-triggers",
                    "determinations": {"severity": "High", "confidence": "Medium"},
                    "locations": [{"symbolic": {"kind": "Primary", "key": {"Local": {"verbatim_path": ".github/workflows/new.yml"}}},
                                   "concrete": {"location": {"start_point": {"row": 0}}}}],
                }
                (out_dir / "zizmor.json").write_text(json.dumps([finding]))
                (out_dir / "zizmor.txt").write_text("")

            buf = io.StringIO()
            with mock.patch.object(ratchet, "ROOT", repo), \
                 mock.patch.object(ratchet, "changed_audited", return_value=([".github/workflows/new.yml"], {}, [])), \
                 mock.patch.object(ratchet, "run_tool", fake_run_tool), \
                 contextlib.redirect_stdout(buf):
                rc = ratchet.zizmor(head, head, False)
            self.assertEqual(rc, 1)  # dangerous-triggers + head checkout detected via reused blob!
            self.assertEqual(len(calls), 1)  # empty base skipped completely!
            self.assertEqual(calls[0].get("ZIZMOR_SKIP_PLAIN"), "1")

    def test_daily_findings_prefilter_and_canonical_id(self) -> None:
        self.assertEqual(daily.canonical_id(["CVE-2025-2", "GHSA-2", "RUSTSEC-2025-2", "RUSTSEC-2025-1"]), "RUSTSEC-2025-1")
        self.assertEqual(daily.canonical_id(["CVE-2025-2", "CVE-2025-1"]), "CVE-2025-1")
        self.assertEqual(daily.canonical_id(["Z-1", "A-1"]), "A-1")

        with tempfile.TemporaryDirectory(prefix="sa-w1-daily.") as td:
            out = Path(td)
            (out / "cargo-deny").mkdir()
            (out / "cargo-deny/w.jsonl").write_text("\n".join([
                json.dumps({"type": "diagnostic", "fields": {"severity": "warning", "code": "yanked"}}),
                json.dumps({"type": "summary", "fields": {}}),
                "not valid json \"diagnostic\" \"error\"",
                json.dumps({"type": "diagnostic", "fields": {
                    "severity": "error", "code": "unlicensed", "message": "no lic",
                    "graphs": [{"Krate": {"name": "nolib", "version": "0.1.0"}}],
                }}),
            ]) + "\n")
            findings = daily.collect(out, str(out))
            self.assertEqual(list(findings.keys()), ["license:nolib:no license"])
            toml_text = daily.deny_toml(out, "2026-12-27")
            self.assertIn("#   nolib", toml_text)

    def test_ast_grep_filter_raw_fd_and_escape_cache(self) -> None:
        with tempfile.TemporaryDirectory(prefix="sa-w1-ag.") as td:
            root = Path(td)
            src = root / "sample.swift"
            src.write_text("// ok-escape\nlet a = 1\nlet b = 2\n")
            matches = [
                {"ruleId": "r1", "file": str(src), "range": {"start": {"line": 1}},
                 "lines": "let a = 1", "message": "msg", "note": "n", "metadata": {"escape": "ok-escape"}},
                {"ruleId": "r1", "file": str(src), "range": {"start": {"line": 2}},
                 "lines": "let b = 2", "message": "msg", "note": "n", "metadata": {"escape": "ok-escape"}},
            ]
            rtxt = root / "r.txt"
            rjson = root / "r.json"
            ag_filter.lines_of.clear()
            ag_filter._escape_cache.clear()
            buf = io.StringIO()
            with contextlib.redirect_stdout(buf):
                ag_filter.main(["filter.py", str(rtxt), str(rjson)], stdin=io.StringIO("\n".join(json.dumps(m) for m in matches) + "\n"))
            self.assertEqual(buf.getvalue().strip(), "1")
            self.assertEqual(len(json.loads(rjson.read_text())), 1)
            self.assertIn("let b = 2", rtxt.read_text())
            self.assertIn("ok-escape", ag_filter._escape_cache)


if __name__ == "__main__":
    unittest.main()
