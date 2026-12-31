#!/usr/bin/env python3
"""The cmux-next media tour reuses a tagged app built for the same commit.

A tour builds the merge base's app (about 6 min) even when another tour on
another Mac built the same commit under the same tag minutes earlier.
scripts/ci/media_app_cache.py packs a built app into a run artifact and a later
tour fetches it instead of building. These tests drive pack and fetch through a
fake GitHub API: a hit lands a runnable bundle (symlinks intact) at the tag's
product path, and a miss, an expired artifact, an artifact packed for another
commit or tag, or a hostile archive path never yields an app.
"""

from __future__ import annotations

import hashlib
import io
import json
import os
import subprocess
import sys
import shutil
import tempfile
import unittest
from unittest import mock
import zipfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts" / "ci"))

import media_app_cache  # noqa: E402
import multiprocessing
import threading
import time

TAG = "ci-media-slot0-base"
SHA = "a" * 40
XCODE = "17F113"
RECIPE = "0123456789ab"


def make_app(root: Path, tag: str = TAG) -> Path:
    app = root / f"cmux DEV {tag}.app"
    (app / "Contents" / "MacOS").mkdir(parents=True)
    (app / "Contents" / "MacOS" / "cmux DEV").write_text("#!/bin/sh\necho hi\n")
    os.chmod(app / "Contents" / "MacOS" / "cmux DEV", 0o755)
    fw = app / "Contents" / "Frameworks" / "X.framework"
    (fw / "Versions" / "A").mkdir(parents=True)
    (fw / "Versions" / "A" / "X").write_text("lib")
    os.symlink("A", fw / "Versions" / "Current")
    os.symlink("Versions/Current/X", fw / "X")
    return app


class FakeGitHub:
    """Serves the artifact list and the zip download the way GitHub does."""

    def __init__(self) -> None:
        self.artifacts: list[dict] = []
        self.blobs: dict[str, bytes] = {}
        self.runs: dict[int, dict] = {}
        self.requests: list[str] = []
        self.budgets: list[int] = []
        self.clock = 0.0
        self.download_takes = 0.0
        self.run_takes = 0.0

    def add(self, name: str, tar_path: Path, expired: bool = False, created: str = "2026-10-19T20:00:00Z",
            fork: bool = False, workflow: str = ".github/workflows/cmux-next-media.yml",
            digest: str | None = None) -> None:
        buf = io.BytesIO()
        with zipfile.ZipFile(buf, "w") as zf:
            zf.write(tar_path, tar_path.name)
        art_id = len(self.artifacts) + 1
        url = f"https://api.github.com/repos/o/r/actions/artifacts/{art_id}/zip"
        self.blobs[url] = buf.getvalue()
        run_id = 1000 + art_id
        self.runs[run_id] = {"id": run_id, "path": workflow, "event": "pull_request"}
        self.artifacts.append({
            "id": art_id, "name": name, "expired": expired, "created_at": created, "archive_download_url": url,
            "digest": digest or "sha256:" + hashlib.sha256(buf.getvalue()).hexdigest(),
            "workflow_run": {"id": run_id, "repository_id": 7, "head_repository_id": 8 if fork else 7},
        })

    def run(self, repo: str, run_id: int) -> dict:
        self.requests.append(f"run {repo} {run_id}")
        self.clock += self.run_takes
        return self.runs[run_id]

    def list_artifacts(self, repo: str, name: str) -> list[dict]:
        self.requests.append(f"list {repo} {name}")
        return [a for a in self.artifacts if a["name"] == name]

    def download(self, url: str, dest: Path, seconds: int) -> None:
        self.requests.append(f"download {url}")
        self.budgets.append(seconds)
        self.clock += self.download_takes
        dest.write_bytes(self.blobs[url])


class CacheCase(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.tmp, True)
        self.gh = FakeGitHub()

    def pack(self, tag: str = TAG, sha: str = SHA, xcode: str = XCODE, recipe: str = RECIPE) -> Path:
        src = self.tmp / f"src-{tag}-{sha[:4]}-{len(list(self.tmp.iterdir()))}"
        src.mkdir()
        app = make_app(src, tag)
        out = self.tmp / f"{src.name}.tar"
        media_app_cache.pack(app=app, tag=tag, sha=sha, xcode=xcode, recipe=recipe, out=out)
        return out

    def name(self) -> str:
        return media_app_cache.artifact_name(TAG, SHA, XCODE, RECIPE)

    def fetch(self, dest: Path, tag: str = TAG, sha: str = SHA, xcode: str = XCODE):
        return media_app_cache.fetch(
            repo="o/r", tag=tag, sha=sha, xcode=xcode, recipe=RECIPE, dest=dest, api=self.gh, verify=False,
            clock=lambda: self.gh.clock,
        )



class MediaAppCacheTest(CacheCase):
    def test_hit_lands_the_bundle_at_the_tag_product_path(self) -> None:
        self.gh.add(self.name(), self.pack())
        dest = self.tmp / "DerivedData" / f"cmux-{TAG}" / "Build" / "Products" / "Debug"
        dest.mkdir(parents=True)
        stale = make_app(dest)  # an older build of the tag sits there
        (stale / "Contents" / "stale").write_text("old")
        app = self.fetch(dest)
        self.assertEqual(app, dest / f"cmux DEV {TAG}.app")
        self.assertFalse((app / "Contents" / "stale").exists(), "the old app was not replaced")
        fw = app / "Contents" / "Frameworks" / "X.framework"
        self.assertTrue((fw / "Versions" / "Current").is_symlink(), "framework symlinks were not kept")
        self.assertEqual((fw / "X").read_text(), "lib")
        self.assertTrue(os.access(app / "Contents" / "MacOS" / "cmux DEV", os.X_OK))
        self.assertEqual([p.name for p in dest.iterdir()], [app.name], "fetch left scratch files beside the app")

    def test_pack_uses_single_tar_invocation(self) -> None:
        src = self.tmp / "src-single-tar"
        src.mkdir()
        app = make_app(src, TAG)
        out = self.tmp / "single.tar"
        calls: list[list[str]] = []
        orig_run = media_app_cache.subprocess.run

        def recording_run(argv, **kw):
            calls.append(list(argv))
            return orig_run(argv, **kw)

        media_app_cache.subprocess.run = recording_run
        try:
            media_app_cache.pack(app=app, tag=TAG, sha=SHA, xcode=XCODE, recipe=RECIPE, out=out)
        finally:
            media_app_cache.subprocess.run = orig_run
        self.assertEqual(len(calls), 1, calls)
        self.assertEqual(calls[0][:2], ["tar", "-cf"])
        members = media_app_cache._members(out)
        self.assertIn(media_app_cache.MANIFEST, members)
        self.assertTrue(any(m.startswith(f"cmux DEV {TAG}.app") for m in members), members)

    def test_miss_and_expired_artifacts_yield_no_app(self) -> None:
        dest = self.tmp / "products"
        self.assertIsNone(self.fetch(dest))
        self.gh.add(self.name(), self.pack(), expired=True)
        self.assertIsNone(self.fetch(dest))
        self.assertFalse(any(dest.glob("*.app")) if dest.exists() else False)

    def test_the_name_separates_tag_commit_and_xcode(self) -> None:
        names = {
            self.name(),
            media_app_cache.artifact_name("ci-media-slot1-base", SHA, XCODE, RECIPE),
            media_app_cache.artifact_name(TAG, "b" * 40, XCODE, RECIPE),
            media_app_cache.artifact_name(TAG, SHA, "17F114", RECIPE),
            media_app_cache.artifact_name(TAG, SHA, XCODE, "ba9876543210"),
        }
        self.assertEqual(len(names), 5)
        for name in names:
            self.assertNotRegex(name, r'[":<>|*?\\/\r\n]')

    def test_an_archive_packed_for_another_commit_is_refused(self) -> None:
        # Uploaded under this commit's name, but the manifest inside says otherwise.
        self.gh.add(self.name(), self.pack(sha="b" * 40))
        self.assertIsNone(self.fetch(self.tmp / "products"))

    def test_an_archive_with_a_path_outside_the_app_is_refused(self) -> None:
        evil_root = self.tmp / "evil"
        (evil_root / "payload").mkdir(parents=True)
        (evil_root / "payload" / "x").write_text("x")
        tar = self.tmp / "evil.tar"
        manifest = evil_root / media_app_cache.MANIFEST
        manifest.write_text(json.dumps({"tag": TAG, "sha": SHA, "xcode": XCODE, "recipe": RECIPE,
                                        "app": f"cmux DEV {TAG}.app"}))
        subprocess.run(["tar", "-cf", str(tar), "-C", str(evil_root), media_app_cache.MANIFEST, "payload"], check=True)
        self.gh.add(self.name(), tar)
        dest = self.tmp / "products"
        self.assertIsNone(self.fetch(dest))
        self.assertFalse((dest / "payload").exists())

    def test_the_newest_live_artifact_wins(self) -> None:
        name = self.name()
        self.gh.add(name, self.pack(sha="b" * 40), created="2026-10-19T19:00:00Z")  # bad, older
        self.gh.add(name, self.pack(), created="2026-10-19T21:00:00Z")
        self.assertIsNotNone(self.fetch(self.tmp / "products"))


class PrismArchiveTest(CacheCase):
    def setUp(self) -> None:
        super().setUp()
        self.gh.add(self.name(), self.pack())
        self.dest = self.tmp / "products"
        self.archive = next(iter(self.gh.blobs.values()))
        self.cached = {}
        self.adapter = mock.Mock()
        self.adapter.store_dir_entry.side_effect = self.store
        self.adapter.restore_dir_entry.side_effect = self.restore
        patch = mock.patch.dict(sys.modules, {"r2_cache_prism_cache": self.adapter})
        patch.start()
        self.addCleanup(patch.stop)

    def store(self, *, namespace, key, src_dir):
        self.cached[namespace, key] = (src_dir / "app.zip").read_bytes()
        return {"stored": True}

    def restore(self, *, namespace, key, dest_dir):
        if (namespace, key) not in self.cached:
            return {"hit": False}
        dest_dir.mkdir()
        (dest_dir / "app.zip").write_bytes(self.cached[namespace, key])
        return {"hit": True}

    def reuse(self, repo="o/r", verify=False):
        return media_app_cache.fetch(
            repo=repo, tag=TAG, sha=SHA, xcode=XCODE, recipe=RECIPE, dest=self.dest,
            api=self.gh, verify=verify, clock=lambda: self.gh.clock, use_prism=True,
        )

    def test_hit_saves_download_and_rechecks_current_provenance(self):
        self.assertIsNotNone(self.reuse())
        self.assertEqual(list(self.cached.values()), [self.archive])
        self.gh.requests.clear()
        app = self.reuse()
        self.assertEqual(self.gh.requests, ["list o/r " + self.name(), "run o/r 1001"])
        self.assertTrue((app / "Contents/Frameworks/X.framework/X").is_symlink())
        self.gh.runs[1001]["path"] = ".github/workflows/other.yml"
        self.assertIsNone(self.reuse())
        self.gh.artifacts[0]["expired"] = True
        self.assertIsNone(self.reuse())
        self.assertEqual(self.adapter.restore_dir_entry.call_count, 2)

    def test_same_name_and_zip_in_another_repo_does_not_reuse(self):
        self.assertIsNotNone(self.reuse())
        self.assertIsNotNone(self.reuse("other/repo"))
        self.assertEqual(len(self.gh.budgets), 2)
        self.assertEqual(len(self.cached), 2)

    def test_wrong_bytes_and_cache_error_fall_back_to_download(self):
        self.assertIsNotNone(self.reuse())
        self.cached[next(iter(self.cached))] = b"stale"
        self.assertIsNotNone(self.reuse())
        self.assertEqual(list(self.cached.values()), [self.archive])
        self.adapter.restore_dir_entry.side_effect = OSError()
        self.adapter.store_dir_entry.side_effect = OSError()
        self.assertIsNotNone(self.reuse())
        self.assertEqual(len(self.gh.budgets), 3)

    def test_warm_bundle_still_requires_codesign(self):
        self.assertIsNotNone(self.reuse())
        run = subprocess.run

        def reject_codesign(args, **kwargs):
            if args[0] == "codesign":
                return subprocess.CompletedProcess(args, 1, stderr="rejected")
            return run(args, **kwargs)

        with mock.patch.object(shutil, "which", return_value="codesign"), \
                mock.patch.object(subprocess, "run", side_effect=reject_codesign):
            self.assertIsNone(self.reuse(verify=True))
        self.assertEqual(len(self.gh.budgets), 1)


class ProvenanceTest(CacheCase):
    """Only an artifact the media tour itself uploaded from this repository counts."""

    def test_an_artifact_from_a_fork_run_is_refused(self) -> None:
        self.gh.add(self.name(), self.pack(), fork=True)
        self.assertIsNone(self.fetch(self.tmp / "products"))

    def test_an_artifact_from_another_workflow_is_refused(self) -> None:
        self.gh.add(self.name(), self.pack(), workflow=".github/workflows/ci-guards.yml")
        self.assertIsNone(self.fetch(self.tmp / "products"))

    def test_a_download_that_does_not_match_the_digest_is_refused(self) -> None:
        self.gh.add(self.name(), self.pack(), digest="sha256:" + "0" * 64)
        self.assertIsNone(self.fetch(self.tmp / "products"))


class DownloadBudgetTest(CacheCase):
    """Every download of one fetch shares one time budget, so a slow blob store
    costs at most DOWNLOAD_SECONDS in all, never tries x curl retries x the cap."""

    def test_a_slow_first_download_leaves_the_second_only_the_rest(self) -> None:
        name = self.name()
        self.gh.add(name, self.pack(), created="2026-10-19T19:00:00Z")
        self.gh.add(name, self.pack(), created="2026-10-19T21:00:00Z", digest="sha256:" + "0" * 64)
        self.gh.download_takes = 200
        self.assertIsNotNone(self.fetch(self.tmp / "products"))
        self.assertEqual(self.gh.budgets, [media_app_cache.DOWNLOAD_SECONDS, media_app_cache.DOWNLOAD_SECONDS - 200])

    def test_the_provenance_check_counts_against_the_budget(self) -> None:
        # The run lookup before a download can take up to its 30 s timeout;
        # curl gets only what is left after it.
        self.gh.add(self.name(), self.pack())
        self.gh.run_takes = 25
        self.assertIsNotNone(self.fetch(self.tmp / "products"))
        self.assertEqual(self.gh.budgets, [media_app_cache.DOWNLOAD_SECONDS - 25])

    def test_no_download_starts_once_the_budget_is_nearly_spent(self) -> None:
        name = self.name()
        self.gh.add(name, self.pack(), created="2026-10-19T19:00:00Z")
        self.gh.add(name, self.pack(), created="2026-10-19T21:00:00Z", digest="sha256:" + "0" * 64)
        self.gh.download_takes = media_app_cache.DOWNLOAD_SECONDS - 10
        self.assertIsNone(self.fetch(self.tmp / "products"))
        self.assertEqual(len(self.gh.budgets), 1, "a second download started with 10 s left")

    def test_curl_never_retries_and_stops_at_the_budget(self) -> None:
        seen: list[list[str]] = []
        real = media_app_cache.subprocess.run
        media_app_cache.subprocess.run = lambda argv, **kw: seen.append(argv)
        try:
            media_app_cache.GitHubApi("t").download("https://x/zip", self.tmp / "z", 37)
        finally:
            media_app_cache.subprocess.run = real
        argv = seen[0]
        self.assertEqual(argv[argv.index("--retry") + 1], "0")
        self.assertEqual(argv[argv.index("--max-time") + 1], "37")


class PackageFrameworksTest(CacheCase):
    """Debug Mach-Os search <DerivedData>/Build/Products/Debug/PackageFrameworks
    before the bundle's own Frameworks, so a reused app must not land beside
    package frameworks from another build, nor be packed from beside them."""

    def test_a_consumer_with_package_frameworks_builds_instead(self) -> None:
        self.gh.add(self.name(), self.pack())
        dest = self.tmp / "products"
        (dest / "PackageFrameworks" / "Pkg.framework").mkdir(parents=True)
        self.assertIsNone(self.fetch(dest))

    def test_an_app_beside_package_frameworks_is_not_packed(self) -> None:
        src = self.tmp / "producer"
        src.mkdir()
        app = make_app(src)
        (src / "PackageFrameworks" / "Pkg.framework").mkdir(parents=True)
        with self.assertRaises(ValueError):
            media_app_cache.pack(app=app, tag=TAG, sha=SHA, xcode=XCODE, recipe=RECIPE, out=self.tmp / "x.tar")

    def test_an_empty_package_frameworks_dir_is_fine(self) -> None:
        self.gh.add(self.name(), self.pack())
        dest = self.tmp / "products"
        (dest / "PackageFrameworks").mkdir(parents=True)
        self.assertIsNotNone(self.fetch(dest))


class WorkflowWiringTest(unittest.TestCase):
    def setUp(self) -> None:
        import yaml

        workflow = yaml.safe_load((ROOT / ".github" / "workflows" / "cmux-next-media.yml").read_text())
        self.job = workflow["jobs"]["tour"]
        self.steps = {step.get("name"): step for step in self.job["steps"]}

    def test_a_fetched_base_app_is_used_without_building(self) -> None:
        tmp = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, tmp, True)
        out = tmp / "output"
        env = dict(os.environ, BASE_APP=str(tmp / "app"), GITHUB_OUTPUT=str(out), RUNNER_TEMP=str(tmp),
                   GITHUB_WORKSPACE=str(tmp / "no-checkout"), TOUR_TAG="ci-media-slot0", RUNNER_NAME="r")
        result = subprocess.run(["bash", "-c", self.steps["Build the base app"]["run"]], env=env,
                                capture_output=True, text=True, stdin=subprocess.DEVNULL)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(out.read_text(), f"base_app={tmp / 'app'}\n")
        self.assertNotIn("artifact=", out.read_text(), "a reused app was packed again")

    def fake_ci(self, tmp: Path, hit_tag: str | None) -> Path:
        """A media_app_cache.py and media_build_app.sh that log their calls; fetch hits only hit_tag."""
        ci = tmp / "ci"
        ci.mkdir()
        log = tmp / "calls"
        (ci / "media_app_cache.py").write_text(f"""import sys
args = sys.argv[1:]
open({str(log)!r}, "a").write(" ".join(args) + "\\n")
tag = args[args.index("--tag") + 1]
if args[0] == "fetch":
    if tag != {hit_tag!r}:
        sys.exit(1)
    out = args[args.index("--github-output") + 1]
    open(out, "a").write("app=/fetched/" + tag + "\\n")
elif args[0] == "name":
    print("cmux-media-app-" + tag + "-" + args[args.index("--sha") + 1])
""")
        (ci / "media_build_app.sh").write_text(f"""#!/bin/bash
echo "build $1 $2" >> {str(log)!r}
echo "$4=/built/$2" >> "$GITHUB_OUTPUT"
""")
        os.chmod(ci / "media_build_app.sh", 0o755)
        return ci

    def run_step(self, name: str, tmp: Path, ci: Path, **extra: str) -> tuple[str, str]:
        out = tmp / "output"
        out.unlink(missing_ok=True)
        env = dict(os.environ, GITHUB_OUTPUT=str(out), RUNNER_TEMP=str(tmp), GITHUB_WORKSPACE=str(tmp / "head"),
                   GITHUB_REPOSITORY="manaflow-ai/cmux", TOUR_TAG="ci-media-slot0", RUNNER_NAME="r",
                   MEDIA_TOUR_CI=str(ci), MEDIA_APP_RECIPE=RECIPE, MERGE_BASE=SHA, HEAD_SHA="b" * 40,
                   HOME=str(tmp), **extra)
        result = subprocess.run(["bash", "-c", self.steps[name]["run"]], env=env, capture_output=True, text=True, stdin=subprocess.DEVNULL)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        return (out.read_text() if out.exists() else ""), (tmp / "calls").read_text()

    def test_a_nightly_base_is_the_previous_tours_head_and_the_head_takes_the_free_tag(self) -> None:
        tmp = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, tmp, True)
        ci = self.fake_ci(tmp, "ci-media-slot0-head")
        out, calls = self.run_step("Reuse the base app another tour built", tmp, ci)
        self.assertEqual(out, "app=/fetched/ci-media-slot0-head\nhead_tag=ci-media-slot0-base\n")
        self.assertIn("--tag ci-media-slot0-base", calls.splitlines()[0], "the -base tag is tried first")
        self.assertIn("DerivedData/cmux-ci-media-slot0-head/Build/Products/Debug", calls.splitlines()[1])
        out, calls = self.run_step("Build the head app", tmp, ci, HEAD_TAG="ci-media-slot0-base", EVENT_NAME="push")
        self.assertIn(f"build {tmp / 'head'} ci-media-slot0-base", calls)
        self.assertIn(f"pack --app /built/ci-media-slot0-base --tag ci-media-slot0-base --sha {'b' * 40}", calls)
        self.assertIn(f"artifact=cmux-media-app-ci-media-slot0-base-{'b' * 40}", out)

    def test_a_base_hit_keeps_the_head_tag_and_a_miss_builds(self) -> None:
        tmp = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, tmp, True)
        out, _ = self.run_step("Reuse the base app another tour built", tmp, self.fake_ci(tmp, "ci-media-slot0-base"))
        self.assertEqual(out, "app=/fetched/ci-media-slot0-base\n")
        tmp = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, tmp, True)
        out, calls = self.run_step("Reuse the base app another tour built", tmp, self.fake_ci(tmp, None))
        self.assertEqual(out, "")
        self.assertEqual(len(calls.splitlines()), 2)

    def test_only_a_nightly_tour_packs_its_head_and_never_its_base(self) -> None:
        tmp = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, tmp, True)
        ci = self.fake_ci(tmp, None)
        out, calls = self.run_step("Build the head app", tmp, ci, EVENT_NAME="pull_request")
        self.assertIn("ci-media-slot0-head", calls)
        self.assertNotIn("pack", calls)
        self.assertNotIn("artifact=", out)
        out, calls = self.run_step("Build the head app", tmp, ci, EVENT_NAME="push", HEAD_TUI_TREE_KEY="c" * 40)
        self.assertNotIn("pack", calls, "an app built on a stand-in cmux-tui tree is not this commit's app")
        base = tmp / "cmux-next-base"
        out, calls = self.run_step("Build the base app", tmp, ci, EVENT_NAME="push", BASE_APP="")
        self.assertNotIn("pack", calls, "a nightly tour's base is never asked for")
        out, calls = self.run_step("Build the base app", tmp, ci, EVENT_NAME="pull_request", BASE_APP="")
        self.assertIn(f"pack --app /built/ci-media-slot0-base --tag ci-media-slot0-base --sha {SHA}", calls)
        self.assertFalse(base.exists())

    def test_the_fetch_runs_before_the_base_worktree_and_build_and_can_read_artifacts(self) -> None:
        names = [step.get("name") for step in self.job["steps"]]
        fetch = names.index("Reuse the base app another tour built")
        self.assertLess(fetch, names.index("Download pre-built GhosttyKit.xcframework for both revisions"))
        # One share step uploads whichever app a build step packed, as soon as the head is built.
        self.assertLess(names.index("Build the head app"), names.index("Share a built app with later tours"))
        self.assertLess(names.index("Share a built app with later tours"),
                        names.index("Capture before and after interactions"))
        share = self.steps["Share a built app with later tours"]
        self.assertIn("steps.build_head.outputs.artifact", share["with"]["name"])
        # always(): a pull request tour cancelled mid head build still shares its packed base.
        self.assertTrue(share["if"].startswith("${{ always() &&"), share["if"])
        self.assertTrue(self.steps["Reuse the base app another tour built"].get("continue-on-error"))
        self.assertEqual(self.job["permissions"].get("actions"), "read")



def _available_cpus():
    try:
        cpus = len(os.sched_getaffinity(0))
    except (AttributeError, OSError):
        cpus = os.cpu_count() or 1
    try:
        raw = Path("/sys/fs/cgroup/cpu.max").read_text(encoding="utf-8").strip().split()
        if len(raw) == 2 and raw[0] != "max":
            quota, period = int(raw[0]), int(raw[1])
            if quota > 0 and period > 0:
                cpus = min(cpus, max(1, (quota + period - 1) // period))
    except (OSError, ValueError):
        pass
    return max(1, cpus)


def _run_one_parallel_test(item):
    cls_name, method_name = item
    cls = globals()[cls_name]
    suite = unittest.TestSuite([cls(method_name)])
    result = unittest.TestResult()
    suite.run(result)
    return (
        result.testsRun,
        [(str(t), err) for t, err in result.failures],
        [(str(t), err) for t, err in result.errors],
        len(result.skipped),
        len(result.expectedFailures),
        len(result.unexpectedSuccesses),
    )


def _run_parallel_main():
    t0 = time.monotonic()
    loader = unittest.defaultTestLoader
    work = []
    seen = set()
    for obj in list(globals().values()):
        if (
            isinstance(obj, type)
            and issubclass(obj, unittest.TestCase)
            and obj is not unittest.TestCase
            and obj.__module__ == __name__
            and globals().get(obj.__name__) is obj
            and obj not in seen
        ):
            seen.add(obj)
            for method in loader.getTestCaseNames(obj):
                work.append((obj.__name__, method))
    work.sort()
    workers = min(len(work), min(_available_cpus(), 8))
    if workers < 2:
        unittest.main()
        return 0

    total_run = 0
    all_failures = []
    all_errors = []
    total_skipped = 0
    total_xfail = 0
    total_xpass = 0

    ctx = multiprocessing.get_context("fork")
    pool = ctx.Pool(processes=workers)
    try:
        for ran, fails, errs, sk, xf, xp in pool.imap_unordered(_run_one_parallel_test, work, chunksize=1):
            total_run += ran
            all_failures.extend(fails)
            all_errors.extend(errs)
            total_skipped += sk
            total_xfail += xf
            total_xpass += xp
    except BaseException:
        pool.terminate()
        pool.join()  # bounded: fork workers run finite test methods
        raise
    else:
        pool.close()
        pool.join()  # bounded: fork workers run finite test methods

    elapsed = time.monotonic() - t0
    out = sys.stderr
    for desc, err in sorted(all_errors, key=lambda kv: kv[0]):
        out.write("=" * 70 + "\n")
        out.write(f"ERROR: {desc}\n")
        out.write("-" * 70 + "\n")
        out.write(err)
        if not err.endswith("\n"):
            out.write("\n")
    for desc, err in sorted(all_failures, key=lambda kv: kv[0]):
        out.write("=" * 70 + "\n")
        out.write(f"FAIL: {desc}\n")
        out.write("-" * 70 + "\n")
        out.write(err)
        if not err.endswith("\n"):
            out.write("\n")
    out.write("-" * 70 + "\n")
    out.write(f"Ran {total_run} test{'' if total_run == 1 else 's'} in {elapsed:.3f}s\n\n")
    infos = []
    ok = not all_failures and not all_errors and not total_xpass
    out.write("OK" if ok else "FAILED")
    if all_failures:
        infos.append(f"failures={len(all_failures)}")
    if all_errors:
        infos.append(f"errors={len(all_errors)}")
    if total_skipped:
        infos.append(f"skipped={total_skipped}")
    if total_xfail:
        infos.append(f"expected failures={total_xfail}")
    if total_xpass:
        infos.append(f"unexpected successes={total_xpass}")
    if infos:
        out.write(f" ({', '.join(infos)})")
    out.write("\n")
    out.flush()
    return 0 if ok else 1


if __name__ == "__main__":
    if (
        unittest.main is unittest.TestProgram
        and set(sys.argv[1:]).issubset({"-v", "--verbose"})
        and os.environ.get('TEST_MEDIA_APP_CACHE_SERIAL') != "1"
        and _available_cpus() > 1
        and threading.active_count() == 1
        and not multiprocessing.current_process().daemon
        and "fork" in multiprocessing.get_all_start_methods()
    ):
        sys.exit(_run_parallel_main())
    unittest.main()
