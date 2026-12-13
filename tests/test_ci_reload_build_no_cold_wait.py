#!/usr/bin/env python3
"""reload-build.yml neither builds acpmux cold nor waits past its own deadline for a cmux-tui tree.

A frame-pacing build compiled acpmux cold for 22 min (git clean wipes cmux-tui/target), then reload.sh waited up
to 2700 s for HEAD's own cmux-tui tree after the client step had already chosen an older published tree, and the
60-minute limit cancelled the job (job 141247389694, 2026-11-29)."""
from __future__ import annotations

from pathlib import Path
import re
import unittest

ROOT = Path(__file__).resolve().parents[1]
WORKFLOW = ROOT / ".github/workflows/reload-build.yml"


def step(text: str, name: str) -> str:
    start = text.index(f"- name: {name}\n")
    end = re.search(r"\n      - name: ", text[start + 1:])
    return text[start: start + 1 + end.start()] if end else text[start:]


class ReloadBuildNoColdWait(unittest.TestCase):
    text = WORKFLOW.read_text()

    def test_timer_sets_the_job_deadline(self) -> None:
        body = step(self.text, "Start timer")
        self.assertIn('JOB_END_EPOCH=$((now + 60 * 60', body)
        self.assertIn("timeout-minutes: 60", self.text)

    def test_acpmux_uses_the_stable_target_dir_for_trusted_self_hosted_runs(self) -> None:
        body = step(self.text, "Build in-tree acpmux (macOS)")
        self.assertIn("runner.environment == 'self-hosted' && !startsWith(github.event_name, 'pull_request')", body)
        self.assertIn("needs.resolve-ref.outputs.trusted_ref == 'true'", body)
        self.assertIn("fleet_rust_target_dir acpmux-reload-build", body)
        self.assertIn('export CMUX_NEXT_ACPMUX_TARGET_DIR="$dir"', body)
        self.assertIn("CMUX_NEXT_ACPMUX_TARGET_DIR", (ROOT / "scripts/cmux-next/build-acpmux.sh").read_text())

    def test_release_acpmux_takes_the_published_tree_binary_before_cargo(self) -> None:
        # A fresh-cloned VM has no warm target dir: job 141712616271 (2026-11-30) compiled acpmux 54.8 min and
        # was cut at 60. The tree's attested acpmux comes first; Cargo only on a miss.
        body = step(self.text, "Build in-tree acpmux (macOS)")
        fetch = body.index("pin-cmux-tui.sh fetch-acpmux")
        self.assertIn('[[ "$ACPMUX_PROFILE" == release', body)
        self.assertIn("env -u CMUX_TUI_TREE_KEY CMUX_TUI_TREE_WAIT_SECONDS=0 timeout 300", body)
        self.assertIn('build-acpmux.sh --cached-only --output "$acpmux_bin"', body)
        self.assertLess(fetch, body.index("./scripts/install-rust-ci.sh"))
        self.assertLess(fetch, body.index('scripts/cmux-next/build-acpmux.sh --output "$acpmux_bin"'))

    def test_older_tree_fallback_is_the_tree_the_app_bundles(self) -> None:
        body = step(self.text, "Install and validate matching published cmux-tui client (macOS)")
        self.assertIn("older-tree-for-tip.sh", body)
        self.assertRegex(body, r'echo "CMUX_TUI_TREE_KEY=\$\(sed -n .s/\^key=//p. <<<"\$older"\)" >> "\$GITHUB_ENV"')
        self.assertIn("CMUX_TUI_TREE_KEY", (ROOT / "scripts/cmux-next/pin-cmux-tui.sh").read_text())

    def test_app_build_wait_is_bounded_by_the_deadline_and_can_read_runs(self) -> None:
        body = step(self.text, "Build tagged macOS app")
        self.assertIn("GH_TOKEN: ${{ github.token }}", body)
        self.assertIn("JOB_END_EPOCH - $(date +%s) - 1200", body)
        self.assertIn('export CMUX_TUI_TREE_WAIT_SECONDS="$tree_wait"', body)
        self.assertLess(body.index("CMUX_TUI_TREE_WAIT_SECONDS"), body.index("run_reload"))


if __name__ == "__main__":
    unittest.main()
