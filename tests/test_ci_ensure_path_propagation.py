#!/usr/bin/env python3
"""Structural guard: single-script ci/steps* callers of scripts/ci/ensure-*.sh must propagate PATH/env.

Inside a single ci/run step script, $GITHUB_PATH and $GITHUB_ENV are NOT reloaded between lines
(unlike separate GitHub Actions workflow steps). A step that runs bare `bash scripts/ci/ensure-swift.sh`
silently drops the printed Swift bin directory on elastic Linux runners without Swift on default PATH
(cmux#87543 on w22: FileNotFoundError: swift). This guard audits every step in ci/steps.toml and
ci/steps.d/*.toml so no caller can regress PATH or env propagation.
"""

from __future__ import annotations

import pathlib
import re
import sys
import unittest

ROOT = pathlib.Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "scripts" / "ci"))
import ci_steps  # noqa: E402


_PATH_EXPORT_RE = re.compile(r"(?:^|[;\s&|])(?:export\s+)?PATH=", re.M)


def _strip_comments(script: str) -> str:
    return "\n".join(line for line in script.splitlines() if not line.lstrip().startswith("#"))


def find_ensure_propagation_violations(step_name: str, run_script: str) -> list[str]:
    """Return human-readable violations for a single step run script."""
    body = _strip_comments(run_script)
    violations: list[str] = []

    if "ensure-swift.sh" in body:
        captured = bool(
            re.search(r"\$\([^)]*ensure-swift\.sh[^)]*\)", body)
            or re.search(r"ensure-swift\.sh[^\n]*>\s*\S+", body)
            or re.search(r"ensure-swift\.sh[^\n]*\|\s*tee\s+\S+", body)
        )
        updates_path = bool(_PATH_EXPORT_RE.search(body))
        if not captured:
            violations.append(
                f"{step_name}: calls ensure-swift.sh without capturing its printed bin directory"
            )
        if not updates_path:
            violations.append(
                f"{step_name}: calls ensure-swift.sh without prepending/exporting the Swift bin directory onto PATH"
            )

    if "ensure-xcodegen.sh" in body:
        captured = bool(
            re.search(r"\$\([^)]*ensure-xcodegen\.sh[^)]*\)", body)
            or re.search(r"ensure-xcodegen\.sh[^\n]*>\s*\S+", body)
            or re.search(r"ensure-xcodegen\.sh[^\n]*\|\s*tee\s+\S+", body)
        )
        if not captured:
            violations.append(
                f"{step_name}: calls ensure-xcodegen.sh without capturing its printed binary path"
            )

    if "ensure-bun.sh" in body:
        if not _PATH_EXPORT_RE.search(body):
            violations.append(
                f"{step_name}: calls ensure-bun.sh inside step script without adding its bin directory to PATH"
            )

    if "ensure-gh-attestation.sh" in body:
        sourced = bool(re.search(r"(?:^|[;\s&|])(?:\.|source)\s+[^\n]*ensure-gh-attestation\.sh", body, re.M))
        if not sourced:
            violations.append(
                f"{step_name}: must source ensure-gh-attestation.sh (not run it in a subshell) so PATH persists"
            )

    if "ensure-openssl-pq.sh" in body and "--check" not in body:
        propagates = bool(
            re.search(r"CMUX_OPENSSL=", body)
            and (
                re.search(r"\$\([^)]*ensure-openssl-pq\.sh[^)]*\)", body)
                or re.search(r"ensure-openssl-pq\.sh[^\n]*(?:>|\|\s*tee)", body)
            )
        )
        if not propagates:
            violations.append(
                f"{step_name}: calls ensure-openssl-pq.sh without capturing and exporting CMUX_OPENSSL"
            )

    if "ensure-system-chrome.sh" in body:
        propagates = bool(
            re.search(r"CMUX_CHROME_HEADLESS_SHELL", body)
            and re.search(r"export\s+", body)
        )
        if not propagates:
            violations.append(
                f"{step_name}: calls ensure-system-chrome.sh without exporting CMUX_CHROME_HEADLESS_SHELL"
            )

    return violations


class EnsurePathPropagationTests(unittest.TestCase):
    def test_all_ci_steps_propagate_ensure_helper_paths(self) -> None:
        table = ci_steps.load(ROOT / "ci" / "steps.toml")
        all_violations: list[str] = []
        for name, step in sorted(table.steps.items()):
            all_violations.extend(find_ensure_propagation_violations(name, step.run))
        self.assertEqual(
            all_violations,
            [],
            "ci/steps* callers of scripts/ci/ensure-*.sh must propagate PATH/env inside the same script:\n"
            + "\n".join(f"  - {v}" for v in all_violations),
        )

    def test_swift_linux_targets_propagates_swift_path(self) -> None:
        table = ci_steps.load(ROOT / "ci" / "steps.toml")
        step = table.steps["swift-linux-targets"]
        self.assertIn("scripts/ci/ensure-swift.sh", step.run)
        self.assertIn("export PATH=", step.run)
        self.assertEqual(find_ensure_propagation_violations("swift-linux-targets", step.run), [])

    def test_validator_rejects_bare_ensure_swift_call(self) -> None:
        buggy = (
            "set -euo pipefail\n"
            "bash scripts/ci/ensure-swift.sh\n"
            "python3 scripts/ci/swift_linux_targets.py --verify\n"
        )
        violations = find_ensure_propagation_violations("swift-linux-targets", buggy)
        self.assertEqual(len(violations), 2)
        self.assertTrue(any("without capturing" in v for v in violations))
        self.assertTrue(any("onto PATH" in v for v in violations))

    def test_validator_accepts_captured_and_exported_ensure_swift_call(self) -> None:
        fixed = (
            "set -euo pipefail\n"
            "swift_bin=\"$(flock \"$CI_TOOLS/swift-setup.lock\" bash scripts/ci/ensure-swift.sh | tail -n 1)\"\n"
            "export PATH=\"${swift_bin}:${PATH}\"\n"
            "python3 scripts/ci/swift_linux_targets.py --verify\n"
        )
        self.assertEqual(find_ensure_propagation_violations("swift-linux-targets", fixed), [])

    def test_validator_rejects_subshell_ensure_gh_attestation(self) -> None:
        buggy = "bash scripts/ci/ensure-gh-attestation.sh\ngh attestation verify foo\n"
        violations = find_ensure_propagation_violations("attest-step", buggy)
        self.assertEqual(len(violations), 1)
        self.assertIn("source ensure-gh-attestation.sh", violations[0])


if __name__ == "__main__":
    unittest.main()
