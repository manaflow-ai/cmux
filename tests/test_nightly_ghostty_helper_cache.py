#!/usr/bin/env python3
"""nightly.yml reuses the Ghostty CLI helper and keeps the helper's own cache.

A Linux job (resolve-nightly-ghostty-cli-helper) first looks for an earlier
nightly's helper built from the same inputs; on a hit the helper job runs on
Linux and never compiles. Only a miss builds on a Mac, and then:

scripts/build-ghostty-cli-helper.sh reuses a helper only when the manifest it
wrote equals the current build's inputs and the binary's sha256 equals the
manifest's. A Blacksmith runner starts with an empty cache directory, so
the job restores that directory with actions/cache. The cache key must name
every input the script's manifest names, so a key never hides a changed input,
and it must be exact (no restore-keys), so an entry for other inputs is never
restored and then rebuilt into the same key.
"""
from __future__ import annotations

import importlib.util
import io
import os
import re
import struct
import subprocess
import tempfile
import urllib.error
import unittest
from pathlib import Path
import sys
from unittest import mock
# tests/git_fixture_env.py, loaded by path: `python3 -I` puts no script folder on sys.path.
import importlib.util as _git_fixture_importlib  # noqa: E402
from os import path as _git_fixture_path  # noqa: E402
_git_fixture_spec = _git_fixture_importlib.spec_from_file_location(
    "git_fixture_env", _git_fixture_path.join(_git_fixture_path.dirname(_git_fixture_path.abspath(__file__)), "git_fixture_env.py"))
git_fixture_env = _git_fixture_importlib.module_from_spec(_git_fixture_spec)
_git_fixture_spec.loader.exec_module(git_fixture_env)
sys.path.insert(0, str(Path(__file__).resolve().parent))
from nightly_workflow_text import expand as nightly_expand  # noqa: E402  (moved step scripts back inline)
import workflow_jobs  # noqa: E402

import yaml

ROOT = Path(__file__).resolve().parents[1]
WORKFLOW = ROOT / ".github" / "workflows" / "nightly.yml"
SCRIPT = ROOT / "scripts" / "build-ghostty-cli-helper.sh"


def cache_key_failures() -> list[str]:
    failures: list[str] = []
    job = yaml.safe_load(nightly_expand(WORKFLOW.read_text(encoding="utf-8")))["jobs"]["build-nightly-ghostty-cli-helper"]
    steps = job["steps"]
    names = [step.get("name", "") for step in steps]
    try:
        key_at = names.index("Key the Ghostty CLI helper cache")
        cache_at = names.index("Cache the Ghostty CLI helper")
        build_at = names.index("Build Ghostty CLI helper")
    except ValueError as error:
        return [str(error)]
    if not key_at < cache_at < build_at:
        failures.append("the key, then the cache, must come before the helper build")
    script = SCRIPT.read_text(encoding="utf-8")
    default_root = re.search(r'CACHE_ROOT="\$HOME/([^"]+)"', script)
    cache = steps[cache_at]
    if not default_root or cache["with"]["path"] != "~/" + default_root.group(1):
        failures.append("the cache path must be the script's default CACHE_ROOT")
    if "restore-keys" in cache["with"]:
        failures.append("the helper cache must restore an exact key only")
    if cache["with"]["key"] != "${{ steps.helper-cache-key.outputs.key }}":
        failures.append("the helper cache must use the key step's key")
    key_run = steps[key_at]["run"]
    # Each manifest field of ghostty_cache_metadata, and what the key reads for it.
    for field, needle in (
        ("ghostty", "git -C ghostty rev-parse HEAD"),
        ("script", "scripts/build-ghostty-cli-helper.sh"),
        ("zig_version and zig_sha256", 'shasum -a 256 "$zig"'),
        ("the PATH Zig the script may pick", "command -v zig"),
        ("sdk", "xcrun --sdk macosx --show-sdk-version"),
        ("macos", "sw_vers -productVersion"),
        ("host_arch", "uname -m"),
        ("requested_target", "NIGHTLY_COMPILE_ARCHS"),
    ):
        if needle not in key_run:
            failures.append(f"the key does not read {field} ({needle})")
    for field in ("ghostty=", "script=", "zig_version=", "zig_sha256=", "sdk=", "macos=", "host_arch=", "requested_target="):
        if field not in script:
            failures.append(f"the script's manifest no longer names {field}; update this guard and the key")
    if 'echo "key=ghostty-cli-helper-v1-' not in key_run:
        failures.append("the key step must write a versioned key")
    return failures


spec = importlib.util.spec_from_file_location("helper_reuse", ROOT / "scripts/ci/nightly_ghostty_helper_reuse.py")
reuse = importlib.util.module_from_spec(spec)
spec.loader.exec_module(reuse)


class CacheKeyTests(unittest.TestCase):
    def test_the_miss_path_cache_is_keyed_on_every_manifest_input(self):
        self.assertEqual(cache_key_failures(), [])


class HelperBuildRetryTests(unittest.TestCase):
    def test_retries_only_a_missing_runtime_archive_with_isolated_zig_caches(self):
        for failure, expected_calls, expected_status in (
            ("runtime", 2, 0), ("compiler", 1, 9), ("package", 1, 9), ("retry", 2, 8),
        ):
            with self.subTest(failure=failure), tempfile.TemporaryDirectory() as tmp:
                root = Path(tmp)
                scripts = root / "scripts"
                scripts.mkdir()
                helper = scripts / "build-ghostty-cli-helper.sh"
                helper.write_text("""#!/usr/bin/env bash
# prefetch_ghostty_packages "$zig_bin"
echo "$ZIG_GLOBAL_CACHE_DIR" >> calls
if [[ "$ZIG_GLOBAL_CACHE_DIR" == "$SHARED_CACHE" ]]; then
  if [[ "$FAILURE" == compiler ]]; then echo 'error: expected expression'; exit 9; fi
  echo 'error: failed to parse archive: FileNotFound'
  if [[ "$FAILURE" == package ]]; then
    echo "    note: while parsing $ZIG_GLOBAL_CACHE_DIR/p/package.tar.gz"
  else
    echo "    note: while parsing $ZIG_GLOBAL_CACHE_DIR/o/object/libcompiler_rt.a"
  fi
  exit 9
fi
[[ "$ZIG_LOCAL_CACHE_DIR" == "${ZIG_GLOBAL_CACHE_DIR%/*}/local" ]] || exit 7
[[ "$FAILURE" != retry ]] || exit 8
touch nightly-helper/ghostty
""")
                helper.chmod(0o755)
                for name, contents in (("lipo", "#!/bin/sh\ntest -f \"$1\"\n"),
                                       ("git", "#!/bin/sh\necho fixture-head\n")):
                    command = root / name
                    command.write_text(contents)
                    command.chmod(0o755)
                shared = root / "warm zig"
                shared.mkdir()
                (shared / "keep").touch()
                step = ROOT / "scripts/ci/nightly-steps/helper-build.sh"
                result = subprocess.run(
                    ["bash", str(step)], cwd=root, capture_output=True, text=True,
                    env={**os.environ, "PATH": f"{root}:{os.environ['PATH']}", "RUNNER_TEMP": str(root),
                         "GITHUB_STEP_SUMMARY": str(root / "summary"), "NIGHTLY_COMPILE_ARCHS": "arm64",
                         "ZIG_GLOBAL_CACHE_DIR": str(shared), "SHARED_CACHE": str(shared), "FAILURE": failure},
                )
                self.assertEqual(result.returncode, expected_status, result.stdout + result.stderr)
                calls = (root / "calls").read_text().splitlines()
                self.assertEqual(len(calls), expected_calls)
                self.assertEqual(calls[0], str(shared))
                if expected_calls == 2:
                    self.assertNotEqual(calls[1], str(shared))
                    self.assertFalse(Path(calls[1]).exists())
                self.assertTrue((shared / "keep").exists())
                self.assertEqual("ghostty-cli-helper-build=fixture-head" in result.stdout, expected_status == 0)


REPO = "manaflow-ai/cmux"
A, B = "a" * 40, "b" * 40


def run(**overrides):
    base = {"path": ".github/workflows/nightly.yml", "event": "push", "head_branch": "nightly-next",
            "repository": {"full_name": REPO}, "head_repository": {"full_name": REPO}}
    return base | overrides


def job(name, started="2026-10-27T04:00:00Z", completed="2026-10-27T05:00:00Z", job_id=7, stripped=True):
    steps = [{"name": reuse.STRIP_STEP, "conclusion": "success" if stripped else "skipped"}]
    return {"name": name, "id": job_id, "started_at": started, "completed_at": completed, "steps": steps}


class MachOTests(unittest.TestCase):
    def archs(self, data):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "ghostty"
            path.write_bytes(data)
            return reuse.macho_archs(path)

    def test_thin_and_fat(self):
        self.assertEqual(self.archs(b"\xcf\xfa\xed\xfe" + struct.pack("<I", 0x0100000C) + b"\0" * 32), {"arm64"})
        fat = b"\xca\xfe\xba\xbe" + struct.pack(">I", 2)
        fat += struct.pack(">IIIII", 0x01000007, 3, 0, 0, 0) + struct.pack(">IIIII", 0x0100000C, 0, 0, 0, 0)
        self.assertEqual(self.archs(fat), {"arm64", "x86_64"})

    def test_rejects_non_macho(self):
        self.assertEqual(self.archs(b"#!/bin/sh\necho hi\n"), set())


class ProvenanceTests(unittest.TestCase):
    def test_only_protected_nightly_runs(self):
        self.assertTrue(reuse.trusted_run(run(), REPO))
        self.assertTrue(reuse.trusted_run(run(event="workflow_dispatch", head_branch="main"), REPO))
        self.assertFalse(reuse.trusted_run(run(head_branch="lane/x"), REPO))
        self.assertFalse(reuse.trusted_run(run(event="pull_request"), REPO))
        self.assertFalse(reuse.trusted_run(run(path=".github/workflows/other.yml"), REPO))
        self.assertFalse(reuse.trusted_run(run(head_repository={"full_name": "fork/cmux"}), REPO))

    def test_only_a_stripped_helper_is_reused(self):
        artifact = {"created_at": "2026-10-27T04:30:00Z"}
        marker = lambda _: f"ghostty-cli-helper-build={A}\n"
        self.assertEqual(reuse.producer_build_sha(artifact, [job("build-nightly-ghostty-cli-helper")], marker), A)
        self.assertIsNone(reuse.producer_build_sha(
            artifact, [job("build-nightly-ghostty-cli-helper", stripped=False)], marker))
        # A resolver from before the strip moved (#25885) re-uploaded an unstripped helper.
        self.assertIsNone(reuse.producer_build_sha(artifact, [job("resolve-nightly-ghostty-cli-helper")], marker))
        self.assertEqual(reuse.producer_build_sha(
            artifact, [job("resolve-nightly-ghostty-cli-helper")],
            lambda _: f"ghostty-cli-helper-stripped-build={B}\n"), B)

    def test_marker_then_checkout_fallback(self):
        artifact = {"created_at": "2026-10-27T04:30:00Z"}
        self.assertEqual(reuse.producer_build_sha(
            artifact, [job("resolve-nightly-ghostty-cli-helper")], lambda _: f"ghostty-cli-helper-stripped-build={A}\n"), A)
        self.assertEqual(reuse.producer_build_sha(
            artifact, [job("build-nightly-ghostty-cli-helper")],
            lambda _: f"[command]/usr/bin/git checkout --progress --force {B}\n"), B)

    def test_refuses_ambiguous_or_outside_window(self):
        artifact = {"created_at": "2026-10-27T04:30:00Z"}
        both = f"ghostty-cli-helper-build={A}\nghostty-cli-helper-build={B}\n"
        self.assertIsNone(reuse.producer_build_sha(artifact, [job("build-nightly-ghostty-cli-helper")], lambda _: both))
        late = job("build-nightly-ghostty-cli-helper", started="2026-10-27T04:40:00Z")
        self.assertIsNone(reuse.producer_build_sha(artifact, [late], lambda _: f"ghostty-cli-helper-build={A}"))
        self.assertIsNone(reuse.producer_build_sha(artifact, [job("build-nightly-app")],
                                                   lambda _: f"ghostty-cli-helper-build={A}"))


class FindTests(unittest.TestCase):
    def test_hit_needs_equal_input_key(self):
        artifact = {"name": reuse.ARTIFACT, "expired": False, "digest": "sha256:" + "0" * 64,
                    "created_at": "2026-10-27T04:30:00Z", "workflow_run": {"id": 9}}
        responses = {
            f"/repos/{REPO}/actions/artifacts?name={reuse.ARTIFACT}&per_page=50": {"artifacts": [artifact]},
            f"/repos/{REPO}/actions/runs/9": run(),
            f"/repos/{REPO}/actions/runs/9/jobs?per_page=100&page=1": {
                "total_count": 1, "jobs": [job("build-nightly-ghostty-cli-helper")]},
        }
        for key_of_a in ("same", "other"):
            with self.subTest(key_of_a=key_of_a), \
                    mock.patch.object(reuse.download, "api_json", side_effect=lambda path, token: responses[path]), \
                    mock.patch.object(reuse, "job_log", return_value=f"ghostty-cli-helper-build={A}"), \
                    mock.patch.object(reuse, "input_key", side_effect=lambda repo, sha, token:
                                      "same" if sha == B else key_of_a):
                key, found, sha = reuse.find(REPO, B, "token", lambda artifact: True)
                self.assertEqual(key, "same")
                self.assertEqual(sha, A if key_of_a == "same" else "")
                self.assertEqual(found is not None, key_of_a == "same")

    def test_candidates_filters_untrusted_and_malformed_head_branch_before_limit(self):
        untrusted = [
            {"name": reuse.ARTIFACT, "expired": False, "digest": "sha256:" + f"{i:064x}",
             "created_at": f"2026-10-27T05:{i:02d}:00Z", "workflow_run": {"id": 100 + i, "head_branch": "rc/v2.0.0"}}
            for i in range(reuse.MAX_CANDIDATES)
        ]
        malformed = [
            {"name": reuse.ARTIFACT, "expired": False, "digest": "sha256:" + "c" * 64,
             "created_at": "2026-10-27T04:50:00Z", "workflow_run": {"id": 91, "head_branch": ["main"]}},
            {"name": reuse.ARTIFACT, "expired": False, "digest": "sha256:" + "d" * 64,
             "created_at": "2026-10-27T04:49:00Z", "workflow_run": {"id": 92, "head_branch": 0}},
            {"name": reuse.ARTIFACT, "expired": False, "digest": "sha256:" + "e" * 64,
             "created_at": "2026-10-27T04:48:00Z", "workflow_run": "bad"},
        ]
        trusted = {"name": reuse.ARTIFACT, "expired": False, "digest": "sha256:" + "a" * 64,
                   "created_at": "2026-10-27T04:00:00Z", "workflow_run": {"id": 1, "head_branch": "nightly-next"}}
        no_branch = {"name": reuse.ARTIFACT, "expired": False, "digest": "sha256:" + "b" * 64,
                     "created_at": "2026-10-27T03:00:00Z", "workflow_run": {"id": 2}}
        null_run = {"name": reuse.ARTIFACT, "expired": False, "digest": "sha256:" + "f" * 64,
                    "created_at": "2026-10-27T02:00:00Z", "workflow_run": None}
        with mock.patch.object(reuse.download, "api_json",
                               return_value={"artifacts": [*untrusted, *malformed, trusted, no_branch, null_run]}):
            got = reuse.candidates(REPO, "token")
        self.assertEqual([a["digest"] for a in got], [trusted["digest"], no_branch["digest"], null_run["digest"]])

    def test_find_batches_runs_preserves_newest_order_and_memoizes_cross_batch(self):
        a1 = {"name": reuse.ARTIFACT, "expired": False, "digest": "sha256:" + "1" * 64,
              "created_at": "2026-10-27T04:35:00Z", "workflow_run": {"id": 10, "head_branch": "nightly-next"}}
        a2 = {"name": reuse.ARTIFACT, "expired": False, "digest": "sha256:" + "2" * 64,
              "created_at": "2026-10-27T04:30:00Z", "workflow_run": {"id": 11, "head_branch": "nightly-next"}}
        a3 = {"name": reuse.ARTIFACT, "expired": False, "digest": "sha256:" + "3" * 64,
              "created_at": "2026-10-27T04:25:00Z", "workflow_run": {"id": 12, "head_branch": "nightly-next"}}
        a4 = {"name": reuse.ARTIFACT, "expired": False, "digest": "sha256:" + "4" * 64,
              "created_at": "2026-10-27T04:20:00Z", "workflow_run": {"id": 13, "head_branch": "nightly-next"}}
        # Batch 2: a5 reuses memoized run 10 (and matches), while a6 (run 14, len(need)==1) errors.
        a5 = {"name": reuse.ARTIFACT, "expired": False, "digest": "sha256:" + "5" * 64,
              "created_at": "2026-10-27T04:15:00Z", "workflow_run": {"id": 10, "head_branch": "nightly-next"}}
        a6 = {"name": reuse.ARTIFACT, "expired": False, "digest": "sha256:" + "6" * 64,
              "created_at": "2026-10-27T04:10:00Z", "workflow_run": {"id": 14, "head_branch": "nightly-next"}}
        calls = []

        def fake_api(path, token):
            calls.append(path)
            if path.startswith(f"/repos/{REPO}/actions/artifacts"):
                return {"artifacts": [a6, a5, a4, a3, a2, a1]}
            if path.endswith("/runs/14"):
                raise ValueError("later candidate error must not block earlier cached match")
            if path.endswith("/jobs?per_page=100&page=1"):
                rid = int(path.split("/runs/")[1].split("/")[0])
                return {"total_count": 1, "jobs": [job("build-nightly-ghostty-cli-helper", job_id=rid)]}
            return run()

        with mock.patch.object(reuse.download, "api_json", side_effect=fake_api), \
                mock.patch.object(reuse, "job_log", return_value=f"ghostty-cli-helper-build={A}"), \
                mock.patch.object(reuse, "input_key", return_value="same"):
            key, found, sha = reuse.find(REPO, B, "token", lambda artifact: artifact["digest"] == a5["digest"])
        self.assertEqual(key, "same")
        self.assertEqual(sha, A)
        self.assertEqual(found["digest"], a5["digest"])
        self.assertEqual(calls.count(f"/repos/{REPO}/actions/runs/10"), 1)

    def test_find_raises_newest_error_and_propagates_keyboard_interrupt(self):
        import urllib.error
        a1 = {"name": reuse.ARTIFACT, "expired": False, "digest": "sha256:" + "1" * 64,
              "created_at": "2026-10-27T04:35:00Z", "workflow_run": {"id": 21, "head_branch": "nightly-next"}}
        a2 = {"name": reuse.ARTIFACT, "expired": False, "digest": "sha256:" + "2" * 64,
              "created_at": "2026-10-27T04:30:00Z", "workflow_run": {"id": 22, "head_branch": "nightly-next"}}

        def fake_errors(path, token):
            if path.startswith(f"/repos/{REPO}/actions/artifacts"):
                return {"artifacts": [a2, a1]}
            if path.endswith("/runs/21"):
                raise urllib.error.HTTPError("u", 403, "first", {}, None)
            raise ValueError("second")

        with mock.patch.object(reuse.download, "api_json", side_effect=fake_errors), \
                mock.patch.object(reuse, "input_key", return_value="same"):
            with self.assertRaises(urllib.error.HTTPError) as raised:
                reuse.find(REPO, B, "token", lambda artifact: True)
        self.assertEqual(raised.exception.code, 403)

        def fake_interrupt(path, token):
            if path.startswith(f"/repos/{REPO}/actions/artifacts"):
                return {"artifacts": [a2, a1]}
            if path.endswith("/runs/22"):
                raise KeyboardInterrupt()
            if path.endswith("/jobs?per_page=100&page=1"):
                return {"total_count": 1, "jobs": [job("build-nightly-ghostty-cli-helper", job_id=21)]}
            return run()

        with mock.patch.object(reuse.download, "api_json", side_effect=fake_interrupt), \
                mock.patch.object(reuse, "job_log", return_value=f"ghostty-cli-helper-build={A}"), \
                mock.patch.object(reuse, "input_key", return_value="same"):
            with self.assertRaises(KeyboardInterrupt):
                reuse.find(REPO, B, "token", lambda artifact: True)

    def test_download_concurrent_spare_failover_pops_once_and_preserves_healthy_spare(self):
        import urllib.error
        dl = reuse.download
        saved = (list(dl.spares), dl.active, dl.job_refusal, dl._token_generation)
        try:
            dl.spares[:] = ["s1", "s2"]
            dl.active = None
            dl.job_refusal = None
            dl._token_generation = 0
            a0, g0 = dl._snapshot_token()
            err403 = urllib.error.HTTPError("u", 403, "limit", {"X-RateLimit-Remaining": "0"}, None)
            self.assertTrue(dl.next_spare(err403, "t1", seen_generation=g0, seen_active=a0))
            self.assertEqual(dl.active, "s1")
            self.assertEqual(dl.spares, ["s2"])
            # Concurrent thread with stale generation retries on s1 without popping s2.
            self.assertTrue(dl.next_spare(err403, "t2", seen_generation=g0, seen_active=a0))
            self.assertEqual(dl.active, "s1")
            self.assertEqual(dl.spares, ["s2"])
            # Non-switchable stale-generation 404 on the job token must not retry on s1 or evict it.
            err404 = urllib.error.HTTPError("u", 404, "missing", {}, None)
            self.assertFalse(dl.next_spare(err404, "t3", seen_generation=g0, seen_active=a0))
            self.assertEqual(dl.active, "s1")
            self.assertEqual(dl.spares, ["s2"])
            # Concurrent 401 on dead spare s1 when spares empty: both threads get job_refusal, not raw 401.
            dl.spares[:] = []
            a1, g1 = dl._snapshot_token()
            err401 = urllib.error.HTTPError("u", 401, "unauth", {}, None)
            self.assertFalse(dl.next_spare(err401, "t1", seen_generation=g1, seen_active=a1))
            r1 = dl.back_to_job_token(err401, "t1", seen_generation=g1, seen_active=a1)
            self.assertIs(r1, err403)
            self.assertIsNone(dl.active)
            self.assertFalse(dl.next_spare(err401, "t2", seen_generation=g1, seen_active=a1))
            r2 = dl.back_to_job_token(err401, "t2", seen_generation=g1, seen_active=a1)
            self.assertIs(r2, err403)
        finally:
            dl.spares[:] = saved[0]
            dl.active = saved[1]
            dl.job_refusal = saved[2]
            dl._token_generation = saved[3]


class InputKeyTests(unittest.TestCase):
    """The key comes from git ls-tree, not the contents API (REST core budget, 403 in run 45776501690)."""

    def test_git_key_equals_api_key_and_spends_no_rest_call(self):
        import os
        import subprocess
        with tempfile.TemporaryDirectory() as tmp:
            git = lambda *args, **kw: subprocess.run(["git", "-C", tmp, *args], check=True, capture_output=True,
                                                    text=True, **kw).stdout.strip()
            git("init", "-q")
            (Path(tmp) / "scripts").mkdir()
            for path in reuse.INPUT_FILES:
                (Path(tmp) / path).write_text(f"echo {path}\n")
            gitlink = "1" * 40
            git("update-index", "--add", "--cacheinfo", f"160000,{gitlink},ghostty")
            git("add", *reuse.INPUT_FILES)
            env = {**os.environ, "GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@t", "GIT_COMMITTER_NAME": "t",
                   "GIT_COMMITTER_EMAIL": "t@t"}
            git("commit", "-qm", "inputs", env=env)
            sha = git("rev-parse", "HEAD")
            blobs = {path: git("rev-parse", f"HEAD:{path}") for path in reuse.INPUT_FILES}
            api = {f"/repos/{REPO}/contents/ghostty?ref={sha}": {"type": "submodule", "sha": gitlink}}
            for path, oid in blobs.items():
                api[f"/repos/{REPO}/contents/{path}?ref={sha}"] = {"type": "file", "sha": oid}
            cwd = os.getcwd()
            os.chdir(tmp)
            try:
                with mock.patch.object(reuse.download, "api_json", side_effect=AssertionError("REST call")):
                    from_git = reuse.input_key(REPO, sha, "token")
                with mock.patch.object(reuse, "git_tree_ids", return_value=None), \
                        mock.patch.object(reuse.download, "api_json", side_effect=lambda path, token: api[path]):
                    from_api = reuse.input_key(REPO, sha, "token")
            finally:
                os.chdir(cwd)
            self.assertEqual(from_git, from_api)

    def test_input_key_api_fallback_fetches_contents_concurrently(self):
        import threading
        sha = "a" * 40
        barrier = threading.Barrier(1 + len(reuse.INPUT_FILES), timeout=3.0)
        api = {f"/repos/{REPO}/contents/ghostty?ref={sha}": {"type": "submodule", "sha": "1" * 40}}
        for idx, path in enumerate(reuse.INPUT_FILES, start=2):
            api[f"/repos/{REPO}/contents/{path}?ref={sha}"] = {"type": "file", "sha": str(idx) * 40}

        def fake_api(path, token):
            barrier.wait()
            return api[path]

        with mock.patch.object(reuse, "local_input_key", return_value=None), \
                mock.patch.object(reuse.download, "api_json", side_effect=fake_api):
            got = reuse.input_key(REPO, sha, "token")
        self.assertEqual(len(got), 64)

    def test_load_trusted_run_jobs_fetches_remaining_pages_concurrently(self):
        import threading
        page_barrier = threading.Barrier(2, timeout=3.0)

        def fake_api(path, token):
            if path.endswith("/runs/9"):
                return run()
            if path.endswith("page=1"):
                return {"total_count": 250, "jobs": [{"id": i} for i in range(100)]}
            if path.endswith("page=2"):
                page_barrier.wait()
                return {"total_count": 250, "jobs": [{"id": 100 + i} for i in range(100)]}
            if path.endswith("page=3"):
                page_barrier.wait()
                return {"total_count": 250, "jobs": [{"id": 200 + i} for i in range(50)]}
            raise AssertionError(path)

        with mock.patch.object(reuse.download, "api_json", side_effect=fake_api):
            jobs = reuse._load_trusted_run_jobs(REPO, 9, "token")
        self.assertEqual(len(jobs), 250)

    def test_macho_archs_reads_prefix_without_read_bytes(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "ghostty"
            path.write_bytes(b"\xcf\xfa\xed\xfe" + struct.pack("<I", 0x0100000C) + b"\0" * 8192)
            with mock.patch.object(Path, "read_bytes", side_effect=AssertionError("must not read whole binary")):
                self.assertEqual(reuse.macho_archs(path), {"arm64"})


class WorkflowTests(unittest.TestCase):
    def test_helper_never_takes_a_hosted_mac_and_skips_compile_on_hit(self):
        jobs = yaml.safe_load(nightly_expand((ROOT / ".github/workflows/nightly.yml").read_text()))["jobs"]
        helper = jobs["build-nightly-ghostty-cli-helper"]
        self.assertIn("resolve-nightly-ghostty-cli-helper", helper["needs"])
        cells = workflow_jobs.runs_on_cells(helper)
        self.assertTrue(cells, "a runs-on matrix nothing resolves, or no runs-on")
        for cell in cells:
            runs_on = cell.split("!= 'manaflow-ai' && 'macos-26' ||", 1)[1]
            self.assertNotIn("macos-15", cell)
            self.assertNotIn("'macos-26'", runs_on)
        for name in ("Key the Ghostty CLI helper cache", "Cache the Ghostty CLI helper",
                     "Build Ghostty CLI helper", "Strip the Ghostty CLI helper", "Upload Ghostty CLI helper"):
            step = next(s for s in helper["steps"] if s.get("name") == name)
            self.assertIn("needs.resolve-nightly-ghostty-cli-helper.outputs.hit != 'true'", step["if"])
        lookup = jobs["resolve-nightly-ghostty-cli-helper"]
        # The build adds only conjuncts to the lookup's gate: !cancelled() and its needs' success, so a timed-out
        # continue-on-error pick-nightly-build-runner cannot skip it (2026-11-12).
        self.assertTrue(helper["if"].endswith(f"&& {lookup['if']}"), helper["if"])
        self.assertTrue(helper["if"].startswith("!cancelled() && "), helper["if"])
        self.assertIn("needs.resolve-nightly-ghostty-cli-helper.result == 'success'", helper["if"])
        # Every step that can fail is a miss, and a hit needs this run's own artifact.
        # The ci-stable overlay stops no job on a token or fetch failure (its own script); workflow_jobs drops it.
        for step in workflow_jobs.without_ci_stable_overlay(lookup["steps"]):
            # The token step runs only on a Mac (runner.os == 'macOS'); this job runs on Linux, so it never runs here.
            if step.get("if") == "runner.os == 'macOS'" and step["name"].startswith("Give git this job's token"):
                continue
            if "Record" not in step["name"]:
                self.assertTrue(step.get("continue-on-error"), step["name"])
                self.assertIn("timeout-minutes", step, step["name"])
        self.assertEqual(lookup["outputs"]["hit"], "${{ steps.upload.outcome == 'success' && 'true' || 'false' }}")

class MainTests(unittest.TestCase):
    """Any failure to ask GitHub is a miss: hit=false in GITHUB_OUTPUT and exit 0, so the helper is built."""

    def run_main(self, error):
        with tempfile.TemporaryDirectory() as temp:
            output = Path(temp) / "out"
            argv = ["reuse", "--build-sha", B, "--archs", "arm64", "--out", str(Path(temp) / "helper")]
            env = {"GITHUB_REPOSITORY": REPO, "GH_TOKEN": "token", "GITHUB_OUTPUT": str(output)}
            with mock.patch.object(sys, "argv", argv), mock.patch.dict(os.environ, env), \
                    mock.patch.object(reuse, "find", side_effect=error), \
                    mock.patch("sys.stdout", new_callable=io.StringIO):
                self.assertIn(reuse.main(), (None, 0))
            return output.read_text()

    def test_an_api_failure_is_a_clean_miss(self):
        for error in (urllib.error.HTTPError("https://api.github.com/x", 403, "rate limited", {}, None),
                      urllib.error.URLError("timed out"), TimeoutError("read timed out"),
                      SystemExit("ghostty is not a submodule at " + B), ValueError("bad json")):
            with self.subTest(error=repr(error)):
                self.assertIn("hit=false\n", self.run_main(error))


if __name__ == "__main__":
    unittest.main()
