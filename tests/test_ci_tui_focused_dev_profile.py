"""Only a cmux-tui.yml focused run builds its macOS-on-Linux dogfood artifact with the dev profile.

A focused dispatch from a lane branch has no warm target, so its cold release-profile cross build took
60m08s of a 61 min step (job 141282724003, 2026-11-29). Its artifact is the lane's own dogfood download
(scripts/verify-cmux-tui-hosted.sh), never shipped, so it builds with LTO off and 16 codegen units.
Every other caller (full runs, the artifacts, nightly and release workflows) keeps the release profile:
dev_profile defaults to false and only cmux-tui.yml passes it, gated on focused mode.
"""
from __future__ import annotations

import re
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
PACKAGE = ROOT / ".github/workflows/cmux-tui-build-package.yml"
TUI = ROOT / ".github/workflows/cmux-tui.yml"


def _on(doc: dict) -> dict:
    return doc.get("on", doc.get(True))


def test_dev_profile_defaults_off() -> None:
    inputs = _on(yaml.safe_load(PACKAGE.read_text(encoding="utf-8")))["workflow_call"]["inputs"]
    assert inputs["dev_profile"]["type"] == "boolean"
    assert inputs["dev_profile"]["default"] is False


def test_dev_profile_only_sets_cargo_env_when_true() -> None:
    text = PACKAGE.read_text(encoding="utf-8")
    assert "DEV_PROFILE: ${{ inputs.dev_profile }}" in text
    block = re.search(r'if \[\[ "\$DEV_PROFILE" == "true" \]\]; then\n(.*?)\n\s*fi\n', text, re.S)
    assert block, "dev_profile export block missing"
    assert "CARGO_PROFILE_RELEASE_LTO=off" in block.group(1)
    assert "CARGO_PROFILE_RELEASE_CODEGEN_UNITS=16" in block.group(1)


def test_only_cmux_tui_focused_passes_dev_profile() -> None:
    callers = [p for p in (ROOT / ".github/workflows").glob("*.yml") if "dev_profile:" in p.read_text(encoding="utf-8")]
    assert sorted(p.name for p in callers) == ["cmux-tui-build-package.yml", "cmux-tui.yml"], callers
    job = yaml.safe_load(TUI.read_text(encoding="utf-8"))["jobs"]["build-artifacts"]
    assert job["with"]["dev_profile"] == "${{ inputs.mode == 'focused' }}"


def load_tests(loader, tests, pattern):
    """unittest.main() below runs this file's test_ functions too, each its own case: a direct run judges every one."""
    import unittest
    tests.addTests(unittest.FunctionTestCase(f) for n, f in sorted(globals().items())
                   if n.startswith("test_") and callable(f) and not isinstance(f, type))
    return tests


if __name__ == "__main__":
    import unittest

    unittest.main()
