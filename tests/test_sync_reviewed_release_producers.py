#!/usr/bin/env python3
"""Deterministic tests for automated REVIEWED_PRODUCERS allowlist sync PR generation."""
from __future__ import annotations

import importlib.util
import json
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / ".github" / "scripts" / "sync_reviewed_release_producers.py"
WORKFLOW = ROOT / ".github" / "workflows" / "sync-reviewed-release-producers.yml"

SAMPLE_MAIN_PUBLISH_PY = """\"\"\"Finalize a private release from verified release.yml receipts on protected main.\"\"\"
from __future__ import annotations

REPO = "manaflow-ai/cmux"
REF = "refs/heads/main"
PRODUCER = ".github/workflows/release.yml"
BLOBS = {
    PRODUCER: "50cb2538fa3fab8a5e78e0d44a660cec37b7d3c4",
    "scripts/cmux-next/appcast-require-arm64.py": "b6bf0af078175b9f1e257ce20780935b4a4e7ebd",
    ".github/scripts/public_release_prepare.py": "a4d2604cd1c071804f9038ab1edb4bf49e106961",
}
TAG_ROUTE = {
    **BLOBS,
    PRODUCER: "c5108e79e7c02dc3ffaffd01ecab71d702f58d2e",
    ".github/scripts/public_release_tag.py": "6209948635e13392515c3290f1cf0aa26fe602ae",
}
PREPARE_ZERO_REST = "85a290841d6b6a6f84a2893905b17e6bf506f9a9"
PREPARE_ONLY_TAG_SELECTOR = "b46ef6dfb19b8a02e7b416dbdacfa903e1483036"
PREPARE_ONLY_PRODUCERS = (
    "c4062f711162cfee4e66c1071066a08e8903dc08",
)
REVIEWED_PRODUCERS = {
    BLOBS[PRODUCER]: BLOBS,
    TAG_ROUTE[PRODUCER]: TAG_ROUTE,
    **{
        workflow_sha: {
            **BLOBS,
            PRODUCER: workflow_sha,
            ".github/scripts/public_release_prepare.py": PREPARE_ZERO_REST,
            ".github/scripts/public_release_tag.py": PREPARE_ONLY_TAG_SELECTOR,
        }
        for workflow_sha in PREPARE_ONLY_PRODUCERS
    },
}
DMGS = {"universal": "cmux-macos.dmg"}
"""

EXISTING_BLOBS = {
    ".github/workflows/release.yml": "c4062f711162cfee4e66c1071066a08e8903dc08",
    "scripts/cmux-next/appcast-require-arm64.py": "b6bf0af078175b9f1e257ce20780935b4a4e7ebd",
    ".github/scripts/public_release_prepare.py": "85a290841d6b6a6f84a2893905b17e6bf506f9a9",
    ".github/scripts/public_release_tag.py": "b46ef6dfb19b8a02e7b416dbdacfa903e1483036",
}

NEW_BLOBS_1 = {
    ".github/workflows/release.yml": "1111111111111111111111111111111111111111",
    "scripts/cmux-next/appcast-require-arm64.py": "b6bf0af078175b9f1e257ce20780935b4a4e7ebd",
    ".github/scripts/public_release_prepare.py": "85a290841d6b6a6f84a2893905b17e6bf506f9a9",
    ".github/scripts/public_release_tag.py": "2222222222222222222222222222222222222222",
}

NEW_BLOBS_2 = {
    ".github/workflows/release.yml": "3333333333333333333333333333333333333333",
    "scripts/cmux-next/appcast-require-arm64.py": "b6bf0af078175b9f1e257ce20780935b4a4e7ebd",
    ".github/scripts/public_release_prepare.py": "4444444444444444444444444444444444444444",
    ".github/scripts/public_release_tag.py": "2222222222222222222222222222222222222222",
}


def _load_sync_module():
    spec = importlib.util.spec_from_file_location("sync_reviewed_release_producers", SCRIPT)
    assert spec and spec.loader, f"Missing sync script at {SCRIPT}"
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


def _verify_like_publish(source: str, blobs: dict[str, str]) -> bool:
    """Replicate scripts/public_release_publish.py producer() allowlist verification."""
    ns: dict[str, object] = {}
    exec(compile(source, "public_release_publish.py", "exec"), ns)
    reviewed = ns["REVIEWED_PRODUCERS"]
    default_blobs = ns["BLOBS"]
    producer_path = ns["PRODUCER"]
    expected = reviewed.get(blobs[producer_path], default_blobs)
    return all(blobs.get(path) == sha for path, sha in expected.items()) and set(expected) == set(blobs)


class TestSyncReviewedReleaseProducers(unittest.TestCase):
    def test_red_to_green_new_producer_tuple_is_rejected_before_and_accepted_after_sync(self):
        mod = _load_sync_module()
        # Before sync: new release.yml + public_release_tag.py blobs are unreviewed.
        self.assertFalse(mod.is_allowlisted(SAMPLE_MAIN_PUBLISH_PY, NEW_BLOBS_1))
        self.assertFalse(_verify_like_publish(SAMPLE_MAIN_PUBLISH_PY, NEW_BLOBS_1))

        # Sync updates scripts/public_release_publish.py cleanly.
        updated, changed = mod.sync_publish_source(
            SAMPLE_MAIN_PUBLISH_PY,
            NEW_BLOBS_1,
            source_sha="a" * 40,
            source_summary="ci(release): improve prepare notarization retry (#85500)",
        )
        self.assertTrue(changed)
        self.assertTrue(mod.is_allowlisted(updated, NEW_BLOBS_1))
        self.assertTrue(_verify_like_publish(updated, NEW_BLOBS_1))
        # Prior legacy reviewed producers remain intact.
        self.assertTrue(mod.is_allowlisted(updated, EXISTING_BLOBS))
        self.assertTrue(_verify_like_publish(updated, EXISTING_BLOBS))

        # Tampering any single blob in the 4-file tuple is still rejected.
        for path in mod.PRODUCER_FILES:
            tampered = dict(NEW_BLOBS_1)
            tampered[path] = "f" * 40
            self.assertFalse(
                _verify_like_publish(updated, tampered),
                f"tampering {path} must still be rejected",
            )

    def test_idempotent_for_legacy_and_synced_entries(self):
        mod = _load_sync_module()
        # Already in legacy PREPARE_ONLY_PRODUCERS -> no edit.
        same, changed = mod.sync_publish_source(
            SAMPLE_MAIN_PUBLISH_PY,
            EXISTING_BLOBS,
            source_sha="b" * 40,
        )
        self.assertFalse(changed)
        self.assertEqual(same, SAMPLE_MAIN_PUBLISH_PY)

        # Syncing once adds entry; syncing same tuple again is a no-op.
        first, changed1 = mod.sync_publish_source(
            SAMPLE_MAIN_PUBLISH_PY,
            NEW_BLOBS_1,
            source_sha="a" * 40,
            source_summary="first update",
        )
        self.assertTrue(changed1)
        second, changed2 = mod.sync_publish_source(
            first,
            NEW_BLOBS_1,
            source_sha="c" * 40,
            source_summary="second commit with same blobs",
        )
        self.assertFalse(changed2)
        self.assertEqual(second, first)

    def test_sequential_updates_preserve_all_prior_synced_producers(self):
        mod = _load_sync_module()
        after_1, changed_1 = mod.sync_publish_source(
            SAMPLE_MAIN_PUBLISH_PY, NEW_BLOBS_1, source_sha="a" * 40, source_summary="first"
        )
        self.assertTrue(changed_1)
        after_2, changed_2 = mod.sync_publish_source(
            after_1, NEW_BLOBS_2, source_sha="b" * 40, source_summary="second"
        )
        self.assertTrue(changed_2)
        for blobs in (EXISTING_BLOBS, NEW_BLOBS_1, NEW_BLOBS_2):
            self.assertTrue(mod.is_allowlisted(after_2, blobs))
            self.assertTrue(_verify_like_publish(after_2, blobs))

    def test_validation_rejects_missing_or_malformed_blob_shas(self):
        mod = _load_sync_module()
        bad = dict(NEW_BLOBS_1)
        bad[".github/workflows/release.yml"] = "not-a-sha"
        with self.assertRaises(ValueError):
            mod.sync_publish_source(SAMPLE_MAIN_PUBLISH_PY, bad, source_sha="a" * 40)
        missing = dict(NEW_BLOBS_1)
        missing.pop(".github/scripts/public_release_tag.py")
        with self.assertRaises(ValueError):
            mod.sync_publish_source(SAMPLE_MAIN_PUBLISH_PY, missing, source_sha="a" * 40)

    def test_read_producer_blobs_and_cli_apply_on_real_git_repo(self):
        mod = _load_sync_module()
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            src_repo = root / "src"
            src_repo.mkdir()
            env = {
                **os.environ,
                "GIT_AUTHOR_NAME": "test",
                "GIT_AUTHOR_EMAIL": "test@example.com",
                "GIT_COMMITTER_NAME": "test",
                "GIT_COMMITTER_EMAIL": "test@example.com",
                "GIT_CONFIG_GLOBAL": os.devnull,
                "GIT_CONFIG_NOSYSTEM": "1",
            }
            subprocess.run(["git", "init", "-q", "-b", "feat-cmux-next"], cwd=src_repo, env=env, check=True)
            for idx, rel in enumerate(mod.PRODUCER_FILES):
                p = src_repo / rel
                p.parent.mkdir(parents=True, exist_ok=True)
                p.write_text(f"# file {idx}: {rel}\n", encoding="utf-8")
            subprocess.run(["git", "add", "-A"], cwd=src_repo, env=env, check=True)
            subprocess.run(["git", "commit", "-q", "-m", "ci(release): update producer"], cwd=src_repo, env=env, check=True)
            head_sha = subprocess.run(
                ["git", "rev-parse", "HEAD"], cwd=src_repo, env=env, check=True, capture_output=True, text=True
            ).stdout.strip()

            blobs = mod.read_producer_blobs(src_repo, head_sha)
            self.assertEqual(set(blobs), set(mod.PRODUCER_FILES))
            for rel, sha in blobs.items():
                expected = subprocess.run(
                    ["git", "hash-object", str(src_repo / rel)],
                    cwd=src_repo, env=env, check=True, capture_output=True, text=True,
                ).stdout.strip()
                self.assertEqual(sha, expected)

            pub_file = root / "public_release_publish.py"
            pub_file.write_text(SAMPLE_MAIN_PUBLISH_PY, encoding="utf-8")
            meta_file = root / "meta.json"

            # --check fails before sync (exit 1)
            rc_check_before = mod.main([
                "--source-repo", str(src_repo),
                "--source-ref", head_sha,
                "--publish-file", str(pub_file),
                "--check",
            ])
            self.assertEqual(rc_check_before, 1)

            # --apply updates file and writes PR metadata
            rc_apply = mod.main([
                "--source-repo", str(src_repo),
                "--source-ref", head_sha,
                "--publish-file", str(pub_file),
                "--apply",
                "--write-pr-meta", str(meta_file),
            ])
            self.assertEqual(rc_apply, 0)
            meta = json.loads(meta_file.read_text(encoding="utf-8"))
            self.assertTrue(meta["changed"])
            self.assertIn(head_sha[:12], meta["title"])
            self.assertIn(f"https://github.com/manaflow-ai/cmux/commit/{head_sha}", meta["body"])
            for rel, sha in blobs.items():
                self.assertIn(sha, meta["body"])
                self.assertIn(rel, meta["body"])

            # --check succeeds after sync (exit 0)
            rc_check_after = mod.main([
                "--source-repo", str(src_repo),
                "--source-ref", head_sha,
                "--publish-file", str(pub_file),
                "--check",
            ])
            self.assertEqual(rc_check_after, 0)

    def test_workflow_enforces_least_privilege_and_pr_only_main_sync(self):
        mod = _load_sync_module()
        self.assertTrue(WORKFLOW.is_file(), f"Missing workflow {WORKFLOW}")
        text = WORKFLOW.read_text(encoding="utf-8")
        doc = yaml.safe_load(text)
        self.assertEqual(doc.get("permissions"), {}, "top-level permissions must be empty")
        triggers = doc.get("on") or doc.get(True)
        push = triggers["push"]
        self.assertEqual(push["branches"], ["feat-cmux-next"])
        self.assertEqual(set(push["paths"]), set(mod.PRODUCER_FILES))
        self.assertIn("workflow_dispatch", triggers)
        jobs = doc["jobs"]
        self.assertEqual(len(jobs), 1)
        job = next(iter(jobs.values()))
        self.assertNotIn("environment", job, "sync PR workflow must never access release environment secrets")
        self.assertEqual(job.get("permissions"), {"contents": "write", "pull-requests": "write"})
        self.assertIn("chore/sync-reviewed-release-producers", text)
        self.assertIn("--base main", text)


if __name__ == "__main__":
    unittest.main()
