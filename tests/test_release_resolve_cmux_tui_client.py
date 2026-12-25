#!/usr/bin/env python3
"""release.yml resolve-release-cmux-tui-client requests an unpublished tree, then waits on it.

Release macOS app 48193442812 (2026-12-08) sat out CMUX_TUI_TREE_WAIT_SECONDS (2700 s) for tree b152dae of
e7f058f, whose cmux-tui-artifacts push run was coalesced (run 48193212283) and so never published it: the job
only waited, never asked for the tree. These tests run scripts/cmux-next/release-resolve-cmux-tui-client.sh with the
real request-tree-publish.sh against a fake pin-cmux-tui.sh and a fake gh, and read the job in release.yml.
"""
from __future__ import annotations

import os
import re
import stat
import subprocess
import tempfile
import textwrap
import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts/cmux-next/release-resolve-cmux-tui-client.sh"
RELEASE = ROOT / ".github/workflows/release.yml"
SHA = "e7f058f" + "1" * 33
KEY = "b152dae" + "2" * 33
PUBLISHER = "3" * 40

FAKE_PIN = textwrap.dedent(
    f"""\
    #!/usr/bin/env bash
    # Tree {KEY} is published only after cmux-tui-tree-request.yml was dispatched.
    state="$FAKE_STATE"
    echo "pin $* x86=${{CMUX_TUI_TREE_REQUIRE_X86_64:-0}}" >> "$state/calls"
    case "$1" in
      key) echo {KEY} ;;
      verify-key) [[ -f "$state/dispatched" ]] && {{ echo commit={PUBLISHER}; exit 0; }}; exit 1 ;;
      active-publisher) [[ -f "$state/dispatched" ]] && echo {PUBLISHER}; exit 0 ;;
      resolve-exact)
        [[ -f "$state/dispatched" ]] || {{ echo "waited 2700 s for tree {KEY}" >&2; exit 1; }}
        printf 'commit={PUBLISHER}\\nkey={KEY}\\nsource_commit=%s\\ntip_key={KEY}\\nbehind=0\\nbehind_hours=0\\n' "$CMUX_TUI_TREE_PUBLISHER_SHA" ;;
      *) exit 2 ;;
    esac
    """
)

FAKE_GH = textwrap.dedent(
    """\
    #!/usr/bin/env bash
    echo "gh $*" >> "$FAKE_STATE/calls"
    [[ "$1 $2 $3" == "workflow run cmux-tui-tree-request.yml" || "$1 $2 $3" == "workflow run cmux-tui-artifacts.yml" ]] && touch "$FAKE_STATE/dispatched"
    exit 0
    """
)


def write_exec(path: Path, text: str) -> None:
    path.write_text(text)
    path.chmod(path.stat().st_mode | stat.S_IXUSR)


class ResolveReleaseClientTest(unittest.TestCase):
    def run_script(
        self,
        event: str,
        extra_env: dict[str, str] | None = None,
    ) -> tuple[subprocess.CompletedProcess[str], str, str]:
        tmp = Path(tempfile.mkdtemp(prefix="release-tui-"))
        bin_dir = tmp / "bin"
        bin_dir.mkdir()
        write_exec(tmp / "pin.sh", FAKE_PIN)
        write_exec(bin_dir / "gh", FAKE_GH)
        out = tmp / "github_output"
        env = {
            **os.environ,
            "PATH": f"{bin_dir}:{os.environ['PATH']}",
            "FAKE_STATE": str(tmp),
            "CMUX_TUI_PIN_SCRIPT": str(tmp / "pin.sh"),
            "CMUX_TUI_TREE_REQUEST_POLL_SECONDS": "1",
            "CMUX_TUI_TREE_REQUEST_GRACE_SECONDS": "5",
            "RELEASE_SHA": SHA,
            "GH_TOKEN": "fake",
            "GITHUB_OUTPUT": str(out),
            "GITHUB_EVENT_NAME": event,
            "GITHUB_REPOSITORY": "manaflow-ai/cmux",
        }
        env.pop("GH_TOKEN_SPARES", None)
        env.pop("CMUX_TUI_TREE_REQUIRE_X86_64", None)
        env.pop("RELEASE_VARIANTS", None)
        env.pop("PREPARE_TAG", None)
        if extra_env:
            env.update(extra_env)
        proc = subprocess.run(["bash", str(SCRIPT)], env=env, text=True, capture_output=True, timeout=60)
        calls = (tmp / "calls").read_text() if (tmp / "calls").exists() else ""
        output = out.read_text() if out.exists() else ""
        return proc, calls, output

    def test_unpublished_tree_is_requested_before_the_wait(self) -> None:
        self.assertTrue(SCRIPT.is_file(), f"{SCRIPT.relative_to(ROOT)} is missing")
        proc, calls, output = self.run_script("workflow_dispatch")
        self.assertEqual(proc.returncode, 0, proc.stderr)
        lines = calls.splitlines()
        request = f"gh workflow run cmux-tui-tree-request.yml --repo manaflow-ai/cmux --ref feat-cmux-next -f commit={SHA}"
        self.assertIn(request, lines)
        self.assertLess(lines.index(request), lines.index("pin resolve-exact x86=0"), calls)
        self.assertNotIn("cmux-tui-artifacts.yml", calls, "the request published the tree; no branch dispatch")
        self.assertIn(f"source_commit={SHA}", output.splitlines())
        self.assertIn(f"key={KEY}", output.splitlines())

    def test_pull_request_does_not_request(self) -> None:
        self.assertTrue(SCRIPT.is_file(), f"{SCRIPT.relative_to(ROOT)} is missing")
        proc, calls, _ = self.run_script("pull_request")
        self.assertNotIn("gh workflow run", calls)
        self.assertNotEqual(proc.returncode, 0, "with no request, the fake tree stays unpublished")

    def test_release_job_runs_the_requesting_resolver_with_a_token(self) -> None:
        text = RELEASE.read_text()
        m = re.search(r"^  resolve-release-cmux-tui-client:\n(.*?)(?=^  [a-z0-9-]+:\n)", text, re.S | re.M)
        self.assertIsNotNone(m, "release.yml has no resolve-release-cmux-tui-client job")
        job = m.group(1)
        self.assertRegex(job, r"(?m)^      actions: write$")
        self.assertIn("run: scripts/cmux-next/release-resolve-cmux-tui-client.sh", job)
        self.assertRegex(job, r"GH_TOKEN: \$\{\{ env\.CI_POOL_GH_TOKEN \|\| github\.token \}\}")
        self.assertRegex(job, r"GH_TOKEN_SPARES: \$\{\{ env\.CI_POOL_GH_TOKEN_SPARES \}\} \$\{\{ github\.token \}\}")
        self.assertNotIn("pin-cmux-tui.sh resolve-exact", job, "the job must not wait without requesting")

    def test_every_release_source_checkout_is_pinned_to_event_commit(self) -> None:
        workflow = yaml.safe_load(RELEASE.read_text())
        checkouts = []
        for job_name, job in workflow["jobs"].items():
            for step in job.get("steps", []) if isinstance(job, dict) else []:
                if isinstance(step, dict) and str(step.get("uses", "")).startswith("actions/checkout@"):
                    checkouts.append((job_name, step))

        self.assertGreaterEqual(len(checkouts), 4)
        for job_name, step in checkouts:
            self.assertEqual(
                step.get("with", {}).get("ref"),
                "${{ github.sha }}",
                f"{job_name} checkout must use the immutable release event commit",
            )

        self.assertEqual(
            workflow["jobs"]["generate-ios-screenshots"]["with"]["ref"],
            "${{ github.sha }}",
        )

    def test_requires_x86_64_when_release_targets_intel_or_prepared_universal(self) -> None:
        proc, calls, _ = self.run_script(
            "workflow_dispatch",
            {"RELEASE_VARIANTS": "arm64 x86_64 universal", "PREPARE_TAG": "v2.0.0"},
        )
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertIn("pin resolve-exact x86=1", calls.splitlines())

        proc_uni_prep, calls_uni_prep, _ = self.run_script(
            "workflow_dispatch",
            {"RELEASE_VARIANTS": "universal", "PREPARE_TAG": "v2.0.0"},
        )
        self.assertEqual(proc_uni_prep.returncode, 0, proc_uni_prep.stderr)
        self.assertIn("pin resolve-exact x86=1", calls_uni_prep.splitlines())

        proc_uni_dry, calls_uni_dry, _ = self.run_script(
            "workflow_dispatch",
            {"RELEASE_VARIANTS": "universal", "PREPARE_TAG": ""},
        )
        self.assertEqual(proc_uni_dry.returncode, 0, proc_uni_dry.stderr)
        self.assertIn("pin resolve-exact x86=0", calls_uni_dry.splitlines())

        proc_arm, calls_arm, _ = self.run_script(
            "workflow_dispatch",
            {"RELEASE_VARIANTS": "arm64", "PREPARE_TAG": "v2.0.0"},
        )
        self.assertEqual(proc_arm.returncode, 0, proc_arm.stderr)
        self.assertIn("pin resolve-exact x86=0", calls_arm.splitlines())

    def test_release_workflow_passes_variants_and_prepare_tag_to_resolver(self) -> None:
        workflow = yaml.safe_load(RELEASE.read_text())
        steps = workflow["jobs"]["resolve-release-cmux-tui-client"]["steps"]
        resolve_step = next(s for s in steps if s.get("id") == "resolve")
        env = resolve_step.get("env") or {}
        self.assertEqual(env.get("RELEASE_VARIANTS"), "${{ needs.resolve-variants.outputs.variants }}")
        self.assertEqual(env.get("PREPARE_TAG"), "${{ inputs.prepare_tag }}")


if __name__ == "__main__":
    unittest.main()
