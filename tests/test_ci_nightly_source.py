#!/usr/bin/env python3
"""Nightly jobs check the build ref out from this run's pack, not from github.com (scripts/ci/nightly-source.sh).

Leo: "are nightlies not publishin? where the priority?" and "can you help us on the nightlies :o". Run
46101546346 fetched the build ref from github.com in prepare (after the fleet shim's 90 s mirror wait),
in signing and in the signed-nightly verify. resolve-nightly-cmux-tui-client now packs the build
commit once; every job that checks the build ref out unpacks it first and runs actions/checkout only
when that failed. This test holds

  (a) pack then unpack gives a sparse, shallow checkout of the commit with no network, into an empty
      workspace and into a reused one that already holds the history (which stays unshallow);
  (b) a bad pack fails without leaving a sparse setting for the fallback checkout;
  (c) every nightly.yml actions/checkout of the build ref without submodules sits right after the
      unpack step and is skipped when it succeeded, and resolve uploads the pack under the name the
      jobs download. The recursive-submodule checkouts (the app builds) still fetch through the shim.
"""
from __future__ import annotations

import os
import signal
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path

import yaml

_YAML_SAFE_LOADER = getattr(yaml, "CSafeLoader", yaml.SafeLoader)


def _safe_load_yaml(stream):
    return yaml.load(stream, Loader=_YAML_SAFE_LOADER)
# tests/git_fixture_env.py, loaded by path: `python3 -I` puts no script folder on sys.path.
import importlib.util as _git_fixture_importlib  # noqa: E402
from os import path as _git_fixture_path  # noqa: E402
_git_fixture_spec = _git_fixture_importlib.spec_from_file_location(
    "git_fixture_env", _git_fixture_path.join(_git_fixture_path.dirname(_git_fixture_path.abspath(__file__)), "git_fixture_env.py"))
git_fixture_env = _git_fixture_importlib.module_from_spec(_git_fixture_spec)
_git_fixture_spec.loader.exec_module(git_fixture_env)

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts/ci/nightly-source.sh"
WORKFLOW = ROOT / ".github/workflows/nightly.yml"
BUILD_SHA = "needs.resolve-nightly-cmux-tui-client.outputs.build_sha"
SOURCE_ARTIFACT = "needs.resolve-nightly-cmux-tui-client.outputs.source_artifact"


def git(cwd: Path, *args: str) -> str:
    return subprocess.run(["git", *args], cwd=cwd, check=True, capture_output=True, text=True).stdout.strip()


MIRROR_MODE = "mirror()" in SCRIPT.read_text()
MIRROR_DELTA = "refs/nightly-mirror/" in SCRIPT.read_text()

class PackUnpack(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = Path(tempfile.mkdtemp())
        src = self.tmp / "src"
        src.mkdir()
        git(src, "init", "-q")
        for rel, body in {"README": "1", "cmux-next-ios/verify/big.png": "media",
                          "cmux-next-ios/app/a.swift": "app", "a/b/sp ace.txt": "x"}.items():
            (src / rel).parent.mkdir(parents=True, exist_ok=True)
            (src / rel).write_text(body)
        git(src, "add", "-A")
        git(src, "-c", "user.email=t@t", "-c", "user.name=t", "commit", "-qm", "one")
        (src / "README").write_text("2")
        git(src, "-c", "user.email=t@t", "-c", "user.name=t", "commit", "-qam", "two")
        self.src, self.sha = src, git(src, "rev-parse", "HEAD")

    def run_script(
        self, *args: str, workspace: Path, out: Path | None = None, extra_env: dict[str, str] | None = None
    ) -> subprocess.CompletedProcess:
        env = {**os.environ, "GITHUB_WORKSPACE": str(workspace), "GIT_NO_LAZY_FETCH": "1",
               "GITHUB_SERVER_URL": "https://example.invalid", "GITHUB_REPOSITORY": "o/r"}
        if extra_env:
            env.update(extra_env)
        env.pop("GITHUB_OUTPUT", None)
        if out:
            env["GITHUB_OUTPUT"] = str(out)
        return subprocess.run(["bash", *args], env=env, capture_output=True, text=True)

    def pack(self, name: str) -> Path:
        out = self.tmp / name
        done = self.run_script(str(SCRIPT), "pack", self.sha, str(out), workspace=self.src)
        self.assertEqual(done.returncode, 0, done.stderr)
        return out

    def files(self, ws: Path) -> set[str]:
        return {str(p.relative_to(ws)) for p in ws.rglob("*") if p.is_file() and ".git" not in p.parts}

    def test_unpack_into_an_empty_workspace(self) -> None:
        pack, ws, out = self.pack("p1"), self.tmp / "ws", self.tmp / "out"
        done = self.run_script(str(pack / "unpack.sh"), "unpack", self.sha, str(pack), workspace=ws, out=out)
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertIn("github.com git fetches this job: 0", done.stdout)
        self.assertEqual(out.read_text().strip(), "ok=true")
        self.assertEqual(git(ws, "rev-parse", "HEAD"), self.sha)
        self.assertEqual(self.files(ws), {"README", "cmux-next-ios/app/a.swift", "a/b/sp ace.txt"})
        self.assertEqual((ws / ".git/shallow").read_text().split(), [self.sha])
        self.assertEqual(git(ws, "status", "--porcelain"), "")
        self.assertFalse(pack.exists(), "the unpacked pack is removed")

    def test_unpack_into_a_reused_workspace_keeps_its_history(self) -> None:
        pack, ws = self.pack("p2"), self.tmp / "ws2"
        subprocess.run(["git", "clone", "-q", str(self.src), str(ws)], check=True)
        (ws / "left-over").write_text("x")
        done = self.run_script(str(pack / "unpack.sh"), "unpack", self.sha, str(pack), workspace=ws)
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertFalse((ws / ".git/shallow").exists())
        self.assertNotIn("left-over", self.files(ws))
        self.assertEqual(git(ws, "remote", "get-url", "origin"), "https://example.invalid/o/r")

    def test_a_bad_pack_fails_and_leaves_no_sparse_setting(self) -> None:
        pack, ws, out = self.pack("p3"), self.tmp / "ws3", self.tmp / "out3"
        (pack / "source.pack").write_bytes(b"not a pack")
        done = self.run_script(str(pack / "unpack.sh"), "unpack", self.sha, str(pack), workspace=ws, out=out)
        self.assertNotEqual(done.returncode, 0)
        self.assertFalse(out.exists() and "ok=true" in out.read_text())
        self.assertEqual(subprocess.run(["git", "config", "core.sparseCheckout"], cwd=ws).returncode, 1)
        self.assertFalse((ws / ".git").exists(), "the .git the failed unpack made is removed")

    def test_a_bad_pack_in_a_reused_workspace_leaves_no_partial_clone_setting(self) -> None:
        pack, ws = self.pack("p4"), self.tmp / "ws4"
        subprocess.run(["git", "clone", "-q", str(self.src), str(ws)], check=True)
        (pack / "source.pack").write_bytes(b"not a pack")
        done = self.run_script(str(pack / "unpack.sh"), "unpack", self.sha, str(pack), workspace=ws)
        self.assertNotEqual(done.returncode, 0)
        self.assertTrue((ws / ".git").is_dir(), "a reused workspace keeps its history")
        for key in ("core.sparseCheckout", "extensions.partialClone", "remote.origin.promisor",
                    "remote.origin.partialclonefilter"):
            self.assertEqual(subprocess.run(["git", "config", key], cwd=ws).returncode, 1, key)

    def test_an_unpack_stopped_by_its_timeout_undoes_itself(self) -> None:
        # The runner stops a step past timeout-minutes with SIGINT then SIGTERM to its process group;
        # nightly 47451759537's unpack was stopped in index-pack and left a partial clone behind.
        pack, ws = self.pack("p5"), self.tmp / "ws5"
        shim, started = self.tmp / "bin", self.tmp / "index-pack-started"
        shim.mkdir()
        real = subprocess.run(["bash", "-c", "command -v git"], capture_output=True, text=True).stdout.strip()
        (shim / "git").write_text(f'''#!/usr/bin/env bash
if [[ "${{1:-}}" == index-pack ]]; then touch "{started}"; exec sleep 60; fi
exec "{real}" "$@"
''')
        (shim / "git").chmod(0o755)
        env = {**os.environ, "GITHUB_WORKSPACE": str(ws), "GIT_NO_LAZY_FETCH": "1",
               "GITHUB_SERVER_URL": "https://example.invalid", "GITHUB_REPOSITORY": "o/r",
               "PATH": f"{shim}:{os.environ['PATH']}"}
        env.pop("GITHUB_OUTPUT", None)
        proc = subprocess.Popen(["bash", str(pack / "unpack.sh"), "unpack", self.sha, str(pack)], env=env,
                                stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, start_new_session=True)
        try:
            for _ in range(200):
                if started.exists():
                    break
                if proc.poll() is not None:
                    break
                time.sleep(0.05)
            self.assertTrue(started.exists(), "the unpack reached index-pack")
            os.killpg(proc.pid, signal.SIGTERM)
            out, _ = proc.communicate(timeout=20)
        finally:
            if proc.poll() is None:
                os.killpg(proc.pid, signal.SIGKILL)
        self.assertNotEqual(proc.returncode, 0)
        self.assertIn("undoing the unpack", out)
        self.assertFalse((ws / ".git").exists(), "the stopped unpack removes the .git it made")

    # The mirror mode lives in cmux-infra (cmux-infra#6126, RFD 0284); cmux's pinned CI copy gets it with the next
    # ci-stable sync. Until then the nightly step finds no mode and the download serves the source.
    @unittest.skipUnless(MIRROR_MODE, "this scripts/ci/nightly-source.sh has no mirror mode yet (cmux-infra sync pending)")
    def test_mirror_checkout_borrows_the_mirror_and_matches_the_unpack(self) -> None:
        mirror = self.tmp / "mirror.git"
        subprocess.run(["git", "clone", "-q", "--bare", str(self.src), str(mirror)], check=True)
        pack, ws_pack, ws, out = self.pack("p5"), self.tmp / "ws5p", self.tmp / "ws5", self.tmp / "out5"
        self.assertEqual(self.run_script(str(pack / "unpack.sh"), "unpack", self.sha, str(pack), workspace=ws_pack).returncode, 0)
        done = self.run_script(str(SCRIPT), "mirror", self.sha, str(mirror), workspace=ws, out=out)
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertIn("github.com git fetches this job: 0", done.stdout)
        self.assertEqual(out.read_text().strip(), "ok=true")
        self.assertEqual(git(ws, "rev-parse", "HEAD"), self.sha)
        self.assertEqual(self.files(ws), self.files(ws_pack))
        self.assertEqual((ws / ".git/objects/info/alternates").read_text().split(), [f"{mirror}/objects"])
        self.assertEqual(git(ws, "status", "--porcelain"), "")

    # The mirror mode lives in cmux-infra (cmux-infra#6126, RFD 0284); cmux's pinned CI copy gets it with the next
    # ci-stable sync. Until then the nightly step finds no mode and the download serves the source.
    @unittest.skipUnless(MIRROR_MODE, "this scripts/ci/nightly-source.sh has no mirror mode yet (cmux-infra sync pending)")
    def test_mirror_without_the_commit_leaves_nothing(self) -> None:
        mirror, ws, out = self.tmp / "empty.git", self.tmp / "ws6", self.tmp / "out6"
        subprocess.run(["git", "init", "-q", "--bare", str(mirror)], check=True)
        done = self.run_script(str(SCRIPT), "mirror", self.sha, str(mirror), workspace=ws, out=out)
        self.assertNotEqual(done.returncode, 0)
        self.assertFalse(out.exists())
        self.assertFalse((ws / ".git").exists())

    @unittest.skipUnless(MIRROR_DELTA, "delta-fetch mirror mode lands via CI overlay sync")
    def test_mirror_fetches_only_delta_when_mirror_has_history_but_lacks_commit(self) -> None:
        # Mirror holds base history (with a large unchanged blob); a newer commit (e.g. rc/*) is pushed to origin.
        base_repo = self.tmp / "base_repo"
        base_repo.mkdir()
        git(base_repo, "init", "-q")
        big_payload = "B" * 200_000
        for rel, body in {
            "README": "base",
            "big.bin": big_payload,
            "cmux-next-ios/verify/big.png": "media",
            "cmux-next-ios/app/a.swift": "app",
        }.items():
            (base_repo / rel).parent.mkdir(parents=True, exist_ok=True)
            (base_repo / rel).write_text(body)
        git(base_repo, "add", "-A")
        git(base_repo, "-c", "user.email=t@t", "-c", "user.name=t", "commit", "-qm", "base")
        base_blob = git(base_repo, "rev-parse", "HEAD:big.bin")

        mirror = self.tmp / "mirror-behind.git"
        subprocess.run(["git", "clone", "-q", "--bare", str(base_repo), str(mirror)], check=True)

        # Advance base_repo with a tiny RC commit not present in the mirror, and push to bare origin.
        (base_repo / "README").write_text("rc-tip")
        git(base_repo, "-c", "user.email=t@t", "-c", "user.name=t", "commit", "-qam", "rc-tip")
        rc_sha = git(base_repo, "rev-parse", "HEAD")

        origin = self.tmp / "origin.git"
        subprocess.run(["git", "clone", "-q", "--bare", str(base_repo), str(origin)], check=True)
        git(origin, "config", "uploadpack.allowAnySHA1InWant", "true")
        git(origin, "config", "uploadpack.allowReachableSHA1InWant", "true")

        ws, out = self.tmp / "ws_delta", self.tmp / "out_delta"
        done = self.run_script(
            str(SCRIPT), "mirror", rc_sha, str(mirror),
            workspace=ws, out=out,
            extra_env={"GITHUB_SERVER_URL": f"file://{self.tmp}", "GITHUB_REPOSITORY": "origin.git"},
        )
        self.assertEqual(done.returncode, 0, f"stdout={done.stdout}\nstderr={done.stderr}")
        self.assertEqual(out.read_text().strip(), "ok=true")
        self.assertIn("github.com git fetches this job: 1 (incremental delta over host git mirror)", done.stdout)
        self.assertEqual(git(ws, "rev-parse", "HEAD"), rc_sha)
        self.assertEqual((ws / "README").read_text(), "rc-tip")
        self.assertEqual(self.files(ws), {"README", "big.bin", "cmux-next-ios/app/a.swift"})
        self.assertEqual((ws / ".git/objects/info/alternates").read_text().split(), [f"{mirror}/objects"])
        self.assertEqual(git(ws, "status", "--porcelain"), "")
        # Confirm big.bin came from the borrowed mirror, NOT re-transferred into ws/.git/objects.
        local_objs = subprocess.run(
            ["git", "rev-list", "--objects", "--all"],
            cwd=ws, check=True, capture_output=True, text=True,
        )
        self.assertIn(base_blob, local_objs.stdout)
        local_store_bytes = sum(f.stat().st_size for f in (ws / ".git/objects").rglob("*") if f.is_file() and f.name != "alternates")
        self.assertLess(local_store_bytes, 50_000, f"delta fetch copied base history ({local_store_bytes} bytes)")

    @unittest.skipUnless(MIRROR_DELTA, "delta-fetch mirror mode lands via CI overlay sync")
    def test_mirror_delta_fetch_failure_cleans_up(self) -> None:
        mirror = self.tmp / "mirror-offline.git"
        subprocess.run(["git", "clone", "-q", "--bare", str(self.src), str(mirror)], check=True)
        (self.src / "README").write_text("unmirrored")
        git(self.src, "-c", "user.email=t@t", "-c", "user.name=t", "commit", "-qam", "three")
        missing_sha = git(self.src, "rev-parse", "HEAD")

        ws, out = self.tmp / "ws_offline", self.tmp / "out_offline"
        done = self.run_script(
            str(SCRIPT), "mirror", missing_sha, str(mirror),
            workspace=ws, out=out,
            extra_env={"GITHUB_SERVER_URL": f"file://{self.tmp}/no-such-origin", "GITHUB_REPOSITORY": "missing.git"},
        )
        self.assertNotEqual(done.returncode, 0)
        self.assertFalse(out.exists())
        self.assertFalse((ws / ".git").exists())


class Wiring(unittest.TestCase):
    def test_every_build_ref_checkout_follows_the_unpack(self) -> None:
        jobs = _safe_load_yaml(WORKFLOW.read_text())["jobs"]
        consumers = 0
        for job_id, job in jobs.items():
            steps = job.get("steps") or []
            guarded: set[str] = set()  # ids of build-ref checkouts that follow the unpack
            primary = None
            for i, step in enumerate(steps):
                uses = str(step.get("uses") or "")
                ref = str((step.get("with") or {}).get("ref") or "")
                if not (uses.startswith("actions/checkout@") and BUILD_SHA in ref):
                    continue
                if str((step.get("with") or {}).get("submodules")) == "recursive":
                    continue  # the app builds also need every submodule; the fleet shim serves those
                # A retry of a guarded checkout runs only when that one failed, so only when the unpack did not.
                retry_of = next((g for g in guarded if str(step.get("if")) == f"steps.{g}.outcome == 'failure'"), None)
                if retry_of:
                    with self.subTest(job=job_id):
                        primary_index, primary_id = primary or (-1, None)
                        self.assertGreater(i, primary_index)
                        self.assertTrue(primary_id)
                        self.assertIn(f"steps.{primary_id}.outcome == 'failure'", str(step.get("if") or ""))
                    continue
                if step.get("id"):
                    guarded.add(step["id"])
                consumers += 1
                before = steps[:i]
                with self.subTest(job=job_id):
                    condition = str(step.get("if") or "")
                    if primary is None:
                        before = steps[:i]
                        self.assertEqual(before[-1].get("id"), "nightly-source")
                        self.assertEqual(before[-2].get("id"), "nightly-source-get")
                        # mirror, then the two downloads, then the unpack, in a row before the checkout; a served
                        # mirror skips the downloads.
                        self.assertEqual([s.get("id") for s in before[-4:-2]],
                                         ["nightly-source-mirror", "nightly-source-get-first"])
                        self.assertIn("steps.nightly-source-mirror.outputs.ok != 'true'", str(before[-3].get("if")))
                        self.assertIn("steps.nightly-source.outputs.ok != 'true'", condition)
                        primary = (i, step.get("id"))
                    else:
                        primary_index, primary_id = primary
                        self.assertGreater(i, primary_index)
                        self.assertTrue(primary_id)
                        self.assertIn(f"steps.{primary_id}.outcome == 'failure'", condition)
        self.assertGreaterEqual(consumers, 9)
        resolve = jobs["resolve-nightly-cmux-tui-client"]["steps"]
        upload = next(s for s in resolve if s.get("name") == "Upload the build source")
        self.assertEqual(upload["with"]["name"], "${{ steps.source-name.outputs.name }}")
        download = next(s for s in jobs["verify-signed-nightly"]["steps"] if s.get("id") == "nightly-source-get")
        self.assertEqual(download["with"]["name"], f"${{{{ {SOURCE_ARTIFACT} }}}}")

    def test_download_and_upload_share_one_name(self) -> None:
        # Nightly 48296630961: the pack was skipped (already published) but every consumer asked for
        # nightly-source-<build_sha> anyway: "Artifact not found for name: nightly-source-c2dc35d7...".
        jobs = _safe_load_yaml(WORKFLOW.read_text())["jobs"]
        resolve = jobs["resolve-nightly-cmux-tui-client"]
        steps = {s.get("id"): s for s in resolve["steps"] if s.get("id")}
        self.assertEqual(steps["source-upload"]["with"]["name"], "${{ steps.source-name.outputs.name }}")
        self.assertEqual(steps["source-name"]["if"], "steps.source-pack.outcome == 'success'")
        self.assertEqual(resolve["outputs"]["source_artifact"],
                         "${{ steps.source-upload.outcome == 'success' && steps.source-name.outputs.name || '' }}")
        downloads = 0
        for job_id, job in jobs.items():
            for step in job.get("steps") or []:
                if step.get("id") != "nightly-source-get":
                    continue
                downloads += 1
                with self.subTest(job=job_id):
                    self.assertIn("resolve-nightly-cmux-tui-client", job.get("needs") or [])
                    self.assertEqual(step["with"]["name"], f"${{{{ {SOURCE_ARTIFACT} }}}}")
                    self.assertIn(f"{SOURCE_ARTIFACT} != ''", str(step.get("if")))
        self.assertGreaterEqual(downloads, 9)

    def test_scripts_jobs_read_this_runs_scripts_before_any_checkout(self) -> None:
        # Run 46142021653: retry-nightly-next and report-nightly-failure fetched scripts/ci from github.com
        # (the mirror lacked the head 43 min after its push); runner-preflight fetched its three files.
        jobs = _safe_load_yaml(WORKFLOW.read_text())["jobs"]
        resolve = jobs["resolve-nightly-cmux-tui-client"]["steps"]
        upload = next(s for s in resolve if s.get("name") == "Upload this workflow commit's scripts")
        self.assertEqual(upload["with"]["name"], "nightly-scripts-${{ github.sha }}")
        for job_id in ("retry-nightly-next", "report-nightly-failure"):
            steps = jobs[job_id]["steps"]
            ids = [s.get("id") for s in steps]
            with self.subTest(job=job_id):
                self.assertIn("run-scripts-get", ids)
                get = steps[ids.index("run-scripts-get")]
                self.assertEqual(get["with"]["name"], "nightly-scripts-${{ github.sha }}")
                for i, step in enumerate(steps):
                    if str(step.get("uses") or "").startswith("actions/checkout@"):
                        self.assertLess(ids.index("run-scripts"), i)
                        self.assertIn("steps.run-scripts.outputs.ok != 'true'", str(step.get("if")))
        pre = jobs["runner-preflight"]["steps"]
        ids = [s.get("id") for s in pre]
        checkout = next(s for s in pre if str(s.get("uses") or "").startswith("actions/checkout@"))
        self.assertLess(ids.index("preflight-src"), pre.index(checkout))
        self.assertIn("steps.preflight-src.outputs.ok != 'true'", str(checkout.get("if")))

    def test_the_mirror_step_is_not_gated_on_the_workflow_commit(self) -> None:
        # The pre-#75080 shortcut set CMUX_SRC_LOCAL=1 when the host mirror held GITHUB_SHA (the workflow
        # commit), and that switched the mirror step off, though the build SHA can differ (RC, resume).
        text = WORKFLOW.read_text()
        self.assertNotIn("CMUX_SRC_LOCAL", text)
        steps = [s for job in _safe_load_yaml(text)["jobs"].values() for s in job.get("steps") or []]
        gates = [str(s.get("if")) for s in steps if s.get("id") in ("nightly-source-mirror", "nightly-source-get-first")]
        self.assertTrue(gates)
        for gate in gates:
            self.assertNotIn("GITHUB_SHA", gate)
            self.assertNotIn("github.sha", gate)

    def test_chief_key_fetches_only_a_missing_commit(self) -> None:
        text = (ROOT / "scripts/ci/nightly-steps/chief-input-key.sh").read_text()
        # The fetch goes through net-retry.sh since #46050; it still runs only when the commit is missing.
        self.assertRegex(text, r'git cat-file -e "\$BUILD_SHA\^\{commit\}" 2>/dev/null \|\| [^\n]*\bnet-retry\.sh" -- git fetch ')


    def test_mirror_step_falls_back_to_branch_tips_to_read_script(self) -> None:
        jobs = _safe_load_yaml(WORKFLOW.read_text())["jobs"]
        steps = [s for job in jobs.values() for s in job.get("steps") or [] if s.get("id") == "nightly-source-mirror"]
        self.assertTrue(steps)
        run = str(steps[0].get("run") or "")
        self.assertIn('for at in "$SELF_SHA" "$SHA" feat-cmux-next main HEAD;', run)


if __name__ == "__main__":
    unittest.main(verbosity=1)
