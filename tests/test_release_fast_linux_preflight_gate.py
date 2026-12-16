#!/usr/bin/env python3
"""Offline deterministic tests for scripts/cmux-next/release_tui_slice_preflight.py and release.yml gating."""
from __future__ import annotations

import hashlib
import json
from pathlib import Path
import sys
import unittest

import yaml

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts/cmux-next"))

import release_tui_slice_preflight as preflight

RELEASE_WORKFLOW = ROOT / ".github/workflows/release.yml"
COMMIT = "a" * 40
KEY = "b" * 40


class FakeClock:
    def __init__(self, ticks: list[float]) -> None:
        self._ticks = list(ticks)
        self._last = ticks[-1] if ticks else 0.0

    def __call__(self) -> float:
        if self._ticks:
            self._last = self._ticks.pop(0)
        return self._last


def _binaries_for(*targets: str, omit: set[str] | None = None) -> dict[str, dict[str, str]]:
    omit = omit or set()
    out: dict[str, dict[str, str]] = {}
    for target in targets:
        for name in preflight.REQUIRED_BINARIES:
            full = f"{name}-{target}"
            if full in omit:
                continue
            out[full] = {"sha256": hashlib.sha256(full.encode()).hexdigest()}
    return out


class ReleaseTuiSlicePreflightTests(unittest.TestCase):
    def test_passes_when_all_7_arm64_and_x86_64_binaries_present(self) -> None:
        docs = {
            f"http://127.0.0.1/cmux-tui/{COMMIT}/manifest.json": {
                "binaries": _binaries_for("aarch64-apple-darwin", "x86_64-apple-darwin")
            }
        }
        result = preflight.run_preflight(
            commit=COMMIT,
            key=KEY,
            variants_raw="arm64 x86_64 universal",
            event_name="push",
            base_url="http://127.0.0.1/cmux-tui",
            fetcher=lambda url, _t: docs[url],
            clock=FakeClock([0.0, 0.1, 0.2]),
        )
        self.assertEqual(result.status, "PASS")
        self.assertEqual(result.exit_code, 0)
        self.assertFalse(result.arm64_only)
        self.assertTrue(result.within_budget)

    def test_fails_fast_when_x86_64_companion_missing_for_all_variants(self) -> None:
        # Replays RC 49676790002 class failure: missing x86_64 companion slice fails immediately on Linux.
        docs = {
            f"http://127.0.0.1/cmux-tui/{COMMIT}/manifest.json": {
                "binaries": _binaries_for(
                    "aarch64-apple-darwin",
                    "x86_64-apple-darwin",
                    omit={"cmux-tui-holder-x86_64-apple-darwin"},
                )
            }
        }

        def fetch(url: str, _t: float) -> dict:
            if url not in docs:
                raise OSError("404 not found")
            return docs[url]

        result = preflight.run_preflight(
            commit=COMMIT,
            key=KEY,
            variants_raw="arm64 x86_64 universal",
            event_name="workflow_dispatch",
            prepare_tag="v1.5.0",
            base_url="http://127.0.0.1/cmux-tui",
            fetcher=fetch,
            clock=FakeClock([0.0, 0.1, 0.2, 0.3]),
        )
        self.assertEqual(result.status, "FAIL")
        self.assertEqual(result.exit_code, 2)
        self.assertIn("cmux-tui-holder-x86_64-apple-darwin", result.summary)
        self.assertIn("x86_64-apple-darwin", result.fix_command)

    def test_uses_universal_json_supplement_for_missing_x86_64_entries(self) -> None:
        docs = {
            f"http://127.0.0.1/cmux-tui/{COMMIT}/manifest.json": {
                "binaries": _binaries_for("aarch64-apple-darwin")
            },
            f"http://127.0.0.1/cmux-tui/tree/{KEY}/universal.json": {
                "binaries": _binaries_for("x86_64-apple-darwin")
            },
        }
        result = preflight.run_preflight(
            commit=COMMIT,
            key=KEY,
            variants_raw="universal",
            event_name="push",
            base_url="http://127.0.0.1/cmux-tui",
            fetcher=lambda url, _t: docs[url],
            clock=FakeClock([0.0, 0.1, 0.2, 0.3]),
        )
        self.assertEqual(result.status, "PASS")
        self.assertEqual(result.exit_code, 0)
        x64 = next(a for a in result.arch_results if a.target == "x86_64-apple-darwin")
        self.assertEqual(x64.source, "manifest.json+universal.json")

    def test_unpinned_universal_dry_run_warns_and_sets_arm64_only(self) -> None:
        docs = {
            f"http://127.0.0.1/cmux-tui/{COMMIT}/manifest.json": {
                "binaries": _binaries_for("aarch64-apple-darwin")
            }
        }

        def fetch(url: str, _t: float) -> dict:
            if url not in docs:
                raise OSError("404")
            return docs[url]

        result = preflight.run_preflight(
            commit=COMMIT,
            key=KEY,
            variants_raw="universal",
            event_name="workflow_dispatch",
            prepare_tag="",
            base_url="http://127.0.0.1/cmux-tui",
            fetcher=fetch,
            clock=FakeClock([0.0, 0.1, 0.2, 0.3]),
        )
        self.assertEqual(result.status, "WARN")
        self.assertEqual(result.exit_code, 0)
        self.assertTrue(result.arm64_only)

    def test_arm64_only_variant_skips_x86_64_requirement(self) -> None:
        docs = {
            f"http://127.0.0.1/cmux-tui/{COMMIT}/manifest.json": {
                "binaries": _binaries_for("aarch64-apple-darwin")
            }
        }
        result = preflight.run_preflight(
            commit=COMMIT,
            key=KEY,
            variants_raw="arm64",
            event_name="push",
            base_url="http://127.0.0.1/cmux-tui",
            fetcher=lambda url, _t: docs[url],
            clock=FakeClock([0.0, 0.1, 0.2]),
        )
        self.assertEqual(result.status, "PASS")
        self.assertEqual(result.required_targets, ["aarch64-apple-darwin"])

    def test_rejects_bad_sha256_and_enforces_fake_clock_budget(self) -> None:
        bad = _binaries_for("aarch64-apple-darwin")
        bad["cmux-tui-aarch64-apple-darwin"] = {"sha256": "not-a-sha"}
        docs = {f"http://127.0.0.1/cmux-tui/{COMMIT}/manifest.json": {"binaries": bad}}
        result = preflight.run_preflight(
            commit=COMMIT,
            key=KEY,
            variants_raw="arm64",
            base_url="http://127.0.0.1/cmux-tui",
            fetcher=lambda url, _t: docs[url],
            clock=FakeClock([0.0, 0.1, 0.2]),
        )
        self.assertEqual(result.status, "FAIL")
        self.assertIn("invalid sha256", result.summary)

        # Budget overrun via injected virtual clock
        budget_fail = preflight.run_preflight(
            commit=COMMIT,
            key=KEY,
            variants_raw="arm64",
            budget_seconds=5.0,
            base_url="http://127.0.0.1/cmux-tui",
            fetcher=lambda url, _t: docs[url],
            clock=FakeClock([10.0, 10.5, 16.0]),
        )
        self.assertEqual(budget_fail.status, "FAIL")
        self.assertFalse(budget_fail.within_budget)

    def test_release_workflow_gates_mac_jobs_on_linux_tui_preflight(self) -> None:
        doc = yaml.safe_load(RELEASE_WORKFLOW.read_text(encoding="utf-8"))
        jobs = doc["jobs"]

        resolve_job = jobs["resolve-release-cmux-tui-client"]
        self.assertEqual(set(resolve_job["needs"]), {"pick-sign-runner", "resolve-variants"})
        step_runs = [str(s.get("run", "")) for s in resolve_job["steps"]]
        self.assertTrue(
            any("scripts/cmux-next/release_tui_slice_preflight.py" in r for r in step_runs),
            "resolve-release-cmux-tui-client must run release_tui_slice_preflight.py on Linux",
        )

        # Neither macOS signing job may queue before resolve-release-cmux-tui-client's Linux preflight passes!
        for sign_job in ("build-sign-notarize", "build-sign-notarize-blacksmith"):
            sign_needs = set(jobs[sign_job]["needs"])
            self.assertTrue(
                {"build-ghostty-cli-helper", "resolve-release-cmux-tui-client", "resolve-variants"} <= sign_needs,
                f"{sign_job} must wait for resolve-release-cmux-tui-client's Linux slice preflight",
            )


if __name__ == "__main__":
    unittest.main()
