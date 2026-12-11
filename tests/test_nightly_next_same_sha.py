#!/usr/bin/env python3
"""Exercise the same-source appcast gate through the resolver and the signer."""
from __future__ import annotations

import os
from pathlib import Path
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[1]
STEPS = ROOT / "scripts/ci/nightly-steps"
SOURCE_SHA = "a" * 40
TIP_SHA = "b" * 40
ARM64 = "appcast-arm64.xml"
INTEL = "appcast-x86_64.xml"


def item(build, sha):
    return (f"<item><sparkle:version>{build}</sparkle:version>"
            f"<cmux:sourceCommit>{sha}</cmux:sourceCommit></item>")


class PublishedSourceTest(unittest.TestCase):
    def setUp(self):
        scratch = tempfile.TemporaryDirectory()
        self.addCleanup(scratch.cleanup)
        self.dir = Path(scratch.name)
        gh = self.dir / "gh"
        gh.write_text(f"#!/bin/sh\ncase $2 in */heads/nightly-next) echo {TIP_SHA} ;; esac\n")
        gh.chmod(0o755)
        self.env = {
            **os.environ,
            "PATH": f"{self.dir}:{os.environ['PATH']}",
            "GITHUB_ENV": str(self.dir / "env"),
            "GITHUB_OUTPUT": str(self.dir / "out"),
            "GITHUB_STEP_SUMMARY": str(self.dir / "summary"),
            "TIP_SHA": TIP_SHA,
            "SOURCE_COMMIT": SOURCE_SHA,
            "PUBLISHED_SHA": "",
            "SHOULD_PUBLISH": "true",
            "FORCE_BUILD": "false",
            "NIGHTLY_NEXT_FEED_BASE": str(self.dir),
            "NIGHTLY_FEEDS": ARM64,
            "REPOSITORY": "example/project",
            "GITHUB_RUN_ID": "1",
            "GITHUB_REPOSITORY": "example/project",
        }

    def write_feed(self, name, *items):
        (self.dir / name).write_text(f"<rss><channel>{''.join(items)}</channel></rss>")

    def step(self, script, **flags):
        output = Path(self.env["GITHUB_OUTPUT"])
        output.write_text("")
        Path(self.env["GITHUB_ENV"]).write_text("")
        subprocess.run(["bash", str(STEPS / script)], env={**self.env, **flags},
                       check=True, capture_output=True, text=True, timeout=10)
        return output.read_text()

    def resolve(self, **flags):
        return self.step("resolve-choose-build-commit.sh", **flags)

    def test_resolver_compares_actual_build_source(self):
        self.write_feed(ARM64, item(2, TIP_SHA))
        self.assertIn("already_published=false", self.resolve())
        self.write_feed(ARM64, item(2, SOURCE_SHA))
        self.assertIn("already_published=true", self.resolve())

    def test_only_the_newest_item_proves_publication(self):
        self.write_feed(ARM64, item(2, SOURCE_SHA), item(3, TIP_SHA))
        self.assertIn("already_published=false", self.resolve())
        self.write_feed(ARM64, item(2, SOURCE_SHA), item(3, ""))
        self.assertIn("already_published=false", self.resolve())

    def test_all_required_feeds_must_match(self):
        self.write_feed(ARM64, item(2, SOURCE_SHA))
        variants = f"{ARM64} {INTEL}"
        self.assertIn("already_published=false", self.resolve(NIGHTLY_FEEDS=variants))
        self.write_feed(INTEL, item(2, TIP_SHA))
        self.assertIn("already_published=false", self.resolve(NIGHTLY_FEEDS=variants))
        self.write_feed(INTEL, item(2, SOURCE_SHA))
        self.assertIn("already_published=true", self.resolve(NIGHTLY_FEEDS=variants))

    def test_invalid_feed_continues_and_matching_feed_preserves_manual_paths(self):
        (self.dir / ARM64).write_text("<rss>")
        self.assertIn("already_published=false", self.resolve())
        self.write_feed(ARM64, item(2, SOURCE_SHA))
        for flags in ({"FORCE_BUILD": "true"}, {"NIGHTLY_FEEDS": ""}, {"SHOULD_PUBLISH": "false"}):
            with self.subTest(flags=flags):
                self.assertIn("already_published=false", self.resolve(**flags))

    def fake_compare(self, status, ahead_by=0, behind_by=3):
        gh = self.dir / "gh"
        body = f'{{"status": "{status}", "ahead_by": {ahead_by}, "behind_by": {behind_by}}}'
        gh.write_text("#!/bin/sh\n"
                      f"case $2 in */heads/nightly-next) echo {TIP_SHA} ;;\n"
                      f"  */compare/{TIP_SHA}...{SOURCE_SHA}*) echo '{body}' ;;\n"
                      "  *) exit 1 ;; esac\n")
        gh.chmod(0o755)

    def test_ancestor_of_the_published_source_builds_nothing(self):
        # Newest wins: a commit behind the published one could only replace it with older code: it builds nothing.
        self.write_feed(ARM64, item(2, TIP_SHA))
        self.fake_compare("behind")
        self.assertIn("already_published=false", self.resolve())  # no token: no proof
        self.assertIn("already_published=true", self.resolve(GH_TOKEN="t"))
        for status, ahead in (("diverged", 2), ("ahead", 2), ("identical", 0)):
            with self.subTest(status=status):
                self.fake_compare(status, ahead_by=ahead)
                self.assertIn("already_published=false", self.resolve(GH_TOKEN="t"))
        self.fake_compare("behind")
        self.assertIn("already_published=false", self.resolve(GH_TOKEN="t", FORCE_BUILD="true"))

    def test_ancestor_flag_names_its_reason(self):
        script = ROOT / "scripts/ci/nightly_next_same_sha.py"
        env = {**self.env, "GH_TOKEN": "t", "GITHUB_REPOSITORY": "example/project"}
        self.fake_compare("behind")
        self.write_feed(ARM64, item(2, TIP_SHA))
        run = lambda *a: subprocess.run(["python3", str(script), *a], env=env, capture_output=True, text=True, timeout=20)
        self.assertEqual(run(SOURCE_SHA).returncode, 1)  # without the flag only the exact source counts
        self.assertEqual(run("--or-ancestor", SOURCE_SHA).stdout.strip(), "ancestor")
        self.write_feed(ARM64, item(2, SOURCE_SHA))
        self.assertEqual(run("--or-ancestor", SOURCE_SHA).stdout.strip(), "published")

    def test_late_publication_skips_signing_for_only_the_resolved_source(self):
        flags = {"IN_SLOT": "1", "BUILD_SHA": SOURCE_SHA}
        self.write_feed(ARM64, item(2, TIP_SHA))
        self.assertIn("superseded=false", self.step("resolve-leave-build-slot.sh", **flags))
        self.write_feed(ARM64, item(2, SOURCE_SHA))
        self.assertIn("superseded=true", self.step("resolve-leave-build-slot.sh", **flags))
        self.assertIn("LEFT_SLOT=1", Path(self.env["GITHUB_ENV"]).read_text())
        self.assertIn("superseded=false", self.step("resolve-leave-build-slot.sh", IN_SLOT="1", BUILD_SHA=""))

    def test_slot_leaves_a_source_the_feed_already_passed(self):
        # The feed write refuses a source older than the live one, so the signer slot leaves before building it.
        flags = {"IN_SLOT": "1", "BUILD_SHA": SOURCE_SHA, "GH_TOKEN": "t"}
        self.write_feed(ARM64, item(2, TIP_SHA))
        self.fake_compare("behind")
        self.assertIn("superseded=true", self.step("resolve-leave-build-slot.sh", **flags))
        self.assertIn("LEFT_SLOT=1", Path(self.env["GITHUB_ENV"]).read_text())
        for status, ahead in (("diverged", 2), ("ahead", 2)):
            with self.subTest(status=status):
                self.fake_compare(status, ahead_by=ahead)
                self.assertNotIn("superseded=true", self.step("resolve-leave-build-slot.sh", **flags))

    def test_full_local_history_avoids_github_but_a_miss_uses_the_existing_compare(self):
        mirror_root = self.dir / "mirrors"
        mirror = mirror_root / "cmux.git"
        mirror_root.mkdir()
        work = self.dir / "repo"
        subprocess.run(["git", "init", "-q", str(work)], check=True)
        def git(*args):
            return subprocess.check_output(["git", "-C", str(work), *args], text=True).strip()
        def commit(message):
            git("-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid",
                "commit", "-q", "--allow-empty", "-m", message)
            return git("rev-parse", "HEAD")
        old, new = commit("old"), commit("new")
        subprocess.run(["git", "clone", "-q", "--bare", str(work), str(mirror)], check=True)
        self.write_feed(ARM64, item(3, new))
        marker = self.dir / "github-called"
        gh = self.dir / "gh"
        gh.write_text('#!/bin/sh\n: > "$CALL_MARKER"\nprintf \'%s\\n\' \'{"status":"behind","ahead_by":0,"behind_by":2}\'\n')
        script = ROOT / "scripts/ci/nightly_next_same_sha.py"
        env = {**self.env, "GITHUB_REPOSITORY": "manaflow-ai/cmux", "GH_TOKEN": "fixture",
               "GLAEDA_GIT_MIRROR_DIR": str(mirror_root), "CALL_MARKER": str(marker)}
        def check(sha):
            return subprocess.run(["python3", str(script), "--or-ancestor", sha], env=env,
                                  capture_output=True, text=True, timeout=8)
        result = check(old)
        self.assertEqual(result.stdout.strip(), "ancestor", result.stderr)
        self.assertFalse(marker.exists(), "complete mirror still called GitHub")
        result = check("f" * 40)
        self.assertEqual(result.stdout.strip(), "ancestor", result.stderr)
        self.assertTrue(marker.exists(), "missing local objects must keep the GitHub fallback")


if __name__ == "__main__":
    unittest.main()
