"""A tree request re-checks the CDN after its API waits and before it re-runs anything.

cmux-tui-tree-request.yml checks whether the key's tree is published, then makes its first gh call, which
gh_budget_wait.sh can hold up to an hour; every request queued in one API hour fires at the reset. On 2026-11-30
request 46525583135 checked at 22:21Z, waited 2,075 s, and requests of that 22:56Z burst re-ran cmux-tui artifacts
runs whose tree had been published meanwhile (key 7e3a3405a2 published 22:34Z, run 46517677637 re-run 22:56Z).
Each such re-run starts a full artifacts attempt. The step now reads the CDN again (no API call) just before the
re-run decision; this guard keeps that read after the first gh call and before the re-run POST.

Run: python3 tests/test_cmux_tui_tree_request_rechecks_after_wait.py
"""
from __future__ import annotations

import json
import os
import subprocess
import tempfile
import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
WORKFLOW = ROOT / ".github/workflows/cmux-tui-tree-request.yml"


def step_script() -> str:
    job = yaml.safe_load(WORKFLOW.read_text(encoding="utf-8"))["jobs"]["request"]
    return next(str(s["run"]) for s in job["steps"] if s.get("id") == "request")


class RechecksAfterWait(unittest.TestCase):
    def test_recheck_sits_between_the_first_gh_call_and_the_rerun(self) -> None:
        lines = step_script().splitlines()
        code = [(i, l.strip()) for i, l in enumerate(lines) if not l.strip().startswith("#")]
        first_gh = next(i for i, l in code if l.startswith("gh api "))
        rerun = next(i for i, l in code if "cmux_tui_tree_request_rerun.py" in l)
        checks = [i for i, l in code if l == "if tree_published; then"]
        self.assertTrue(any(i < first_gh for i in checks), "the first published check must precede any gh call")
        self.assertTrue(any(first_gh < i < rerun for i in checks),
                        "a published check must run after the gh calls (budget waits) and before the re-run")

    def test_tree_published_reads_both_files_and_matches_the_key(self) -> None:
        script = step_script()
        body = script[script.index("tree_published() {"):script.index("if tree_published; then")]
        with tempfile.TemporaryDirectory() as tmp:
            d = Path(tmp)
            (d / "bin").mkdir()
            curl = d / "bin/curl"
            # Copies $BODY (a source/completion document keyed $KEY_SERVED) to the -o file; exit 22 when PUBLISHED
            # is empty.
            curl.write_text('#!/usr/bin/env bash\n[ -n "$PUBLISHED" ] || exit 22\n'
                            'while [ $# -gt 0 ]; do [ "$1" = -o ] && sed "s/KEY/$KEY_SERVED/" "$BODY" > "$2"; shift; done\n',
                            encoding="utf-8")
            digest = "e" * 64
            (d / "body.json").write_text(json.dumps({"key": "KEY", "binaries": {
                n: digest for n in ("cmux-tui-aarch64-apple-darwin", "cmux-tui-app-host-aarch64-apple-darwin",
                                    "cmux-tui-cloud-server-aarch64-apple-darwin")}}), encoding="utf-8")
            curl.chmod(0o755)
            key = "c" * 40
            prog = f'key={key}\nbase=https://example.invalid\n{body}\ntree_published'
            def run(published: str, served: str) -> int:
                env = {**os.environ, "PATH": f"{d / 'bin'}:{os.environ['PATH']}", "RUNNER_TEMP": tmp,
                       "GITHUB_RUN_ID": "1", "BODY": str(d / "body.json"), "PUBLISHED": published, "KEY_SERVED": served}
                return subprocess.run(["bash", "-c", prog], env=env, capture_output=True, stdin=subprocess.DEVNULL).returncode
            self.assertEqual(run("1", key), 0)
            self.assertNotEqual(run("", key), 0)
            self.assertNotEqual(run("1", "d" * 40), 0)


if __name__ == "__main__":
    unittest.main()
