#!/usr/bin/env python3
"""RC no-cancel concurrency, redundant-only guard, and zero-network early gates in nightly.yml.

2026-12-11: rc/v2.0.0 push run 48751133849 was fake-cancelled because nightly-handoff-gate had
timeout-minutes: 2 while running actions/checkout and *ci-infra-scripts (network git fetch / codeload).
This test verifies:
  1. Early gates (nightly-handoff-gate, runner-preflight, decide, pick-nightly-build-runner) never use
     the network-fetching *ci-infra-scripts step and have timeouts >= 10 min.
  2. nightly-handoff-gate runs with zero network (local mirror or inline fallback), passes on rc/**,
     and fails loudly (exit 1 + ::error::) on publication-capable main events without handoff.
  3. &ci-infra-scripts-local overlays from host install, local tool-cache, or local git mirror with
     zero network calls, and falls back non-blockingly to in-tree scripts/ci when none is present.
  4. nightly.yml gives every rc/**, rc-dry/**, and rc_dry=intel run a unique per-run concurrency group
     so newer pushes never displace or cancel pending RC runs.
  5. decide's rc-redundant step skips ONLY when another push run for the exact same branch+SHA is
     already active (with lower run id) or succeeded, never for a different SHA or failed/cancelled run,
     and fails open when the API is unread.
  6. ci-pr-superseded-cancel.yml skips rc/** and rc-dry/** PR head refs.
"""
from __future__ import annotations

import json
import os
import re
import subprocess
import tempfile
import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
NIGHTLY = ROOT / ".github/workflows/nightly.yml"
PR_CANCEL = ROOT / ".github/workflows/ci-pr-superseded-cancel.yml"
SHA_A = "a" * 40
SHA_B = "b" * 40
INFRA_SHA = "d" * 40


def load_nightly() -> dict:
    return yaml.safe_load(NIGHTLY.read_text(encoding="utf-8"))


def handoff_job(doc: dict) -> dict:
    caller = doc["jobs"]["nightly-handoff-gate"]
    assert caller["uses"] == "./.github/workflows/nightly-classic-handoff.yml", caller
    assert caller["permissions"] == {} and "secrets" not in caller, caller
    callee = yaml.safe_load((ROOT / caller["uses"][2:]).read_text(encoding="utf-8"))
    trigger = callee.get("on", callee.get(True))
    assert set(trigger) == {"workflow_call"}, trigger
    inputs = trigger["workflow_call"]["inputs"]
    assert set(inputs) == set(caller["with"]), (inputs, caller)
    assert all(spec == {"type": "string", "required": True} for spec in inputs.values()), inputs
    for key, flag in (("nightly_build_only", "build_only"), ("nightly_seed_only", "seed_only"), ("nightly_fast", "fast")):
        assert caller["with"][key] == "${{ inputs." + flag + " && 'true' || 'false' }}", caller
    assert caller["with"]["runner_label"] == doc["jobs"]["pick-nightly-build-runner"]["runs-on"], caller
    job = callee["jobs"]["nightly-handoff-gate"]
    assert job["runs-on"] == "${{ inputs.runner_label }}" and job["permissions"] == {}, job
    return job


def git(cwd: Path, *args: str) -> str:
    return subprocess.run(["git", *args], cwd=cwd, check=True, capture_output=True, text=True).stdout.strip()


class EarlyGatesZeroNetwork(unittest.TestCase):
    EARLY_GATES = ("nightly-handoff-gate", "runner-preflight", "decide", "pick-nightly-build-runner")

    def test_early_gates_have_no_network_overlay_and_adequate_timeouts(self) -> None:
        doc = load_nightly()
        for name in self.EARLY_GATES:
            job = handoff_job(doc) if name == "nightly-handoff-gate" else doc["jobs"][name]
            timeout = int(re.search(r"\d+", str(job["timeout-minutes"])).group(0))
            self.assertGreaterEqual(timeout, 10, f"{name} timeout {timeout} < 10")
            for step in job.get("steps") or []:
                step_name = str(step.get("name", ""))
                self.assertFalse(
                    step_name.startswith("Run cmux-infra's CI scripts"),
                    f"{name} must not run the network-fetching *ci-infra-scripts step",
                )
        handoff = handoff_job(doc)
        self.assertEqual(
            [s.get("uses", "") for s in handoff["steps"] if "actions/checkout" in str(s.get("uses", ""))],
            [],
            "nightly-handoff-gate must not depend on actions/checkout",
        )

    def test_handoff_gate_passes_rc_and_fails_loudly_on_main_without_network(self) -> None:
        doc = load_nightly()
        script = handoff_job(doc)["steps"][0]["run"]
        with tempfile.TemporaryDirectory() as tmp:
            # Point mirror at a nonexistent path so the inline zero-network fallback runs.
            base_env = {
                **os.environ,
                "GLAEDA_GIT_MIRROR_DIR": str(Path(tmp) / "no-mirror"),
                "GITHUB_REPOSITORY": "manaflow-ai/cmux",
                "GITHUB_SHA": SHA_A,
                "CLASSIC_NIGHTLY_HANDOFF": "",
                "NIGHTLY_SCHEDULE": "",
                "NIGHTLY_BUILD_ONLY": "false",
                "NIGHTLY_SEED_ONLY": "false",
                "NIGHTLY_FAST": "false",
            }
            rc = subprocess.run(
                ["bash", "-c", script],
                env={**base_env, "GITHUB_REF": "refs/heads/rc/v2.0.0", "GITHUB_EVENT_NAME": "push"},
                capture_output=True, text=True, check=False,
            )
            self.assertEqual(rc.returncode, 0, rc.stdout + rc.stderr)
            blocked = subprocess.run(
                ["bash", "-c", script],
                env={**base_env, "GITHUB_REF": "refs/heads/main", "GITHUB_EVENT_NAME": "push"},
                capture_output=True, text=True, check=False,
            )
            self.assertEqual(blocked.returncode, 1, blocked.stdout + blocked.stderr)
            self.assertIn("::error title=Classic NIGHTLY handoff required::", blocked.stdout)
            allowed = subprocess.run(
                ["bash", "-c", script],
                env={**base_env, "GITHUB_REF": "refs/heads/main", "GITHUB_EVENT_NAME": "push",
                     "CLASSIC_NIGHTLY_HANDOFF": "1"},
                capture_output=True, text=True, check=False,
            )
            self.assertEqual(allowed.returncode, 0, allowed.stdout + allowed.stderr)

    def test_local_overlay_uses_host_cache_mirror_or_intree_with_zero_network(self) -> None:
        doc = load_nightly()
        local_step = next(
            s for s in doc["jobs"]["runner-preflight"]["steps"]
            if str(s.get("name", "")).startswith("Use local cmux-infra scripts/ci")
        )
        script = local_step["run"]
        self.assertNotRegex(script, r"\bgit\b.*\b(fetch|ls-remote)\b|codeload\.github\.com|\bcurl\b")

        with tempfile.TemporaryDirectory() as tmp_s:
            tmp = Path(tmp_s)
            bin_dir = tmp / "bin"
            bin_dir.mkdir()
            real_git = subprocess.run(["bash", "-c", "command -v git"], capture_output=True, text=True, check=True).stdout.strip()
            # Fail loudly if any network command is invoked.
            (bin_dir / "curl").write_text("#!/bin/bash\necho NETWORK_FORBIDDEN >&2; exit 99\n")
            (bin_dir / "git").write_text(
                "#!/bin/bash\n"
                'for a; do case "$a" in fetch|ls-remote|clone|pull) echo "NETWORK_FORBIDDEN $*" >&2; exit 99 ;; esac; done\n'
                f'exec {real_git} "$@"\n'
            )
            for f in bin_dir.iterdir():
                f.chmod(0o755)

            def run_local(extra_env: dict[str, str], label: str) -> tuple[subprocess.CompletedProcess, Path]:
                ws = tmp / f"ws-{label}"
                (ws / "scripts/ci").mkdir(parents=True)
                (ws / "scripts/ci/tool.py").write_text("in-tree\n")
                rt = tmp / f"rt-{label}"
                rt.mkdir()
                env_file = tmp / f"env-{label}"
                env = {
                    **os.environ,
                    "PATH": f"{bin_dir}:{os.environ['PATH']}",
                    "GITHUB_WORKSPACE": str(ws),
                    "RUNNER_TEMP": str(rt),
                    "RUNNER_TOOL_CACHE": str(tmp / f"tc-{label}"),
                    "CMUX_INFRA_LOCAL_DIR": str(tmp / f"host-{label}"),
                    "GLAEDA_GIT_MIRROR_DIR": str(tmp / f"mirror-{label}"),
                    "GITHUB_ENV": str(env_file),
                    "CI_INFRA_PIN": "",
                    **extra_env,
                }
                proc = subprocess.run(["bash", "-c", script], cwd=ws, env=env, capture_output=True, text=True)
                return proc, ws

            # 1. Nothing local -> falls back cleanly to in-tree scripts/ci.
            proc, ws = run_local({}, "fallback")
            self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
            self.assertEqual((ws / "scripts/ci/tool.py").read_text(), "in-tree\n")
            self.assertIn("using in-tree scripts/ci (zero network)", proc.stdout)

            # 2. Pre-installed host copy -> overlays locally with zero network.
            host = tmp / "host-pre"
            (host / "cmux/scripts/ci").mkdir(parents=True)
            (host / "cmux/scripts/ci/tool.py").write_text("from-host\n")
            (host / ".cmux-infra-sha").write_text(INFRA_SHA + "\n")
            proc, ws = run_local({"CMUX_INFRA_LOCAL_DIR": str(host)}, "host")
            self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
            self.assertEqual((ws / "scripts/ci/tool.py").read_text(), "from-host\n")

            # A malformed explicit pin must behave like the later network-capable
            # overlay: use the in-tree scripts, never the unpinned host install.
            proc, ws = run_local({"CMUX_INFRA_LOCAL_DIR": str(host), "CI_INFRA_PIN": "bad-pin"}, "invalid-pin")
            self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
            self.assertEqual((ws / "scripts/ci/tool.py").read_text(), "in-tree\n")
            self.assertIn("CI_INFRA_PIN is not a full commit sha", proc.stdout)
            self.assertFalse((tmp / "env-invalid-pin").exists())

            # 3. Local tool-cache -> overlays locally with zero network.
            tc = tmp / "tc-warm"
            entry = tc / "cmux-ci-infra" / SHA_A
            (entry / "scripts/ci").mkdir(parents=True)
            (entry / "scripts/ci/tool.py").write_text("from-cache\n")
            (entry / ".cmux-infra-sha").write_text(INFRA_SHA + "\n")
            (entry / ".complete").write_text("")
            proc, ws = run_local({"RUNNER_TOOL_CACHE": str(tc)}, "cache")
            self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
            self.assertEqual((ws / "scripts/ci/tool.py").read_text(), "from-cache\n")

            # A valid pin takes its exact cache key even with a host install present.
            proc, ws = run_local({"RUNNER_TOOL_CACHE": str(tc), "CMUX_INFRA_LOCAL_DIR": str(host),
                                  "CI_INFRA_PIN": SHA_A}, "pinned-cache")
            self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
            self.assertEqual((ws / "scripts/ci/tool.py").read_text(), "from-cache\n")

            # An unavailable valid pin must not silently select the unpinned host/cache.
            proc, ws = run_local({"RUNNER_TOOL_CACHE": str(tc), "CMUX_INFRA_LOCAL_DIR": str(host),
                                  "CI_INFRA_PIN": "e" * 40}, "missing-pin")
            self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
            self.assertEqual((ws / "scripts/ci/tool.py").read_text(), "in-tree\n")

            # 4. Local git mirror -> archives locally with zero network.
            mirror_root = tmp / "mirror-dir"
            src = tmp / "mirror-src"
            (src / "scripts/ci").mkdir(parents=True)
            (src / "scripts/ci/tool.py").write_text("from-mirror\n")
            (src / ".cmux-infra-sha").write_text(INFRA_SHA + "\n")
            git(tmp, "init", "-q", "-b", "ci-infra/stable", str(src))
            git(src, "-c", "user.name=t", "-c", "user.email=t@t", "add", "-A")
            git(src, "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-qm", "stable")
            mirror_root.mkdir()
            git(tmp, "clone", "-q", "--bare", str(src), str(mirror_root / "cmux.git"))
            proc, ws = run_local({"GLAEDA_GIT_MIRROR_DIR": str(mirror_root)}, "mirror")
            self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
            self.assertEqual((ws / "scripts/ci/tool.py").read_text(), "from-mirror\n")


class RcNoCancelAndRedundantOnlyGuard(unittest.TestCase):
    def test_rc_and_rc_dry_get_unique_per_run_concurrency_groups(self) -> None:
        doc = load_nightly()
        group = doc["concurrency"]["group"]
        self.assertIs(doc["concurrency"]["cancel-in-progress"], False)
        self.assertIn("startsWith(github.ref, 'refs/heads/rc/')", group)
        self.assertIn("startsWith(github.ref, 'refs/heads/rc-dry/')", group)
        self.assertIn("format('rc-run-{0}', github.run_id)", group)

    def test_rc_redundant_guard_skips_only_exact_same_sha_active_or_green(self) -> None:
        doc = load_nightly()
        decide = doc["jobs"]["decide"]
        self.assertIn("steps.rc-redundant.outputs.redundant != 'true'", decide["outputs"]["should_build"])
        step = next(s for s in decide["steps"] if s.get("id") == "rc-redundant")
        self.assertTrue(step.get("continue-on-error"))
        self.assertEqual(step["run"], "bash -e scripts/nightly/rc-redundant-run.sh")
        self.assertIn("startsWith(github.ref, 'refs/heads/rc/')", step["if"])
        self.assertIn("!startsWith(github.ref, 'refs/heads/rc/dry/')", step["if"])

        def run_guard(payload: dict | None, *, run_id: int = 200) -> tuple[int, str, str]:
            with tempfile.TemporaryDirectory() as tmp_s:
                tmp = Path(tmp_s)
                bin_dir = tmp / "bin"
                bin_dir.mkdir()
                out_file = tmp / "out"
                if payload is None:
                    (bin_dir / "curl").write_text("#!/bin/bash\nexit 22\n")
                else:
                    body = tmp / "body.json"
                    body.write_text(json.dumps(payload))
                    (bin_dir / "curl").write_text(f"#!/bin/bash\ncat '{body}'\n")
                (bin_dir / "curl").chmod(0o755)
                env = {
                    **os.environ,
                    "PATH": f"{bin_dir}:{os.environ['PATH']}",
                    "GH_TOKEN": "tok",
                    "GITHUB_API_URL": "https://api.github.com",
                    "GITHUB_REPOSITORY": "manaflow-ai/cmux",
                    "GITHUB_REF_NAME": "rc/v2.0.0",
                    "GITHUB_RUN_ID": str(run_id),
                    "HEAD_SHA": SHA_A,
                    "GITHUB_OUTPUT": str(out_file),
                }
                proc = subprocess.run(["bash", "-ec", step["run"]], cwd=ROOT, env=env, capture_output=True, text=True)
                out_text = out_file.read_text() if out_file.exists() else ""
                return proc.returncode, proc.stdout + proc.stderr, out_text

        # Exact same SHA already in_progress with lower run id -> skip as redundant.
        rc, out, gh_out = run_guard({"workflow_runs": [
            {"id": 150, "head_branch": "rc/v2.0.0", "head_sha": SHA_A, "event": "push", "status": "in_progress", "conclusion": None},
        ]})
        self.assertEqual(rc, 0, out)
        self.assertIn("redundant=true", gh_out)

        # Exact same SHA already succeeded -> skip as redundant.
        rc, out, gh_out = run_guard({"workflow_runs": [
            {"id": 250, "head_branch": "rc/v2.0.0", "head_sha": SHA_A, "event": "push", "status": "completed", "conclusion": "success"},
        ]})
        self.assertEqual(rc, 0, out)
        self.assertIn("redundant=true", gh_out)

        # Different SHA active or green -> MUST build.
        rc, out, gh_out = run_guard({"workflow_runs": [
            {"id": 150, "head_branch": "rc/v2.0.0", "head_sha": SHA_B, "event": "push", "status": "in_progress", "conclusion": None},
        ]})
        self.assertEqual(rc, 0, out)
        self.assertEqual(gh_out, "")

        # Same SHA previously failed or cancelled -> MUST build.
        rc, out, gh_out = run_guard({"workflow_runs": [
            {"id": 150, "head_branch": "rc/v2.0.0", "head_sha": SHA_A, "event": "push", "status": "completed", "conclusion": "failure"},
            {"id": 151, "head_branch": "rc/v2.0.0", "head_sha": SHA_A, "event": "push", "status": "completed", "conclusion": "cancelled"},
        ]})
        self.assertEqual(rc, 0, out)
        self.assertEqual(gh_out, "")

        # Newer run (higher id) in_progress -> tie-break keeps older run (run_id 200) building.
        rc, out, gh_out = run_guard({"workflow_runs": [
            {"id": 250, "head_branch": "rc/v2.0.0", "head_sha": SHA_A, "event": "push", "status": "in_progress", "conclusion": None},
        ]}, run_id=200)
        self.assertEqual(rc, 0, out)
        self.assertEqual(gh_out, "")

        # API error -> fail open (build).
        rc, out, gh_out = run_guard(None)
        self.assertEqual(rc, 0, out)
        self.assertEqual(gh_out, "")

    def test_pr_superseded_cancel_skips_rc_branches(self) -> None:
        doc = yaml.safe_load(PR_CANCEL.read_text(encoding="utf-8"))
        cond = doc["jobs"]["cancel"]["if"]
        self.assertIn("!startsWith(github.event.pull_request.head.ref, 'rc/')", cond)
        self.assertIn("!startsWith(github.event.pull_request.head.ref, 'rc-dry/')", cond)


if __name__ == "__main__":
    unittest.main()
