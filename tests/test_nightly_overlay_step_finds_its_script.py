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
import re
import runpy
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
SCRIPT = "scripts/ci/nightly-steps/use-local-cmux-infra.sh"


def git(cwd: Path, *args: str) -> str:
    return subprocess.run(["git", *args], cwd=cwd, check=True, capture_output=True, text=True).stdout.strip()


class OverlayStepFindsItsScript(unittest.TestCase):
    def test_local_overlay_runs_without_a_root_checkout(self) -> None:
        # PR #75047 ran a script present in a full checkout but missing from the preflight
        # archive and from the picker's workspace root. Exercise the actual YAML steps.
        jobs = yaml.safe_load(WORKFLOW.read_text())["jobs"]
        sha = git(ROOT, "rev-parse", "HEAD")
        objects = git(ROOT, "rev-parse", "--path-format=absolute", "--git-path", "objects")
        for layout in ("mirror", "sparse", "picker", "signer", "smoke"):
            job = {"picker": "pick-nightly-build-runner", "signer": "pick-nightly-next-signer",
                   "smoke": "nightly-next-one"}.get(
                layout, "runner-preflight")
            steps = jobs[job]["steps"]
            # The signer uses checked-in scripts directly (#79728). Exercise its actual pick before ci-stable.
            if layout == "smoke":
                step = next(s for s in steps if "launch-smoke-gate.sh" in s.get("run", ""))
            elif layout == "signer":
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

                def run(*args, cwd=workspace, stdin=None, timeout=15):
                    result = subprocess.run(args, cwd=cwd, env=env, input=stdin, text=True, capture_output=True, timeout=timeout)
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
                    action = next(s for s in steps if s.get("uses", "").startswith("actions/checkout@")
                                  and (layout != "smoke" or s.get("with", {}).get("path") == ".publish-tooling"))
                    self.assertLess(steps.index(action), steps.index(step))
                    inputs = action["with"]
                    self.assertIn(inputs["ref"], {
                        "${{ github.sha }}",
                        "${{ needs.resolve-nightly-cmux-tui-client.outputs.build_sha }}",
                    })
                    checkout = workspace / inputs.get("path", "")
                    self.assertEqual(checkout, workspace / ".publish-tooling" if layout in ("picker", "signer", "smoke") else workspace)
                    git_fixture_env.init_repo(checkout, env=env)
                    cone = "--no-cone" if str(inputs.get("sparse-checkout-cone-mode")).lower() == "false" else "--cone"
                    run("git", "sparse-checkout", "set", cone, "--stdin", cwd=checkout, stdin=inputs["sparse-checkout"])
                    run("git", "checkout", "-q", "--detach", sha, cwd=checkout)

                if layout == "smoke":
                    self.check_launch_smoke(checkout, env, run, step["run"])
                    continue
                if layout == "signer":
                    self.check_signer(checkout, env, run, step["run"])
                    continue

                script = "nightly_build_runner.py" if layout == "picker" else "nightly_runner_preflight.py"
                target = checkout / "scripts/ci" / script
                if not target.exists():
                    target.parent.mkdir(parents=True, exist_ok=True)
                    target.write_text("# sparse fixture placeholder\n")
                overlay = checkout / SCRIPT
                if not overlay.exists():
                    overlay.parent.mkdir(parents=True, exist_ok=True)
                    overlay.write_text("# sparse fixture placeholder\n")
                original = target.read_bytes()
                command = ("bash", "-eo", "pipefail", "-c", step["run"])
                # The runner starts the step in its working-directory (the picker's .publish-tooling checkout).
                wd = str(step.get("working-directory") or "").replace("${{ github.workspace }}", "").strip("/")
                step_cwd = workspace / wd if wd else workspace
                env["CI_INFRA_PIN"] = "1" * 40
                self.assertTrue((checkout / SCRIPT).is_file(), f"{job} did not stage {SCRIPT}")
                self.assertIn("no local copy", run(*command, cwd=step_cwd))
                self.assertEqual(target.read_bytes(), original)
                del env["CI_INFRA_PIN"]
                # A reused picker workspace can also have a stale copy at the root.
                stale = workspace if layout == "picker" else workspace / "unrelated"
                helper = stale / SCRIPT
                helper.parent.mkdir(parents=True)
                helper.write_text("exit 47\n")
                stale_target = stale / "scripts/ci" / script
                stale_target.write_text("unrelated")
                source = host / "scripts/ci" / script
                source.parent.mkdir(parents=True)
                source.write_text("local overlay")
                run(*command, cwd=step_cwd)
                self.assertEqual(target.read_text(), "local overlay")
                self.assertEqual(stale_target.read_text(), "unrelated")

                # RC uses the same picker subdirectory and a full root checkout in decide.
                env["GITHUB_REF"] = "refs/heads/rc/test"
                if layout != "picker":
                    env["GITHUB_JOB"] = "decide"
                target.write_bytes(original)
                run(*command, cwd=step_cwd)
                self.assertEqual(target.read_text(), "local overlay")
                env.update(GITHUB_JOB=job, GITHUB_REF="refs/heads/nightly-next")

                # A broken or omitted required helper must not silently fall back to a stale copy.
                required = checkout / SCRIPT
                required.write_text("exit 29\n")
                for state in ("broken", "missing"):
                    if state == "missing":
                        required.unlink()
                    result = subprocess.run(command, cwd=step_cwd, env=env, capture_output=True, timeout=10)
                    if "use-local-cmux-infra.sh" in step["run"]:
                        self.assertNotIn(result.returncode, (0, 47), state)
                    else:
                        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                        self.assertEqual(target.read_text(), "local overlay")
                if layout == "picker":
                    # Another ref skips the checkout, so the step is gated on the same ref condition
                    # as the checkout (after stripping the host-mirror fallback guard on actions/checkout).
                    action_if = re.sub(
                        r"\s*&&\s*steps\.mirror-1\.outputs\.served\s*!=\s*'true'$",
                        "",
                        str(action.get("if") or ""),
                    )
                    if action_if.startswith("(") and action_if.endswith(")"):
                        action_if = action_if[1:-1]
                    if step.get("if") is None:
                        self.assertIn("pick-nightly-build-runner:refs/heads/nightly-next", step["run"])
                        self.assertIn("pick-nightly-build-runner:refs/heads/rc/", step["run"])
                    else:
                        self.assertEqual(step.get("if"), action_if)
                        self.assertIn("refs/heads/nightly-next", step["if"])

    def check_launch_smoke(self, checkout, env, run, command):
        # The signer smokes through its own sparse copy before any CI overlay can fill missing files.
        # Use the fresh-home suite's fake bundle, console session and image in place of macOS.
        fixture = runpy.run_path(str(ROOT / "tests/test_fresh_home_launch_smoke.py"))
        root = Path(env["RUNNER_TEMP"])
        ci = checkout / "scripts/ci"
        # The checkout's smoke is cmux's own tracked copy, which can be older or newer than the fixture. One from before
        # the first-workspace check (cmux#86725) passes a launch that shows Home; a later one passes "healthy".
        knows = "class FirstSession" in (ci / "fresh_home_launch_smoke.py").read_text()
        app = fixture["make_app"](root / "mount", "healthy" if knows else "home-first")
        fixture["write_executable"](root / "defaults", fixture["DEFAULTS"])
        (root / "defaults-store").mkdir()
        env.update(CHANNEL_DMG_PREFIX="fixture", STUB_APP=str(app), FAKE_DEFAULTS_DIR=str(root / "defaults-store"),
                   CMUX_FRESH_SMOKE_DEFAULTS_TOOL=str(root / "defaults"), CMUX_FRESH_SMOKE_LOCK_DIR=str(root),
                   CMUX_FRESH_SMOKE_DIAGNOSTIC_DIR=str(root / "diagnostics"), CMUX_FRESH_SMOKE_SKIP_SESSION_CHECK="1",
                   CMUX_FRESH_SMOKE_LAUNCH_TIMES_WAIT="0")
        dmg = Path(env["GITHUB_WORKSPACE"]) / "final-dmg/fixture-arm64.dmg"
        dmg.parent.mkdir()
        dmg.touch()
        (ci / "acpmux_soak.py").write_text('print("fixture soak")\n')
        # Keep the gate's real script path and arms. As on macOS, Python execs the app in place.
        (ci / "frame-pacing").mkdir(parents=True, exist_ok=True)
        (ci / "nightly-steps").mkdir(parents=True, exist_ok=True)
        fixture["write_executable"](ci / "frame-pacing/console-session.sh", """#!PYTHON
import os, sys
from pathlib import Path
assert sys.argv[1:3] == ["python3", "-I"] and sys.argv[4] == "--dmg"
sys.path.insert(0, str(Path(sys.argv[3]).parent))
import fresh_home_launch_smoke as smoke
assert Path(smoke.__file__).samefile(sys.argv[3])
smoke.screenshot = lambda out: None  # A fixture has no desktop to capture.
smoke.self_responsible = lambda argv: [
    sys.executable, "-I", "-S", "-c", "import os,sys; os.execv(sys.argv[1], sys.argv[1:])", *argv]
sys.exit(smoke.main(["--app", os.environ["STUB_APP"], "--seconds", "0", "--seeded-seconds", "0",
                     "--startup-timeout", "10", *sys.argv[6:]]))
""")
        fixture["write_executable"](ci / "nightly-steps/launch-smoke-gate.sh", """#!/usr/bin/env bash
set -euo pipefail
ci="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
out="${RUNNER_TEMP:?}/launch-smoke/attempt-1"
mkdir -p "$out"
"$ci/frame-pacing/console-session.sh" python3 -I "$ci/fresh_home_launch_smoke.py" --dmg "$1" --out "$out" --arms empty,seeded
printf '%s\n' 'launch smoke passed'
""")
        log = run("bash", "-eo", "pipefail", "-c", command, timeout=45)
        self.assertIn("launch smoke passed", log)
        report = json.loads((root / "launch-smoke/attempt-1/report.json").read_text())
        self.assertIsNone(report["screenshot"])
        self.assertEqual(report["arms"]["seeded"]["verdict"], "pass")
        self.assertFalse(Path(report["root"]).exists())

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
        picker = checkout / "scripts/ci/nightly_next_signer_pick.py"
        picker.write_text("""import os
from pathlib import Path

host = "b" if os.environ.get("LOG_MISSING") else "a"
Path(os.environ["GITHUB_OUTPUT"]).write_text(f"host={host}\\n")
if not os.environ.get("LOG_MISSING"):
    print("earlier pick 11 took")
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
