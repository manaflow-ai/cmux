#!/usr/bin/env python3
"""Offline deterministic tests for scripts/cmux-next/release_tui_slice_preflight.py and release.yml gating."""
from __future__ import annotations

import hashlib
from pathlib import Path
import sys
import unittest
import urllib.error

import yaml

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts/cmux-next"))

import release_tui_slice_preflight as preflight

RELEASE_WORKFLOW = ROOT / ".github/workflows/release.yml"
COMMIT = "a" * 40
UNIVERSAL_COMMIT = "c" * 40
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
                "commit": COMMIT,
                "binaries": _binaries_for("aarch64-apple-darwin", "x86_64-apple-darwin"),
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
        self.assertEqual(result.commit, COMMIT)
        self.assertFalse(result.arm64_only)
        self.assertTrue(result.within_budget)

    def test_follows_universal_json_commit_to_full_manifest(self) -> None:
        # Replays v2.0.0 prepare run 49715758418: initial commit manifest is ARM-only,
        # universal.json["binaries"] only has the 2 top-level cmux-tui-* entries, and
        # universal.json["commit"] points to the full universal manifest with all 7/7 + 7/7 binaries.
        docs = {
            f"http://127.0.0.1/cmux-tui/{COMMIT}/manifest.json": {
                "commit": COMMIT,
                "binaries": _binaries_for("aarch64-apple-darwin"),
            },
            f"http://127.0.0.1/cmux-tui/tree/{KEY}/universal.json": {
                "key": KEY,
                "commit": UNIVERSAL_COMMIT,
                "manifest": "manifest.json",
                "binaries": {
                    "cmux-tui-aarch64-apple-darwin": hashlib.sha256(b"arm").hexdigest(),
                    "cmux-tui-x86_64-apple-darwin": hashlib.sha256(b"x64").hexdigest(),
                },
            },
            f"http://127.0.0.1/cmux-tui/{UNIVERSAL_COMMIT}/manifest.json": {
                "commit": UNIVERSAL_COMMIT,
                "binaries": _binaries_for("aarch64-apple-darwin", "x86_64-apple-darwin"),
            },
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
            prepare_tag="v2.0.0",
            base_url="http://127.0.0.1/cmux-tui",
            fetcher=fetch,
            clock=FakeClock([0.0, 0.1, 0.2, 0.3, 0.4, 0.5]),
        )
        self.assertEqual(result.status, "PASS")
        self.assertEqual(result.exit_code, 0)
        self.assertEqual(result.commit, UNIVERSAL_COMMIT)
        self.assertEqual(result.resolved_commit, COMMIT)
        by_target = {a.target: a for a in result.arch_results}
        self.assertEqual(len(by_target["aarch64-apple-darwin"].present), 7)
        self.assertEqual(len(by_target["x86_64-apple-darwin"].present), 7)
        self.assertIn(UNIVERSAL_COMMIT[:12], by_target["x86_64-apple-darwin"].source)

    def test_refuses_universal_json_with_mismatched_tree_key(self) -> None:
        docs = {
            f"http://127.0.0.1/cmux-tui/{COMMIT}/manifest.json": {
                "commit": COMMIT,
                "binaries": _binaries_for("aarch64-apple-darwin"),
            },
            f"http://127.0.0.1/cmux-tui/tree/{KEY}/universal.json": {
                "key": "d" * 40,  # wrong tree key
                "commit": UNIVERSAL_COMMIT,
                "manifest": "manifest.json",
            },
            f"http://127.0.0.1/cmux-tui/{UNIVERSAL_COMMIT}/manifest.json": {
                "commit": UNIVERSAL_COMMIT,
                "binaries": _binaries_for("aarch64-apple-darwin", "x86_64-apple-darwin"),
            },
        }

        def fetch(url: str, _t: float) -> dict:
            if url not in docs:
                raise OSError("404")
            return docs[url]

        result = preflight.run_preflight(
            commit=COMMIT,
            key=KEY,
            variants_raw="all",
            event_name="push",
            base_url="http://127.0.0.1/cmux-tui",
            fetcher=fetch,
            clock=FakeClock([0.0, 0.1, 0.2, 0.3, 0.4]),
        )
        self.assertEqual(result.status, "FAIL")
        self.assertEqual(result.commit, COMMIT)

    def test_uses_same_commit_manifest_universal_json_supplement(self) -> None:
        docs = {
            f"http://127.0.0.1/cmux-tui/{COMMIT}/manifest.json": {
                "commit": COMMIT,
                "binaries": _binaries_for("aarch64-apple-darwin"),
            },
            f"http://127.0.0.1/cmux-tui/{COMMIT}/manifest-universal.json": {
                "commit": COMMIT,
                "binaries": _binaries_for("x86_64-apple-darwin"),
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
        self.assertEqual(result.commit, COMMIT)
        x64 = next(a for a in result.arch_results if a.target == "x86_64-apple-darwin")
        self.assertEqual(x64.source, "manifest.json+manifest-universal.json")

    def test_fails_fast_when_x86_64_companion_missing_for_all_variants(self) -> None:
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
            clock=FakeClock([0.0, 0.1, 0.2, 0.3, 0.4]),
        )
        self.assertEqual(result.status, "FAIL")
        self.assertEqual(result.exit_code, 2)
        self.assertIn("cmux-tui-holder-x86_64-apple-darwin", result.summary)
        self.assertIn("x86_64-apple-darwin", result.fix_command)

    def test_uses_universal_json_supplement_when_commit_is_same(self) -> None:
        docs = {
            f"http://127.0.0.1/cmux-tui/{COMMIT}/manifest.json": {
                "binaries": _binaries_for("aarch64-apple-darwin")
            },
            f"http://127.0.0.1/cmux-tui/tree/{KEY}/universal.json": {
                "key": KEY,
                "commit": COMMIT,
                "binaries": _binaries_for("x86_64-apple-darwin"),
            },
        }

        def fetch(url: str, _t: float) -> dict:
            if url not in docs:
                raise OSError("404")
            return docs[url]

        result = preflight.run_preflight(
            commit=COMMIT,
            key=KEY,
            variants_raw="universal",
            event_name="push",
            base_url="http://127.0.0.1/cmux-tui",
            fetcher=fetch,
            clock=FakeClock([0.0, 0.1, 0.2, 0.3, 0.4]),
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
            clock=FakeClock([0.0, 0.1, 0.2, 0.3, 0.4]),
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

    def test_release_workflow_gates_mac_jobs_and_exports_universal_commit(self) -> None:
        doc = yaml.safe_load(RELEASE_WORKFLOW.read_text(encoding="utf-8"))
        jobs = doc["jobs"]

        resolve_job = jobs["resolve-release-cmux-tui-client"]
        self.assertEqual(set(resolve_job["needs"]), {"pick-sign-runner", "resolve-variants"})
        self.assertEqual(
            resolve_job["outputs"]["commit"],
            "${{ steps.preflight-slices.outputs.commit || steps.resolve.outputs.commit }}",
        )
        step_runs = [str(s.get("run", "")) for s in resolve_job["steps"]]
        self.assertTrue(
            any("scripts/cmux-next/release_tui_slice_preflight.py" in r for r in step_runs),
            "resolve-release-cmux-tui-client must run release_tui_slice_preflight.py on Linux",
        )

        for sign_job in ("build-sign-notarize", "build-sign-notarize-blacksmith"):
            sign_needs = set(jobs[sign_job]["needs"])
            self.assertTrue(
                {"build-ghostty-cli-helper", "resolve-release-cmux-tui-client", "resolve-variants"} <= sign_needs,
                f"{sign_job} must wait for resolve-release-cmux-tui-client's Linux slice preflight",
            )

    def test_retries_transient_read_timeout_and_caps_per_attempt_timeout(self) -> None:
        manifest_url = f"http://127.0.0.1/cmux-tui/{COMMIT}/manifest.json"
        seen_timeouts: list[float] = []
        sleeps: list[float] = []

        def fetch(url: str, timeout: float) -> dict:
            self.assertEqual(url, manifest_url)
            seen_timeouts.append(timeout)
            if len(seen_timeouts) == 1:
                raise TimeoutError("The read operation timed out")
            return {
                "commit": COMMIT,
                "binaries": _binaries_for("aarch64-apple-darwin", "x86_64-apple-darwin"),
            }

        result = preflight.run_preflight(
            commit=COMMIT,
            key=KEY,
            variants_raw="arm64 x86_64 universal",
            event_name="push",
            base_url="http://127.0.0.1/cmux-tui",
            fetcher=fetch,
            clock=FakeClock([0.0, 0.0, 8.0, 8.5, 9.0]),
            sleep=sleeps.append,
        )
        self.assertEqual(result.status, "PASS")
        self.assertEqual(result.exit_code, 0)
        self.assertEqual(len(seen_timeouts), 2)
        self.assertTrue(all(t <= preflight.DEFAULT_ATTEMPT_TIMEOUT_SECONDS for t in seen_timeouts))
        self.assertEqual(sleeps, [preflight.DEFAULT_RETRY_BACKOFF_SECONDS])

    def test_does_not_retry_http_404_on_primary_manifest(self) -> None:
        attempts = 0
        sleeps: list[float] = []

        def fetch(url: str, _t: float) -> dict:
            nonlocal attempts
            attempts += 1
            raise urllib.error.HTTPError(url, 404, "Not Found", hdrs=None, fp=None)

        result = preflight.run_preflight(
            commit=COMMIT,
            key=KEY,
            variants_raw="arm64",
            base_url="http://127.0.0.1/cmux-tui",
            fetcher=fetch,
            clock=FakeClock([0.0, 0.1, 0.2]),
            sleep=sleeps.append,
        )
        self.assertEqual(result.status, "FAIL")
        self.assertEqual(attempts, 1)
        self.assertEqual(sleeps, [])

    def test_retries_transient_http_503_on_universal_json(self) -> None:
        docs = {
            f"http://127.0.0.1/cmux-tui/{COMMIT}/manifest.json": {
                "commit": COMMIT,
                "binaries": _binaries_for("aarch64-apple-darwin"),
            },
            f"http://127.0.0.1/cmux-tui/tree/{KEY}/universal.json": {
                "key": KEY,
                "commit": COMMIT,
                "binaries": _binaries_for("x86_64-apple-darwin"),
            },
        }
        uni_attempts = 0
        sleeps: list[float] = []

        def fetch(url: str, _t: float) -> dict:
            nonlocal uni_attempts
            if url.endswith("/universal.json"):
                uni_attempts += 1
                if uni_attempts == 1:
                    raise urllib.error.HTTPError(url, 503, "Service Unavailable", hdrs=None, fp=None)
            if url not in docs:
                raise urllib.error.HTTPError(url, 404, "Not Found", hdrs=None, fp=None)
            return docs[url]

        result = preflight.run_preflight(
            commit=COMMIT,
            key=KEY,
            variants_raw="universal",
            event_name="push",
            base_url="http://127.0.0.1/cmux-tui",
            fetcher=fetch,
            clock=FakeClock([0.0, 0.1, 0.2, 0.3, 0.4, 1.0, 1.5, 2.0]),
            sleep=sleeps.append,
        )
        self.assertEqual(result.status, "PASS")
        self.assertEqual(uni_attempts, 2)
        self.assertEqual(sleeps, [preflight.DEFAULT_RETRY_BACKOFF_SECONDS])


if __name__ == "__main__":
    unittest.main()
