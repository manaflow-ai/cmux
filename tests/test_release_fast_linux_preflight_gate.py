#!/usr/bin/env python3
"""Offline deterministic tests for scripts/cmux-next/release_tui_slice_preflight.py and release.yml gating."""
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

from functools import lru_cache

import yaml

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts/cmux-next"))

import release_tui_slice_preflight as preflight  # noqa: E402

_YAML_SAFE_LOADER = getattr(yaml, "CSafeLoader", yaml.SafeLoader)
RELEASE_WORKFLOW = ROOT / ".github/workflows/release.yml"


@lru_cache(maxsize=1)
def _release_workflow_doc() -> dict:
    return yaml.load(RELEASE_WORKFLOW.read_text(encoding="utf-8"), Loader=_YAML_SAFE_LOADER)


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
        doc = _release_workflow_doc()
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
        doc = _release_workflow_doc()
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
            self.assertEqual(
                run_script.strip(),
                "python3 -IB .github/scripts/public_release_helpers.py stage-helpers",
            )

        helper_src = (ROOT / ".github/scripts/public_release_helpers.py").read_text(encoding="utf-8")
        self.assertIn('"--release-tree-key"', helper_src)
        self.assertIn('"manifest-universal.json"', helper_src)
        self.assertIn('TUI_MANIFEST_BASE_URL = "https://files.cmux.com/cmux-tui"', helper_src)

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
            (root / ".github" / "scripts").mkdir(parents=True)
            (root / ".github" / "scripts" / "public_release_helpers.py").write_text(
                helper_src, encoding="utf-8"
            )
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


if __name__ == "__main__":
    unittest.main()
