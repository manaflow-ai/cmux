#!/usr/bin/env python3
"""The nightly's cmux-infra overlay step runs its script wherever the job's checkout put it.

cmux#75047 moved the step body into scripts/ci/nightly-steps/use-local-cmux-infra.sh and ran it by its
workspace-root path; runner-preflight (no checkout, five files read from the git mirror) then failed
the NEXT nightly at its first gate (run 49089755841: "No such file or directory").
docs/ci/nightly-workflow-notes/2026-12-13-overlay-step-finds-its-script.md
"""
from __future__ import annotations

import base64
import datetime as dt
import gzip
import json
import os
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

import yaml
# tests/git_fixture_env.py, loaded by path: `python3 -I` puts no script folder on sys.path.
import importlib.util as _git_fixture_importlib  # noqa: E402
from os import path as _git_fixture_path  # noqa: E402
_git_fixture_spec = _git_fixture_importlib.spec_from_file_location(
    "git_fixture_env", _git_fixture_path.join(_git_fixture_path.dirname(_git_fixture_path.abspath(__file__)), "git_fixture_env.py"))
git_fixture_env = _git_fixture_importlib.module_from_spec(_git_fixture_spec)
_git_fixture_spec.loader.exec_module(git_fixture_env)

ROOT = Path(__file__).resolve().parents[1]
WORKFLOW = ROOT / ".github/workflows/nightly.yml"
SCRIPT = "scripts/ci-infra-local-overlay"


def git(cwd: Path, *args: str) -> str:
    return subprocess.run(["git", *args], cwd=cwd, check=True, capture_output=True, text=True).stdout.strip()


class OverlayStepFindsItsScript(unittest.TestCase):
    def test_local_overlay_runs_without_a_root_checkout(self) -> None:
        # PR #75047 ran a script present in a full checkout but missing from the preflight
        # archive and from the picker's workspace root. Exercise the actual YAML steps.
        jobs = yaml.safe_load(WORKFLOW.read_text())["jobs"]
        sha = git(ROOT, "rev-parse", "HEAD")
        objects = git(ROOT, "rev-parse", "--path-format=absolute", "--git-path", "objects")
        for layout in ("mirror", "sparse", "picker", "signer"):
            job = {"picker": "pick-nightly-build-runner", "signer": "pick-nightly-next-signer"}.get(
                layout, "runner-preflight")
            steps = jobs[job]["steps"]
            if layout == "signer":
                step = next(s for s in steps if s.get("id") == "pick")
                self.assertTrue(step.get("continue-on-error"))
            else:
                step = next(s for s in steps if s.get("name", "").startswith("Use local cmux-infra scripts/ci"))
                self.assertFalse(step.get("continue-on-error"))
            with self.subTest(layout=layout), tempfile.TemporaryDirectory() as tmp:
                root = Path(tmp)
                workspace = root / "workspace"
                workspace.mkdir()
                host = root / "host"
                env = git_fixture_env.fixture_env({
                    "PATH": os.environ["PATH"], "HOME": tmp, "RUNNER_TEMP": tmp, "GITHUB_WORKSPACE": str(workspace),
                    "GITHUB_REF": "refs/heads/nightly-next", "GITHUB_REPOSITORY": "manaflow-ai/cmux",
                    "GITHUB_JOB": job, "GITHUB_SHA": sha, "GITHUB_ENV": str(root / "env"), "GITHUB_OUTPUT": str(root / "out"),
                    "CMUX_INFRA_LOCAL_DIR": str(host), "GLAEDA_GIT_MIRROR_DIR": tmp, "RUNNER_TOOL_CACHE": tmp,
                    "GIT_CONFIG_NOSYSTEM": "1", "GIT_ALLOW_PROTOCOL": "file",
                })
                # The fixture reads this checkout's objects, never a remote or the runner's repository.
                env["GIT_ALTERNATE_OBJECT_DIRECTORIES"] = objects

                def run(*args, cwd=workspace, stdin=None):
                    result = subprocess.run(args, cwd=cwd, env=env, input=stdin, text=True, capture_output=True, timeout=15)
                    self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                    return result.stdout

                if layout == "mirror":
                    checkout = workspace
                    git_fixture_env.init_repo(root / "cmux.git", "--bare", cwd=root, env=env)
                    (root / "cmux.git/glaeda-verified").touch()
                    read = next(s for s in steps if s.get("id") == "preflight-src")
                    self.assertLess(steps.index(read), steps.index(step))
                    # Keep a runner's real Linux mirror out of this isolated replay.
                    command = read["run"].replace("/var/lib/cmux-git", '"$RUNNER_TEMP/no-linux-mirror"')
                    self.assertIn("git mirror", run("bash", "-eo", "pipefail", "-c", command))
                    self.assertIn("ok=true", (root / "out").read_text().splitlines())
                else:
                    action = next(s for s in steps if s.get("uses", "").startswith("actions/checkout@"))
                    self.assertLess(steps.index(action), steps.index(step))
                    inputs = action["with"]
                    expected_ref = (
                        "${{ needs.resolve-nightly-cmux-tui-client.outputs.build_sha }}"
                        if layout == "picker"
                        else "${{ github.sha }}"
                    )
                    self.assertEqual(inputs["ref"], expected_ref)
                    checkout = workspace / inputs.get("path", "")
                    self.assertEqual(checkout, workspace / ".publish-tooling" if layout in ("picker", "signer") else workspace)
                    git_fixture_env.init_repo(checkout, env=env)
                    cone = "--no-cone" if str(inputs.get("sparse-checkout-cone-mode")).lower() == "false" else "--cone"
                    run("git", "sparse-checkout", "set", cone, "--stdin", cwd=checkout, stdin=inputs["sparse-checkout"])
                    run("git", "checkout", "-q", "--detach", sha, cwd=checkout)

                if layout == "signer":
                    overlay = next(s for s in steps if s.get("name", "").startswith("Run cmux-infra's CI scripts"))
                    self.assertLess(steps.index(action), steps.index(overlay))
                    self.assertLess(steps.index(overlay), steps.index(step))
                    signer = checkout / "scripts/ci/nightly_next_signer_pick.py"
                    self.assertFalse(signer.exists(), "checkout supplied the moved signer picker")
                    pin = "1" * 40
                    cache = root / "cmux-ci-infra" / pin
                    shutil.copytree(ROOT / "scripts/ci", cache / "scripts/ci")
                    (cache / ".complete").touch()
                    (cache / ".cmux-infra-sha").write_text(pin)
                    git_fixture_env.init_repo(root / "cmux.git", "--bare", cwd=root, env=env)
                    env.update(CI_INFRA_PIN=pin, GITHUB_WORKFLOW_SHA=sha, GITHUB_STEP_SUMMARY=str(root / "summary"))
                    run("bash", "-eo", "pipefail", "-c", overlay["run"])
                    self.assertTrue(signer.is_file())
                    self.check_signer(checkout, env, run, step["run"])
                    continue

                script = "nightly_build_runner.py" if layout == "picker" else "nightly_runner_preflight.py"
                target = checkout / "scripts/ci" / script
                command = ("bash", "-eo", "pipefail", "-c", step["run"])
                env["CI_INFRA_PIN"] = "1" * 40
                self.assertTrue((checkout / SCRIPT).is_file(), f"{job} did not stage {SCRIPT}")
                self.assertIn("no local copy", run(*command))
                self.assertFalse(target.exists(), "checkout supplied the moved CI script")
                del env["CI_INFRA_PIN"]
                # A reused picker workspace can also have a stale copy at the root.
                stale = workspace if layout == "picker" else workspace / "unrelated"
                helper = stale / SCRIPT
                helper.parent.mkdir(parents=True)
                helper.write_text("exit 47\n")
                stale_target = stale / "scripts/ci" / script
                stale_target.parent.mkdir(parents=True)
                stale_target.write_text("unrelated")
                source = host / "scripts/ci" / script
                source.parent.mkdir(parents=True)
                source.write_text("local overlay")
                run(*command)
                self.assertEqual(target.read_text(), "local overlay")
                self.assertEqual(stale_target.read_text(), "unrelated")

                # RC uses the same picker subdirectory and a full root checkout in decide.
                env["GITHUB_REF"] = "refs/heads/rc/test"
                if layout != "picker":
                    env["GITHUB_JOB"] = "decide"
                target.unlink()
                run(*command)
                self.assertEqual(target.read_text(), "local overlay")
                env.update(GITHUB_JOB=job, GITHUB_REF="refs/heads/nightly-next")

                # A broken or omitted required helper must not silently fall back to a stale copy.
                required = checkout / SCRIPT
                required.write_text("exit 29\n")
                for state in ("broken", "missing"):
                    if state == "missing":
                        required.unlink()
                    result = subprocess.run(command, cwd=workspace, env=env, capture_output=True, timeout=10)
                    self.assertNotIn(result.returncode, (0, 47), state)
                if layout == "picker":
                    env["GITHUB_REF"] = "refs/heads/main"  # This ref intentionally skips checkout.
                    run(*command)

    def check_signer(self, checkout, env, run, command):
        # Earlier pick B has finished, but its build is not listed. Replaying on the newer
        # census gives it A instead and wrongly queues this build on B (run 49109905917).
        label = "glaeda-trusted-next-signing"
        runners = [{"id": i, "name": name, "os": "macOS", "status": "online", "busy": False,
                    "labels": [{"name": label}, {"name": "glaeda-runner-" + name}]}
                   for i, name in enumerate(("a-glaeda", "b-glaeda"), 1)]
        census = {"schema": "runner-state/v1", "repository": env["GITHUB_REPOSITORY"], "complete": True,
                  "generated_at": dt.datetime.now(dt.timezone.utc).isoformat(), "repository_runners": runners,
                  "runner_groups": {"glaeda-minis": []}, "scale_sets": {}}
        env.update(SPARE_READ_TOKEN="spare", GITHUB_TOKEN="fixture", GITHUB_RUN_ID="2", NIGHTLY_NEXT_SIGNER_ORDER="a,b",
                   CI_RUNNER_STATE=base64.b64encode(gzip.compress(json.dumps(census).encode())).decode())
        # Only the transport is a fixture. Run the workflow's own command and sparse helper.
        transport = checkout / "scripts/ci/deadline_http.py"
        self.assertTrue(transport.is_file())
        with transport.open("a") as file:
            file.write("""
def request(req, timeout, **kwargs):
    import json, os
    path = req.full_url.split("?")[0]
    if path.endswith("/actions/jobs/11/logs"):
        assert "Authorization" not in req.headers and kwargs["follow_redirects"]
        assert kwargs["max_bytes"] == 4_000_000 and timeout <= 10
        if req.get_header("Authorization") == "Bearer spare":
            return 403, b"forbidden", {}
        assert req.get_header("Authorization") == "Bearer fixture"
        if os.environ.get("LOG_MISSING"):
            return 404, b"missing", {}
        return 200, b'nightly-next signer: host=b pin=["glaeda-trusted-next-signing","glaeda-runner-b-glaeda"]', {}
    if path.endswith("/nightly.yml/runs"):
        data = {"workflow_runs": [{"id": 1, "head_branch": "nightly-next", "event": "push", "status": "in_progress"}]}
    else:
        earlier = path.endswith("/runs/1/jobs")
        data = {"jobs": [{"id": 11 if earlier else 12, "name": "pick-nightly-next-signer",
                          "started_at": "2026-12-13T12:00:00Z", "status": "completed" if earlier else "in_progress"}]}
    return 200, json.dumps(data).encode(), {}
""")
        # A stale root checkout must never win over the sparse checkout.
        stale = Path(env["GITHUB_WORKSPACE"]) / "scripts/ci/nightly_next_signer_pick.py"
        stale.parent.mkdir(parents=True)
        stale.write_text("raise SystemExit(47)")
        output = Path(env["GITHUB_OUTPUT"])
        for missing, host in (("", "a"), ("1", "b")):
            env["LOG_MISSING"] = missing
            output.write_text("")
            log = run("bash", "-eo", "pipefail", "-c", command)
            self.assertIn(f"host={host}", output.read_text().splitlines(), log)
            self.assertEqual("earlier pick 11 took" in log, not missing, log)


if __name__ == "__main__":
    unittest.main()
