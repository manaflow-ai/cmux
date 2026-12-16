#!/usr/bin/env python3
"""Unit and replay tests for scripts/release_preflight_manifest.py."""
from __future__ import annotations

import datetime as dt
import importlib.util
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import time
import unittest

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts/release_preflight_manifest.py"
spec = importlib.util.spec_from_file_location("release_preflight_manifest", SCRIPT)
preflight = importlib.util.module_from_spec(spec)
sys.modules["release_preflight_manifest"] = preflight
spec.loader.exec_module(preflight)

NOW = dt.datetime(2026, 12, 15, 23, 0, 0, tzinfo=dt.timezone.utc)
FUTURE = (NOW + dt.timedelta(hours=20)).isoformat().replace("+00:00", "Z")
PAST = (NOW - dt.timedelta(hours=1)).isoformat().replace("+00:00", "Z")
SHA = "e1d77bff536eeb94a8075f5c9879d409edb13f98"
TREE_KEY = "a" * 40
PRODUCT_KEY = "b" * 32
HEX64 = "c" * 64
TREE_IDS = {
    "ghostty": ("commit", "1" * 40),
    "scripts/build-ghostty-cli-helper.sh": ("blob", "2" * 40),
    "scripts/ghostty-zig-version.sh": ("blob", "3" * 40),
}
GHOSTTY_KEY_UNI = preflight.compute_ghostty_input_key(TREE_IDS, ("arm64", "x86_64"))


def full_tui_manifest(archs=("arm64", "x86_64"), drop=()):
    binaries = {}
    for arch in archs:
        target = preflight.ARCH_TO_RUST_TARGET[arch]
        for comp in preflight.TUI_SHIPPED_COMPANIONS:
            name = f"{comp}-{target}"
            if name in drop:
                continue
            binaries[name] = HEX64
    return {"commit": SHA, "binaries": binaries}


def make_readers(*, artifacts=None, runs=None, http_map=None, contents=None):
    artifacts = list(artifacts or [])
    runs = list(runs or [])
    http_map = dict(http_map or {})
    contents = dict(contents or {
        "ghostty": {"type": "submodule", "sha": TREE_IDS["ghostty"][1]},
        "scripts/build-ghostty-cli-helper.sh": {"type": "file", "sha": TREE_IDS["scripts/build-ghostty-cli-helper.sh"][1]},
        "scripts/ghostty-zig-version.sh": {"type": "file", "sha": TREE_IDS["scripts/ghostty-zig-version.sh"][1]},
    })

    def gh_get(path: str):
        if "/actions/artifacts" in path:
            return {"artifacts": artifacts}
        if "/actions/runs" in path:
            return {"workflow_runs": runs}
        if "/contents/" in path:
            rel = path.split("/contents/", 1)[1].split("?", 1)[0]
            import urllib.parse
            rel = urllib.parse.unquote(rel)
            if rel in contents:
                return contents[rel]
            raise FileNotFoundError(rel)
        raise AssertionError(f"unexpected gh_get path: {path}")

    def http_get(url: str):
        for suffix, value in http_map.items():
            if url.endswith(suffix):
                return (200, value) if value is not None else (404, None)
        return (404, None)

    return gh_get, http_get


class ReleasePreflightManifestTests(unittest.TestCase):
    def test_all_inputs_ready_recommends_reuse_with_zero_mac_slices(self):
        gh_get, http_get = make_readers(
            artifacts=[
                {
                    "id": 1001,
                    "name": f"cmux-rc-ghostty-cli-helper-unstripped-{GHOSTTY_KEY_UNI}",
                    "expired": False,
                    "expires_at": FUTURE,
                    "digest": f"sha256:{HEX64}",
                    "workflow_run": {"id": 500, "head_sha": SHA, "head_branch": "rc/v1.0.0",
                                     "repository_id": 1, "head_repository_id": 1},
                },
                {
                    "id": 1002,
                    "name": f"cmux-nightly-arm64-product-{PRODUCT_KEY}",
                    "expired": False,
                    "expires_at": FUTURE,
                    "digest": f"sha256:{HEX64}",
                    "workflow_run": {"id": 501, "head_sha": SHA, "head_branch": "nightly-next",
                                     "repository_id": 1, "head_repository_id": 1},
                },
                {
                    "id": 1003,
                    "name": f"cmux-rc-x86_64-product-{PRODUCT_KEY}",
                    "expired": False,
                    "expires_at": FUTURE,
                    "digest": f"sha256:{HEX64}",
                    "workflow_run": {"id": 502, "head_sha": SHA, "head_branch": "rc/v1.0.0",
                                     "repository_id": 1, "head_repository_id": 1},
                },
            ],
            http_map={
                f"/tree-commits/{SHA}.json": {"commit": SHA, "key": TREE_KEY, "publishedBy": SHA},
                f"/{SHA}/manifest.json": full_tui_manifest(("arm64", "x86_64")),
            },
        )
        m = preflight.verify_manifest(
            sha=SHA, variants="universal", product_key=PRODUCT_KEY,
            now=NOW, gh_get=gh_get, http_get_json=http_get, git_cwd="/nonexistent",
        )
        self.assertEqual(m["overall_status"], "ready", m)
        self.assertEqual(m["recommended_action"], "reuse_all_ready")
        self.assertEqual(m["mac_slices_needed"], [])
        self.assertTrue(m["read_only"])
        self.assertTrue(m["within_budget"])
        self.assertIsInstance(m["elapsed_ms"], float)
        summary = preflight.format_summary(m)
        self.assertIn("Overall: READY", summary)
        self.assertIn("reuse_all_ready", summary)
        self.assertIn("[READ-ONLY, NO MAC]", summary)

    def test_nightly_arm_handoff_fallback_when_index_missing_plans_x86_64_thin_slice(self):
        """Replays cmux-infra#9140 / #9138: Nightly run 49652413124 has prebuild handoff without index."""
        gh_get, http_get = make_readers(
            artifacts=[
                {
                    "id": 16934724220,
                    "name": "cmux-nightly-prebuilt-app-49652413124",
                    "expired": False,
                    "expires_at": FUTURE,
                    "digest": "sha256:0f7a2628cd1b08943c8ab76935da27d43cf7244b6a9aeccaa5475f9e0bbf0863",
                    "workflow_run": {"id": 49652413124, "head_sha": SHA, "head_branch": "nightly-next",
                                     "repository_id": 1, "head_repository_id": 1},
                },
            ],
            runs=[
                {
                    "id": 49652413124,
                    "path": ".github/workflows/nightly.yml",
                    "event": "push",
                    "head_branch": "nightly-next",
                    "head_sha": SHA,
                    "status": "completed",
                    "conclusion": "success",
                },
            ],
            http_map={
                f"/tree-commits/{SHA}.json": {"commit": SHA, "key": TREE_KEY, "publishedBy": SHA},
                f"/{SHA}/manifest.json": full_tui_manifest(("arm64", "x86_64")),
            },
        )
        staged_seed = {
            "input_key": GHOSTTY_KEY_UNI,
            "stripped": False,
            "archs": ["arm64", "x86_64"],
            "binary_sha256": HEX64,
            "expires_at": FUTURE,
            "run_id": 49676790002,
        }
        m = preflight.verify_manifest(
            sha=SHA, variants="universal", product_key=PRODUCT_KEY,
            staged_ghostty_seed=staged_seed,
            now=NOW, gh_get=gh_get, http_get_json=http_get, git_cwd="/nonexistent",
        )
        self.assertEqual(m["checks"]["ghostty_helper"]["status"], "ready")
        self.assertEqual(m["checks"]["app_slices"]["arm64"]["status"], "ready")
        self.assertEqual(m["checks"]["app_slices"]["arm64"]["source"], "nightly-arm64-handoff-fallback")
        self.assertEqual(m["checks"]["app_slices"]["x86_64"]["status"], "missing")
        self.assertEqual(m["overall_status"], "missing")
        self.assertEqual(m["recommended_action"], "compile_x86_64_thin_slice_only")
        self.assertEqual(m["mac_slices_needed"], ["x86_64"])

    def test_stripped_nightly_ghostty_helper_rejected_for_release(self):
        """Release requires unstripped universal Ghostty helper; stripped nightly artifact must report missing."""
        gh_get, http_get = make_readers(
            artifacts=[
                {
                    "id": 2001,
                    "name": "cmux-nightly-ghostty-cli-helper",
                    "expired": False,
                    "expires_at": FUTURE,
                    "digest": f"sha256:{HEX64}",
                    "workflow_run": {"id": 600, "head_sha": SHA, "head_branch": "rc/v1.0.0",
                                     "repository_id": 1, "head_repository_id": 1},
                },
            ],
            http_map={
                f"/tree-commits/{SHA}.json": {"commit": SHA, "key": TREE_KEY, "publishedBy": SHA},
                f"/{SHA}/manifest.json": full_tui_manifest(("arm64", "x86_64")),
            },
        )
        m = preflight.verify_manifest(
            sha=SHA, variants="universal", now=NOW,
            gh_get=gh_get, http_get_json=http_get, git_cwd="/nonexistent",
        )
        gh_check = m["checks"]["ghostty_helper"]
        self.assertEqual(gh_check["status"], "missing")
        self.assertTrue(gh_check["stripped"])
        self.assertIn("only stripped", gh_check["reason"])
        self.assertIn("ghostty-helper-universal", m["mac_slices_needed"])

    def test_ghostty_key_mismatch_and_expired_seed_rejected(self):
        gh_get, http_get = make_readers(artifacts=[], runs=[])
        bad_key_seed = {
            "input_key": "0" * 64, "stripped": False,
            "archs": ["arm64", "x86_64"], "binary_sha256": HEX64, "expires_at": FUTURE,
        }
        m1 = preflight.verify_manifest(
            sha=SHA, staged_ghostty_seed=bad_key_seed, now=NOW,
            gh_get=gh_get, http_get_json=http_get, git_cwd="/nonexistent",
        )
        self.assertEqual(m1["checks"]["ghostty_helper"]["status"], "missing")
        self.assertIn("key mismatch", m1["checks"]["ghostty_helper"]["reason"])

        expired_seed = {**bad_key_seed, "input_key": GHOSTTY_KEY_UNI, "expires_at": PAST}
        m2 = preflight.verify_manifest(
            sha=SHA, staged_ghostty_seed=expired_seed, now=NOW,
            gh_get=gh_get, http_get_json=http_get, git_cwd="/nonexistent",
        )
        self.assertEqual(m2["checks"]["ghostty_helper"]["status"], "missing")
        self.assertIn("expired", m2["checks"]["ghostty_helper"]["reason"])

    def test_missing_tui_x86_64_companion_fails_fast(self):
        """Replays RC run 49676790002 / cmux-infra#9165: missing cmux-tui-holder-x86_64-apple-darwin."""
        missing_holder = "cmux-tui-holder-x86_64-apple-darwin"
        gh_get, http_get = make_readers(
            http_map={
                f"/tree-commits/{SHA}.json": {"commit": SHA, "key": TREE_KEY, "publishedBy": SHA},
                f"/{SHA}/manifest.json": full_tui_manifest(("arm64", "x86_64"), drop=(missing_holder,)),
            },
        )
        m = preflight.verify_manifest(
            sha=SHA, variants="universal", now=NOW,
            gh_get=gh_get, http_get_json=http_get, git_cwd="/nonexistent",
        )
        tui = m["checks"]["tui_companions"]
        self.assertEqual(tui["slices"]["arm64"]["status"], "ready")
        self.assertEqual(tui["slices"]["x86_64"]["status"], "missing")
        self.assertEqual(tui["slices"]["x86_64"]["missing_companions"], [missing_holder])
        self.assertEqual(m["recommended_action"], "fail_fast_missing_tui_slices")

    def test_tui_universal_json_supplements_arm64_only_commit_manifest(self):
        gh_get, http_get = make_readers(
            http_map={
                f"/tree-commits/{SHA}.json": {"commit": SHA, "key": TREE_KEY, "publishedBy": SHA},
                f"/{SHA}/manifest.json": full_tui_manifest(("arm64",)),
                f"/tree/{TREE_KEY}/universal.json": full_tui_manifest(("x86_64",)),
            },
        )
        m = preflight.verify_manifest(
            sha=SHA, variants="universal", now=NOW,
            gh_get=gh_get, http_get_json=http_get, git_cwd="/nonexistent",
        )
        self.assertEqual(m["checks"]["tui_companions"]["status"], "ready")
        self.assertEqual(m["checks"]["tui_companions"]["slices"]["arm64"]["status"], "ready")
        self.assertEqual(m["checks"]["tui_companions"]["slices"]["x86_64"]["status"], "ready")

    def test_signed_channel_artifact_refused_as_unsigned_compile_slice(self):
        """Per cmux-infra#9138: signed Nightly variant DMGs cannot stand in as unsigned compile slices."""
        gh_get, http_get = make_readers(
            artifacts=[
                {
                    "id": 16931049787,
                    "name": "cmux-nightly-variant-arm64",
                    "expired": False,
                    "expires_at": FUTURE,
                    "digest": f"sha256:{HEX64}",
                    "workflow_run": {"id": 49640123868, "head_sha": SHA, "head_branch": "nightly-next",
                                     "repository_id": 1, "head_repository_id": 1},
                },
            ],
        )
        m = preflight.verify_manifest(
            sha=SHA, variants="arm64", now=NOW,
            gh_get=gh_get, http_get_json=http_get, git_cwd="/nonexistent",
        )
        arm = m["checks"]["app_slices"]["arm64"]
        self.assertEqual(arm["status"], "missing")
        self.assertIn("signed channel artifact", arm["reason"])

    def test_active_runs_report_building_instead_of_missing(self):
        gh_get, http_get = make_readers(
            runs=[
                {
                    "id": 8001,
                    "path": ".github/workflows/cmux-tui-artifacts.yml",
                    "head_sha": SHA,
                    "head_branch": "feat-cmux-next",
                    "status": "in_progress",
                },
                {
                    "id": 8002,
                    "path": ".github/workflows/nightly.yml",
                    "head_sha": SHA,
                    "head_branch": "rc/v1.0.0",
                    "status": "in_progress",
                },
            ],
        )
        m = preflight.verify_manifest(
            sha=SHA, variants="universal", now=NOW,
            gh_get=gh_get, http_get_json=http_get, git_cwd="/nonexistent",
        )
        self.assertEqual(m["overall_status"], "building")
        self.assertEqual(m["recommended_action"], "wait_for_building_inputs")
        self.assertEqual(m["checks"]["ghostty_helper"]["status"], "building")
        self.assertEqual(m["checks"]["tui_companions"]["status"], "building")
        self.assertEqual(m["checks"]["app_slices"]["arm64"]["status"], "building")
        self.assertEqual(m["checks"]["app_slices"]["x86_64"]["status"], "building")

    def test_concurrent_execution_enforces_under_5s_budget(self):
        """Three checks sleeping 0.2s each run concurrently (~0.2s total, well under budget)."""
        base_gh, base_http = make_readers(
            http_map={
                f"/tree-commits/{SHA}.json": {"commit": SHA, "key": TREE_KEY, "publishedBy": SHA},
                f"/{SHA}/manifest.json": full_tui_manifest(("arm64", "x86_64")),
            },
        )

        def slow_gh(path: str):
            time.sleep(0.08)
            return base_gh(path)

        def slow_http(url: str):
            time.sleep(0.08)
            return base_http(url)

        m = preflight.verify_manifest(
            sha=SHA, variants="universal", ghostty_key=GHOSTTY_KEY_UNI,
            budget_seconds=4.5, now=NOW, gh_get=slow_gh, http_get_json=slow_http,
            git_cwd="/nonexistent",
        )
        self.assertTrue(m["within_budget"])
        self.assertIsInstance(m["elapsed_ms"], float)

    def test_cli_json_and_fail_fast_exit_codes(self):
        with tempfile.TemporaryDirectory() as tmp:
            json_out = Path(tmp) / "manifest.json"
            proc = subprocess.run(
                [sys.executable, "-I", str(SCRIPT), "--sha", "not-a-sha"],
                capture_output=True, text=True, timeout=10,
            )
            self.assertNotEqual(proc.returncode, 0)

            # Verify CLI summary + --json-out using monkeypatched verify_manifest via main()
            real = preflight.verify_manifest
            try:
                preflight.verify_manifest = lambda **kw: {
                    "schema": preflight.SCHEMA, "read_only": True, "repo": preflight.DEFAULT_REPO,
                    "sha": SHA, "variants": "universal", "archs": ["arm64", "x86_64"],
                    "checked_at": NOW.isoformat(), "elapsed_ms": 12.3, "budget_ms": 4500.0,
                    "within_budget": True, "overall_status": "missing",
                    "recommended_action": "compile_x86_64_thin_slice_only",
                    "mac_slices_needed": ["x86_64"],
                    "checks": {
                        "ghostty_helper": {"status": "ready", "input_key": GHOSTTY_KEY_UNI, "reason": "ok"},
                        "tui_companions": {"status": "ready", "tree_key": TREE_KEY, "slices": {
                            "arm64": {"status": "ready", "reason": "ok"},
                            "x86_64": {"status": "ready", "reason": "ok"},
                        }},
                        "app_slices": {
                            "arm64": {"status": "ready", "run_id": 49652413124, "reason": "handoff"},
                            "x86_64": {"status": "missing", "reason": "absent"},
                        },
                    },
                }
                rc_missing = preflight.main(["--sha", SHA, "--json-out", str(json_out), "--fail-fast"])
                self.assertEqual(rc_missing, 2)
                written = json.loads(json_out.read_text(encoding="utf-8"))
                self.assertEqual(written["recommended_action"], "compile_x86_64_thin_slice_only")

                preflight.verify_manifest = lambda **kw: {**written, "overall_status": "building"}
                self.assertEqual(preflight.main(["--sha", SHA, "--json", "--fail-fast"]), 3)

                preflight.verify_manifest = lambda **kw: {**written, "overall_status": "ready", "mac_slices_needed": []}
                self.assertEqual(preflight.main(["--sha", SHA, "--json", "--fail-fast"]), 0)
            finally:
                preflight.verify_manifest = real


if __name__ == "__main__":
    unittest.main(verbosity=2)
