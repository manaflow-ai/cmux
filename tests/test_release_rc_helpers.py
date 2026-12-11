"""Keep the release-candidate signing path free of duplicate cold helper steps."""

from __future__ import annotations

from pathlib import Path

import yaml


ROOT = Path(__file__).resolve().parents[1]
WORKFLOW = ROOT / ".github/workflows/release.yml"


def _job(name: str) -> dict:
    document = yaml.safe_load(WORKFLOW.read_text(encoding="utf-8"))
    return document["jobs"][name]


def _overlay_downloads(job: dict) -> list[dict]:
    return [
        step
        for step in job["steps"]
        if step.get("uses", "").startswith("actions/download-artifact@")
        and (step.get("with") or {}).get("pattern") == "ci-infra-overlay-*"
    ]


def test_release_signing_has_one_overlay_download():
    """The overlay is already prepared by ci-infra-overlay and must be laid once."""
    downloads = _overlay_downloads(_job("build-sign-notarize"))
    assert len(downloads) == 1, f"expected one overlay download, found {len(downloads)}"
    assert downloads[0]["with"]["merge-multiple"] is True
    assert downloads[0]["with"]["path"] == "scripts/ci"


def test_release_has_independent_rc_helpers():
    """The signing job keeps its three independent preparation helpers in parallel."""
    needs = set(_job("build-sign-notarize")["needs"])
    assert {"build-ghostty-cli-helper", "resolve-release-cmux-tui-client", "pick-sign-runner"} <= needs
