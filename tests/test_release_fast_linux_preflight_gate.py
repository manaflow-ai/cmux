#!/usr/bin/env python3
"""Offline release preflight and NIGHTLY evidence tests.

Use --export-nightly-fixture NEW_DIR to generate synthetic inputs only. Stdout
contains the synthetic fixture pin and the argv for replaying the verifier.
"""
from __future__ import annotations

import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
import urllib.error
from unittest.mock import patch

import yaml

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts/cmux-next"))

import release_tui_slice_preflight as preflight

sys.path.insert(0, str(ROOT / "scripts/ci"))
import app_build_manifest
import nightly_prebuild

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


class ReleaseSnapshotTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.candidate = "d" * 40
        self.arm = "aarch64-apple-darwin"
        self.intel = "x86_64-apple-darwin"
        self.bins = {k: v["sha256"] for k, v in _binaries_for(self.arm, self.intel).items()}
        self.manifest = self.root / COMMIT / "manifest.json"
        self.manifest.parent.mkdir()
        self.manifest.write_text(json.dumps({"commit": COMMIT, "binaries": self.bins}))
        # Use the real preflight's JSON and the installer's key=value format.
        result = subprocess.run(
            [sys.executable, "-IB", preflight.__file__, "--commit", COMMIT, "--key", KEY,
             "--variants", "universal", "--base-url", self.root.as_uri(), "--json"],
            capture_output=True, check=True, env={})
        (self.root / "preflight.json").write_bytes(result.stdout)
        self.manifest = self.manifest.rename(self.root / "manifest.json")
        (self.root / "resolver.env").write_text(
            f"source_commit={self.candidate}\ncommit={COMMIT}\nkey={KEY}\n")
        self.version = self.root / "cmux-tui.version"
        self.version.write_text(
            f"source=release-manifest\nmode=tree\nkey={KEY}\ncommit={COMMIT}\n"
            f"url={preflight.DEFAULT_BASE_URL}/{COMMIT}/manifest.json\n"
            f"sha256={'e' * 64}\nversion=cmux-tui 1.2.3 ({COMMIT})\n"
            f"producer_arm64={COMMIT}\nproducer_x86_64={UNIVERSAL_COMMIT}\n")
        self.draft = self.root / "draft.json"
        self.draft.write_text(json.dumps(dict(id=42, draft=True, tag_name="v1.2.3",
                                              target_commitish=self.candidate)))

    def snapshot(self, expected, code):
        output = self.root / "output"
        result = subprocess.run(
            [sys.executable, "-IB", ROOT / "scripts/cmux-next/release_tui_snapshot.py",
             self.root, "--candidate", self.candidate, "--prepare-tag", "v1.2.3",
             "--draft-id", "42", "--variants", "universal"],
            capture_output=True, timeout=5,
            env={"GITHUB_OUTPUT": str(output), "GITHUB_STEP_SUMMARY": str(output)})
        self.assertFalse(output.exists())
        self.assertEqual(result.returncode, code, (result.stdout, result.stderr))
        report = json.loads(result.stdout)
        self.assertEqual(report["status"], expected)
        return report

    def test_snapshot_shows_distinct_slice_producers_and_all_digests(self):
        report = self.snapshot("verified", 0)
        self.assertEqual(report["digests"], self.bins)
        self.assertEqual(report["tui_producers"], {self.arm: COMMIT, self.intel: UNIVERSAL_COMMIT})
        self.assertEqual(report["candidate"], self.candidate)

    def test_snapshot_names_missing_companion_and_producer(self):
        missing = f"cmux-tui-holder-{self.intel}"
        self.bins.pop(missing)
        self.manifest.write_text(json.dumps({"commit": COMMIT, "binaries": self.bins}))
        self.version.write_text(self.version.read_text().split("producer_x86_64")[0])
        self.assertCountEqual(self.snapshot("missing", 1)["missing"], [missing, "producer_x86_64"])

    def test_snapshot_rejects_stale_draft_and_conflicting_adoption(self):
        self.draft.write_text(self.draft.read_text().replace(self.candidate, COMMIT))
        with self.version.open("a") as stream:
            stream.write(f"adopted_from={COMMIT}\n")
        self.manifest.write_text(json.dumps(dict(commit=COMMIT, binaries=self.bins,
                                                adoptedFrom=dict(commit=COMMIT, treeKey=KEY))))
        self.assertCountEqual(self.snapshot("invalid", 3)["invalid"], ["draft.json", "producer_x86_64"])

    def test_snapshot_bounds_reads_and_distinguishes_io_failure(self):
        self.draft.unlink()
        self.draft.symlink_to(self.draft)
        self.assertEqual(self.snapshot("unavailable", 2)["unavailable"], ["draft.json"])
        self.draft.unlink()
        self.draft.write_bytes(b" " * (1024 * 1024 + 1))
        self.assertEqual(self.snapshot("invalid", 3)["invalid"], ["draft.json"])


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


    def test_exports_manifest_universal_json_when_primary_manifest_is_arm64_only_rc3_replay(self) -> None:
        # Replays RC3 (#49818697523): write-once manifest.json is arm64-only while
        # manifest-universal.json holds all 7/7 aarch64 + 7/7 x86_64 binaries.
        docs = {
            f"http://127.0.0.1/cmux-tui/{COMMIT}/manifest.json": {
                "commit": COMMIT,
                "binaries": _binaries_for("aarch64-apple-darwin"),
            },
            f"http://127.0.0.1/cmux-tui/{COMMIT}/manifest-universal.json": {
                "commit": COMMIT,
                "binaries": _binaries_for("aarch64-apple-darwin", "x86_64-apple-darwin"),
            },
        }
        result = preflight.run_preflight(
            commit=COMMIT,
            key=KEY,
            variants_raw="arm64 x86_64 universal",
            event_name="workflow_dispatch",
            prepare_tag="v2.0.0",
            base_url="http://127.0.0.1/cmux-tui",
            fetcher=lambda url, _t: docs[url],
            clock=FakeClock([0.0, 0.1, 0.2, 0.3]),
        )
        self.assertEqual(result.status, "PASS")
        self.assertEqual(result.exit_code, 0)
        self.assertEqual(result.commit, COMMIT)
        self.assertEqual(result.manifest, "manifest-universal.json")
        self.assertEqual(result.to_dict()["manifest"], "manifest-universal.json")

        # Verify main() writes manifest=manifest-universal.json to GITHUB_OUTPUT.
        with tempfile.TemporaryDirectory() as tmp:
            gh_out = Path(tmp) / "gh-out.txt"
            gh_out.write_text("", encoding="utf-8")
            old_out = os.environ.get("GITHUB_OUTPUT")
            orig_run = preflight.run_preflight
            try:
                os.environ["GITHUB_OUTPUT"] = str(gh_out)
                preflight.run_preflight = lambda **kw: orig_run(fetcher=lambda url, _t: docs[url], **kw)
                rc = preflight.main([
                    "--commit", COMMIT,
                    "--key", KEY,
                    "--variants", "x86_64",
                    "--event-name", "workflow_dispatch",
                    "--prepare-tag", "v2.0.0",
                    "--base-url", "http://127.0.0.1/cmux-tui",
                ])
            finally:
                preflight.run_preflight = orig_run
                if old_out is None:
                    os.environ.pop("GITHUB_OUTPUT", None)
                else:
                    os.environ["GITHUB_OUTPUT"] = old_out
            self.assertEqual(rc, 0)
            outputs = dict(line.split("=", 1) for line in gh_out.read_text().splitlines() if "=" in line)
            self.assertEqual(outputs.get("commit"), COMMIT)
            self.assertEqual(outputs.get("manifest"), "manifest-universal.json")

    def test_exports_manifest_universal_json_when_following_universal_json_pointer(self) -> None:
        docs = {
            f"http://127.0.0.1/cmux-tui/{COMMIT}/manifest.json": {
                "commit": COMMIT,
                "binaries": _binaries_for("aarch64-apple-darwin"),
            },
            f"http://127.0.0.1/cmux-tui/tree/{KEY}/universal.json": {
                "key": KEY,
                "commit": UNIVERSAL_COMMIT,
                "manifest": "manifest-universal.json",
                "binaries": {
                    "cmux-tui-aarch64-apple-darwin": hashlib.sha256(b"arm").hexdigest(),
                    "cmux-tui-x86_64-apple-darwin": hashlib.sha256(b"x64").hexdigest(),
                },
            },
            f"http://127.0.0.1/cmux-tui/{UNIVERSAL_COMMIT}/manifest-universal.json": {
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
            event_name="push",
            base_url="http://127.0.0.1/cmux-tui",
            fetcher=fetch,
            clock=FakeClock([0.0, 0.1, 0.2, 0.3, 0.4, 0.5]),
        )
        self.assertEqual(result.status, "PASS")
        self.assertEqual(result.commit, UNIVERSAL_COMMIT)
        self.assertEqual(result.manifest, "manifest-universal.json")

    def test_release_workflow_wires_resolved_manifest_name_and_replays_rc3_install_step(self) -> None:
        doc = yaml.safe_load(RELEASE_WORKFLOW.read_text(encoding="utf-8"))
        jobs = doc["jobs"]
        resolve_job = jobs["resolve-release-cmux-tui-client"]
        self.assertEqual(
            resolve_job["outputs"].get("manifest"),
            "${{ steps.preflight-slices.outputs.manifest || 'manifest.json' }}",
        )

        for sign_job in ("build-sign-notarize", "build-sign-notarize-blacksmith"):
            step = next(
                s for s in jobs[sign_job]["steps"]
                if s.get("name") == "Install universal Ghostty CLI helper"
            )
            self.assertEqual(
                step["env"].get("CMUX_TUI_CLIENT_MANIFEST"),
                "${{ needs.resolve-release-cmux-tui-client.outputs.manifest }}",
            )
            steps = jobs[sign_job]["steps"]
            build = next(s for s in steps if s.get("name") == "Build app (Release)")
            self.assertLess(steps.index(step), steps.index(build))
            run_script = step["run"]
            self.assertIn('--release-tree-key "$CMUX_TUI_CLIENT_KEY"', run_script)
            self.assertIn("manifest-universal.json", run_script)
            self.assertIn("https://files.cmux.com/cmux-tui/${cmux_tui_commit}/${cmux_tui_manifest}", run_script)

        # Replay the exact shell step from build-sign-notarize with mocked tools.
        install_step = next(
            s for s in jobs["build-sign-notarize"]["steps"]
            if s.get("name") == "Install universal Ghostty CLI helper"
        )
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            fake_bin = root / "bin"
            fake_bin.mkdir()
            (root / "scripts" / "cmux-next").mkdir(parents=True)
            args_log = root / "install-args.txt"
            gh_env = root / "gh-env.txt"
            gh_env.write_text("", encoding="utf-8")

            # Fake scripts invoked around install-cmux-tui-client.sh
            for rel in (
                "scripts/install-prebuilt-ghostty-cli-helper.sh",
                "scripts/cmux-next/write-cmux-tui-version.sh",
                "scripts/thin-app-bundle.sh",
                "scripts/cmux-next/check-daemon-capabilities.sh",
            ):
                p = root / rel
                p.write_text("#!/bin/bash\nexit 0\n", encoding="utf-8")
                p.chmod(0o755)
            installer = root / "scripts/install-cmux-tui-client.sh"
            installer.write_text(
                "#!/bin/bash\nprintf '%s\n' \"$@\" > " + repr(str(args_log)) + "\n",
                encoding="utf-8",
            )
            installer.chmod(0o755)

            arm_only_json = json.dumps({"commit": COMMIT, "binaries": {"cmux-tui-aarch64-apple-darwin": "1" * 64}})
            univ_json = json.dumps({
                "commit": COMMIT,
                "binaries": {
                    "cmux-tui-aarch64-apple-darwin": "1" * 64,
                    "cmux-tui-x86_64-apple-darwin": "2" * 64,
                },
            })
            fake_curl = fake_bin / "curl"
            fake_curl.write_text(
                "#!/bin/bash\n"
                "url=\"${@: -1}\"\n"
                "if [[ \"$url\" == */manifest.json ]]; then\n"
                f"  printf '%s' {arm_only_json!r}\n"
                "  exit 0\n"
                "fi\n"
                "if [[ \"$url\" == */manifest-universal.json && \"${SERVE_UNIVERSAL:-1}\" == 1 ]]; then\n"
                f"  printf '%s' {univ_json!r}\n"
                "  exit 0\n"
                "fi\n"
                "exit 22\n",
                encoding="utf-8",
            )
            fake_curl.chmod(0o755)

            base_env = {
                **os.environ,
                "PATH": f"{fake_bin}:{os.environ['PATH']}",
                "GITHUB_ENV": str(gh_env),
                "RUNNER_TEMP": str(root),
                "GITHUB_EVENT_NAME": "workflow_dispatch",
                "PREPARE_TAG": "v2.0.0",
                "RELEASE_VARIANT": "x86_64",
                "CMUX_TUI_CLIENT_COMMIT": COMMIT,
                "CMUX_TUI_CLIENT_KEY": KEY,
                "CMUX_TUI_CLIENT_MANIFEST": "manifest-universal.json",
                "SERVE_UNIVERSAL": "1",
            }
            # (a) Explicit manifest-universal.json succeeds on x86_64.
            res = subprocess.run(["/bin/bash", "-e", "-c", install_step["run"]], cwd=root, env=base_env, capture_output=True, text=True)
            self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
            self.assertIn(f"https://files.cmux.com/cmux-tui/{COMMIT}/manifest-universal.json", args_log.read_text().splitlines())

            # (b) Defense-in-depth: manifest.json arm64-only falls back to manifest-universal.json.
            args_log.unlink()
            res_fb = subprocess.run(
                ["/bin/bash", "-e", "-c", install_step["run"]],
                cwd=root,
                env={**base_env, "CMUX_TUI_CLIENT_MANIFEST": "manifest.json"},
                capture_output=True,
                text=True,
            )
            self.assertEqual(res_fb.returncode, 0, res_fb.stdout + res_fb.stderr)
            self.assertIn(f"https://files.cmux.com/cmux-tui/{COMMIT}/manifest-universal.json", args_log.read_text().splitlines())

            # (c) Invalid manifest name fails closed before curl or installer.
            args_log.unlink()
            res_bad = subprocess.run(
                ["/bin/bash", "-e", "-c", install_step["run"]],
                cwd=root,
                env={**base_env, "CMUX_TUI_CLIENT_MANIFEST": "../evil.json"},
                capture_output=True,
                text=True,
            )
            self.assertNotEqual(res_bad.returncode, 0)
            self.assertFalse(args_log.exists())

            # (d) Missing x86_64 in both manifest.json and manifest-universal.json fails closed.
            res_miss = subprocess.run(
                ["/bin/bash", "-e", "-c", install_step["run"]],
                cwd=root,
                env={**base_env, "CMUX_TUI_CLIENT_MANIFEST": "manifest.json", "SERVE_UNIVERSAL": "0"},
                capture_output=True,
                text=True,
            )
            self.assertNotEqual(res_miss.returncode, 0)
            self.assertFalse(args_log.exists())


PRODUCER, INPUT = "c" * 40, "d" * 64
RUN = "49699117993"
BUILD = RUN + "01"
REF = "refs/heads/nightly-next"
NOTARY = "aabbccdd-1234-5678-90ab-cdef12345678"


class NightlyArtifactEvidenceTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.dmg = self.root / f"cmux-nightly-next-macos-arm64-{BUILD}.dmg"
        self.dmg.write_bytes(b"fixture DMG")
        _, self.manifest = app_build_manifest.build_manifest(dict(
            APP_INPUT_DIGEST=INPUT, HEAD_SHA=COMMIT, BUILD_SHA=COMMIT, DMG=str(self.dmg), RUN_ID=RUN))
        archive = self.root / nightly_prebuild.ARCHIVE_NAME
        archive.write_bytes(b"fixture prebuild")
        with patch.dict(os.environ, dict(GITHUB_JOB="nightly-next-build", NIGHTLY_BUILD_SHA=COMMIT,
                        GITHUB_RUN_ID=RUN, GITHUB_RUN_ATTEMPT="1", GITHUB_REF=REF,
                        CMUX_BUILD_CLEAN_ENV="fresh-clone", CMUX_CACHE_TRUST="trusted-writes-only"), clear=True):
            handoff = nightly_prebuild.write_manifest(archive)
        self.version = dict(source="release-manifest", mode="tree", key=KEY, commit=PRODUCER,
                            url=f"https://files.cmux.com/cmux-tui/{PRODUCER}/manifest.json",
                            version=f"cmux 1.0 ({PRODUCER})", sha256="e" * 64)
        self.receipt = dict(
            schema="nightly-evidence/1", archs=["arm64"], app_input_digest=INPUT,
            handoff=handoff, tui_producer_arm64=PRODUCER, tui_key=KEY, tui_commit=PRODUCER,
            tui_sha256=self.version["sha256"],
            identity=dict(schema="nightly-signed-v1", repo="manaflow-ai/cmux", job="nightly-next-one",
                          run=RUN, attempt=1, ref=REF, workflow=COMMIT, source=COMMIT, build=BUILD,
                          variant="arm64", team="7WLXT3NR37", appName="cmux NIGHTLY.app",
                          bundle="com.cmuxterm.app.nightly", channel="nightly",
                          prebuild=handoff["sha256"]),
            index=dict(notary=NOTARY, hashes={self.dmg.name: self.manifest["bundle_sha256"]}))
        self.pin = self.save()

    def save(self):
        (self.root / "manifest.json").write_text(json.dumps(self.manifest))
        (self.root / "cmux-tui.version").write_text("".join(f"{k}={v}\n" for k, v in self.version.items()))
        data = json.dumps(self.receipt).encode()
        (self.root / "receipt.json").write_bytes(data)
        return hashlib.sha256(data).hexdigest()

    def command(self, directory, *, pinned=True):
        cmd = [sys.executable, "-IB", str(ROOT / "scripts/cmux-next/nightly_artifact_evidence.py"),
               str(directory), "--candidate", COMMIT, "--input-digest", INPUT, "--run-id", RUN,
               "--tui-key", KEY, "--tui-producer", PRODUCER]
        if pinned:
            cmd.extend(["--receipt-sha256", self.pin])
        return cmd

    def expect(self, status, reason=None, *, pinned=True):
        proc = subprocess.run(self.command(self.root, pinned=pinned), capture_output=True, text=True, timeout=10,
                              env={"HOME": str(self.root), "PATH": os.environ["PATH"]})
        self.assertEqual(proc.returncode, ["verified", "missing", "unavailable", "mismatched"].index(status),
                         proc.stdout + proc.stderr)
        report = json.loads(proc.stdout)
        self.assertEqual(report["status"], status)
        if reason:
            self.assertIn(reason, report[status])
        if status == "verified":
            self.assertEqual(report["receipt_sha256"], self.pin)
            self.assertEqual(report["tui_producer_arm64"], PRODUCER)
        else:
            self.assertNotIn("receipt_sha256", report)

    def test_producer_manifests_and_pinned_checkpoint(self):
        self.assertIsNone(self.manifest["notarization_submission_id"])
        self.expect("verified")

    def seal_fixture(self):
        # Reproduce the one-job checkpoint using synthetic bytes and a one-use
        # key. The CLI receives only the resulting record and its public pin.
        identity = self.receipt["identity"]
        release = "cmux-nightly-next-macos-arm64.dmg"
        (self.root / release).write_bytes(self.dmg.read_bytes())
        (self.root / f"accepted-dmg-{BUILD}").write_text(NOTARY + "\n")
        daemon = self.root / "remote-daemon-assets"
        daemon.mkdir()
        (daemon / f"cmuxd-remote-manifest-{BUILD}.json").write_text("{}")
        env = dict(PATH=os.environ["PATH"], HOME=str(self.root), RUNNER_TEMP=str(self.root),
                   CHECKPOINT_KEY=os.urandom(32).hex(), GITHUB_OUTPUT=str(self.root / "outputs"),
                   GITHUB_REPOSITORY=identity["repo"], GITHUB_JOB=identity["job"],
                   GITHUB_REF=REF, GITHUB_EVENT_NAME="push", GITHUB_RUN_ID=RUN, GITHUB_RUN_ATTEMPT="1",
                   GITHUB_WORKFLOW_REF=f"manaflow-ai/cmux/.github/workflows/nightly.yml@{REF}",
                   GITHUB_WORKFLOW_SHA=COMMIT, GITHUB_SHA=COMMIT, BUILD_SHA=COMMIT,
                   TRACK="nightly-next", NIGHTLY_BUILD=BUILD, NIGHTLY_VARIANT="arm64",
                   CHANNEL_APP_NAME="cmux NIGHTLY", CHANNEL_BUNDLE_ID=identity["bundle"],
                   SIGN_CHANNEL="nightly", PREBUILD_SHA256=identity["prebuild"],
                   NIGHTLY_DMG_IMMUTABLE=self.dmg.name, NIGHTLY_DMG_RELEASE=release)
        subprocess.run(["node", ROOT / "scripts/nightly/signed-checkpoint.cjs", "save"],
                       cwd=self.root, env=env, check=True, capture_output=True, timeout=10)
        # Only the fields supplied above appear in the serialized associated
        # data. Authentication also checks their order against the real writer.
        read_index = """
const crypto = require('node:crypto'), fs = require('node:fs');
const id = crypto.createHash('sha256').update('index').digest('hex');
const data = fs.readFileSync('nightly-checkpoint-1/' + id + '.bin');
const key = Buffer.from(process.env.CHECKPOINT_KEY, 'hex');
const cipher = crypto.createDecipheriv('aes-256-gcm', key, data.subarray(0, 12));
cipher.setAAD(Buffer.from(fs.readFileSync(0, 'utf8') + '/index'));
cipher.setAuthTag(data.subarray(-16));
process.stdout.write(Buffer.concat([cipher.update(data.subarray(12, -16)), cipher.final()]));
"""
        result = subprocess.run(["node", "-e", read_index], input=json.dumps(identity, separators=(",", ":")),
                                cwd=self.root, env=env, check=True, stdout=subprocess.PIPE, text=True, timeout=10)
        self.receipt["index"] = json.loads(result.stdout)
        self.assertEqual(self.receipt["index"]["notary"], NOTARY)
        self.pin = self.save()

    def test_saved_index_from_checkpoint_writer(self):
        self.seal_fixture()
        self.expect("verified")

    def test_portable_fixture(self):
        destination = self.root / "example"
        export = [sys.executable, "-IB", str(Path(__file__).resolve()), "--export-nightly-fixture", str(destination)]
        proc = subprocess.run(export, capture_output=True, text=True, timeout=20, check=True)
        example = json.loads(proc.stdout)
        self.assertEqual({f.name for f in destination.iterdir()},
                         {"receipt.json", "manifest.json", "cmux-tui.version", self.dmg.name})
        cmd = self.command(destination, pinned=False) + ["--receipt-sha256", example["receipt_sha256"]]
        self.assertIs(example["synthetic"], True)
        self.assertEqual(example["argv"], cmd)
        unpinned = subprocess.run(cmd[:-2], capture_output=True, text=True, timeout=10)
        self.assertEqual(unpinned.returncode, 2)
        self.assertEqual(json.loads(unpinned.stdout)["status"], "unavailable")
        self.assertEqual(json.loads(subprocess.check_output(cmd, timeout=10))["status"], "verified")
        # Keep the DMG unchanged. A different submission cannot complete recovery.
        path = destination / "manifest.json"
        manifest = json.loads(path.read_text())
        manifest["notarization_submission_id"] = "11111111-1234-5678-90ab-cdef12345678"
        path.write_text(json.dumps(manifest))
        conflict = subprocess.run(cmd, capture_output=True, text=True, timeout=10)
        self.assertEqual(conflict.returncode, 3)
        self.assertIn("manifest.notarization_submission_id", json.loads(conflict.stdout)["mismatched"])
        self.assertNotEqual(subprocess.run(export, capture_output=True, timeout=20).returncode, 0)
        self.assertEqual(json.loads(path.read_text()), manifest)

    def test_adopted_tui_needs_exact_publisher_and_tree(self):
        self.version.update(commit=COMMIT, adopted_from=PRODUCER, url=f"https://files.cmux.com/cmux-tui/{COMMIT}/manifest.json")
        self.receipt["tui_commit"] = COMMIT
        self.pin = self.save()
        self.expect("verified")
        self.version["key"] = "f" * 40
        self.save()
        self.expect("mismatched", "tui.key")

    def test_wrong_tui_manifest_even_for_matching_producer(self):
        self.version.update(commit=COMMIT, adopted_from=PRODUCER, url=f"https://files.cmux.com/cmux-tui/{COMMIT}/manifest.json")
        self.save()
        self.expect("mismatched", "tui.commit")

    def test_missing_handoff(self):
        del self.receipt["handoff"]
        self.pin = self.save()
        self.expect("missing", "handoff")

    def test_stale_installed_producer(self):
        self.version["version"] = f"cmux 1.0 ({COMMIT})"
        self.save()
        self.expect("mismatched", "tui.version")

    def test_conflicting_receipts(self):
        self.manifest["notarization_submission_id"] = "11111111-1234-5678-90ab-cdef12345678"
        self.save()
        self.expect("mismatched", "manifest.notarization_submission_id")
        self.manifest.update(notarization_submission_id=NOTARY, bundle_sha256="0" * 64)
        self.save()
        self.expect("mismatched", "manifest.bundle_sha256")

    def test_wrong_slice_and_provenance_even_with_valid_receipt_pin(self):
        for section, key, wrong, reason in [
                ("receipt", "archs", ["x86_64"], "receipt.archs"),
                ("identity", "variant", "universal", "identity.variant"),
                ("index", "hashes", {"other.dmg": "0" * 64}, "index.bundle_name"),
                ("receipt", "app_input_digest", "0" * 64, "receipt.app_input_digest"),
                ("receipt", "tui_sha256", "0" * 64, "tui.sha256"),
                ("handoff", "run_id", "123", "handoff.run_id"),
                ("identity", "source", KEY, "identity.source"),
                ("identity", "team", "OTHER", "identity.team"),
                ("identity", "attempt", True, "identity.attempt"),
                ("identity", "prebuild", "0" * 64, "handoff.sha256"),
                ("handoff", "run_attempt", "2", "handoff.run_attempt"),
                ("handoff", "producer_job", "pr", "handoff.producer_job"),
                ("handoff", "cache_trust", "unknown", "handoff.provenance"),
                ("handoff", "ref", "refs/heads/other", "handoff.ref"),
                ("index", "notary", "pending", "index.notary")]:
            record = self.receipt if section == "receipt" else self.receipt[section]
            with self.subTest(key=key), patch.dict(record, {key: wrong}):
                self.pin = self.save()
                self.expect("mismatched", reason)

    def test_cannot_self_attest_or_replace_receipt(self):
        self.expect("unavailable", "trusted receipt pin", pinned=False)
        self.receipt["index"]["notary"] = "11111111-1234-5678-90ab-cdef12345678"
        self.save()
        self.expect("mismatched", "receipt.json")

    def test_missing_notary(self):
        del self.receipt["index"]["notary"]
        self.pin = self.save()
        self.expect("missing", "index.notary")

    def test_changed_or_missing_dmg(self):
        self.dmg.write_bytes(b"other DMG")
        self.expect("mismatched", "dmg.sha256")
        self.dmg.unlink()
        self.expect("missing", self.dmg.name)

    def test_conflicting_json_keys(self):
        path = self.root / "manifest.json"
        path.write_text('{"schema":2,' + path.read_text()[1:])
        self.expect("mismatched", "manifest.json")

    def test_unavailable_input(self):
        path = self.root / "cmux-tui.version"
        path.unlink()
        path.symlink_to(self.dmg)
        self.expect("unavailable", "cmux-tui.version")


def export_nightly_fixture(destination):
    # This entry point accepts no source files, keys or real run parameters.
    if destination.exists():
        raise SystemExit("Choose a new directory for the synthetic fixture.")
    fixture = NightlyArtifactEvidenceTests()
    try:
        fixture.setUp()
        fixture.seal_fixture()
        fixture.expect("verified")
        destination.mkdir(mode=0o700)
        for name in ("manifest.json", "receipt.json", "cmux-tui.version", fixture.dmg.name):
            with (destination / name).open("xb") as out:
                out.write((fixture.root / name).read_bytes())
        print(json.dumps(dict(synthetic=True, receipt_sha256=fixture.pin, argv=fixture.command(destination))))
    finally:
        fixture.doCleanups()


if __name__ == "__main__":
    if len(sys.argv) == 3 and sys.argv[1] == "--export-nightly-fixture":
        export_nightly_fixture(Path(sys.argv[2]))
    else:
        unittest.main()
