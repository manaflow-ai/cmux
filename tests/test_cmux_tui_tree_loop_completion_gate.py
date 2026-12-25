"""The cmux-tui tree loop treats completion.json as the publication gate.

The publisher writes source.json before the binaries and completion.json last. A cancelled run can therefore
leave source.json behind while the tree is unusable; the loop must keep building until both manifests and the
required arm64 runtime digests are present and keyed to the requested tree.

Run: python3 tests/test_cmux_tui_tree_loop_completion_gate.py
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
WORKFLOW = ROOT / ".github/workflows/cmux-tui-tree-loop.yml"
KEY = "c" * 40
NAMES = (
    "cmux-tui-aarch64-apple-darwin",
    "cmux-tui-app-host-aarch64-apple-darwin",
    "cmux-tui-cloud-server-aarch64-apple-darwin",
)


def step_script() -> str:
    job = yaml.safe_load(WORKFLOW.read_text(encoding="utf-8"))["jobs"]["pass"]
    return next(str(s["run"]) for s in job["steps"] if "gh workflow run" in str(s.get("run", "")))


def tree_published_function() -> str:
    script = step_script()
    start = script.index("tree_published() {")
    end = script.index("if tree_published; then", start)
    return script[start:end]


class TreeLoopCompletionGate(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        self.bin = self.root / "bin"
        self.bin.mkdir()
        (self.bin / "curl").write_text(
            """#!/usr/bin/env bash
set -euo pipefail
url=""
output=""
while (($#)); do
  case "$1" in
    *source.json*|*completion.json*) url="$1" ;;
    -o) output="$2"; shift ;;
  esac
  shift
done
case "$url" in
  *source.json*) input="$SOURCE_JSON" ;;
  *completion.json*) input="$COMPLETION_JSON" ;;
  *) exit 22 ;;
esac
[[ -n "$input" && -f "$input" && -n "$output" ]] || exit 22
cp "$input" "$output"
""",
            encoding="utf-8",
        )
        (self.bin / "curl").chmod(0o755)
        self.source = self.root / "source.json"
        self.completion = self.root / "completion.json"

    def run_gate(self, *, completion: dict | None, source_key: str = KEY, completion_key: str = KEY) -> int:
        self.source.write_text(json.dumps({"key": source_key}), encoding="utf-8")
        if completion is None:
            self.completion.unlink(missing_ok=True)
        else:
            payload = {**completion, "key": completion_key}
            self.completion.write_text(json.dumps(payload), encoding="utf-8")
        runner_temp = self.root / "runner-temp"
        runner_temp.mkdir(exist_ok=True)
        env = {
            **os.environ,
            "PATH": f"{self.bin}:{os.environ['PATH']}",
            "RUNNER_TEMP": str(runner_temp),
            "GITHUB_RUN_ID": "1",
            "SOURCE_JSON": str(self.source),
            "COMPLETION_JSON": str(self.completion),
        }
        script = f"key={KEY}\nbase=https://example.invalid\n{tree_published_function()}\ntree_published"
        return subprocess.run(["bash", "-c", script], env=env, check=False).returncode

    def test_source_without_completion_is_not_published(self) -> None:
        self.assertNotEqual(self.run_gate(completion=None), 0)

    def test_matching_completion_and_digests_are_published(self) -> None:
        digest = "e" * 64
        self.assertEqual(self.run_gate(completion={"binaries": {name: digest for name in NAMES}}), 0)

    def test_mismatched_key_or_digest_is_not_published(self) -> None:
        digest = "e" * 64
        binaries = {name: digest for name in NAMES}
        self.assertNotEqual(self.run_gate(completion={"binaries": binaries}, completion_key="d" * 40), 0)
        binaries[NAMES[-1]] = "not-a-digest"
        self.assertNotEqual(self.run_gate(completion={"binaries": binaries}), 0)




class TreeLoopIntelWarmupWiring(unittest.TestCase):
    def test_tree_loop_dispatches_include_intel_and_artifacts_wires_it(self) -> None:
        script = step_script()
        self.assertIn("universal_published()", script)
        self.assertIn("universal.json", script)
        self.assertIn("-f include_intel=true", script)

        artifacts = yaml.safe_load((ROOT / ".github/workflows/cmux-tui-artifacts.yml").read_text(encoding="utf-8"))
        inputs = (artifacts.get("on") or artifacts[True])["workflow_dispatch"]["inputs"]
        self.assertIn("include_intel", inputs)
        self.assertIs(inputs["include_intel"]["default"], False)
        self.assertIn("inputs.include_intel == true", artifacts["env"]["CMUX_TUI_DARWIN_X86_64"])

    def test_the_artifacts_run_owns_the_intel_key_and_newer_intel_builds_replace_older_ones(self) -> None:
        artifacts = yaml.safe_load((ROOT / ".github/workflows/cmux-tui-artifacts.yml").read_text(encoding="utf-8"))
        inspect = next(s for s in artifacts["jobs"]["tree-preflight"]["steps"] if s.get("id") == "inspect")
        self.assertIn('${INCLUDE_INTEL:-}" == 1', inspect["run"])
        build = artifacts["jobs"]["build"]["concurrency"]
        self.assertIn("intel-prewarm-feat-cmux-next", build["group"])
        self.assertIn("inputs.include_intel", build["cancel-in-progress"])
        self.assertIn("github.event_name == 'workflow_dispatch'", build["cancel-in-progress"])


if __name__ == "__main__":
    unittest.main()
