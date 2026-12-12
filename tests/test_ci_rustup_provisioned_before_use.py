#!/usr/bin/env python3
"""A workflow job puts rustup on PATH before it runs rustup.

cmux-tui.yml's "Rust MSRV (1.91)" job ran `rustup toolchain install 1.91.0` as
its first Rust step. Every other Rust job there sets Rust up through
.github/actions/setup-cmux-tui-rust, whose "Ensure rustup is available" step
installs rustup when the runner has none and puts ~/.cargo/bin on PATH. A Linux
runner without rustup on PATH failed the MSRV job with "rustup: command not
found" (exit 127), and its fail-fast step cancelled the whole run, so every
`scripts/verify-cmux-tui-hosted.sh` run that drew such a runner ended within
two minutes (runs 46994268212 and 46989237157, 2026-12-02).

So:
- .github/actions/ensure-rustup runs that same step for a job that installs its
  own toolchain, and its script stays the same as setup-cmux-tui-rust's.
- A job (outside a container, whose image brings its own Rust) that runs a
  `rustup` command in a `run:` step has a step at or before it that provides
  rustup: one of the setup actions, or a step that installs rustup or puts
  ~/.cargo/bin on PATH itself.
"""

from __future__ import annotations

import re
import sys
import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
WORKFLOWS = ROOT / ".github" / "workflows"
ENSURE_ACTION = ROOT / ".github" / "actions" / "ensure-rustup" / "action.yml"
SETUP_ACTION = ROOT / ".github" / "actions" / "setup-cmux-tui-rust" / "action.yml"
STEP_NAME = "Ensure rustup is available"

# A `uses:` that leaves rustup on PATH.
PROVIDING_ACTIONS = (
    "./.github/actions/ensure-rustup",
    "./.github/actions/setup-cmux-tui-rust",
    "dtolnay/rust-toolchain",
    "actions-rust-lang/setup-rust-toolchain",
)
# A `run:` that installs rustup or puts its home on PATH.
PROVIDING_RUN = re.compile(r"install-rust-ci\.sh|sh\.rustup\.rs|rustup-init|\.cargo/bin")
# `rustup` as a command word: at the start of a line, after `if !`, or after a
# `;`, `&&`, `||`, `|` or `(` on that line. Comments and quoted prose do not count.
RUSTUP_COMMAND = re.compile(r"(?:^|[;&|(]|\bif\s+!)\s*(?:\S*/)?rustup\s")


def runs_rustup(script: str) -> bool:
    for line in script.splitlines():
        code = line.strip()
        if code and not code.startswith("#") and RUSTUP_COMMAND.search(code):
            return True
    return False


def provides_rustup(step: dict) -> bool:
    uses = str(step.get("uses") or "")
    if any(uses == action or uses.startswith(action + "@") for action in PROVIDING_ACTIONS):
        return True
    return bool(PROVIDING_RUN.search(str(step.get("run") or "")))


def unprovided_rustup_steps(job: dict) -> list[str]:
    """Names of the steps that run rustup with nothing before them putting it on PATH."""
    if job.get("container"):
        return []
    provided = False
    missing = []
    for index, step in enumerate(job.get("steps") or []):
        if not isinstance(step, dict):
            continue
        provided = provided or provides_rustup(step)
        if not provided and runs_rustup(str(step.get("run") or "")):
            missing.append(str(step.get("name") or f"step {index + 1}"))
    return missing


def ensure_step(path: Path) -> dict:
    for step in yaml.safe_load(path.read_text(encoding="utf-8"))["runs"]["steps"]:
        if step.get("name") == STEP_NAME:
            return step
    raise AssertionError(f"{path.relative_to(ROOT)} has no {STEP_NAME!r} step")


class EnsureRustupActionTests(unittest.TestCase):
    def test_the_action_runs_setup_cmux_tui_rusts_step(self):
        ours, theirs = ensure_step(ENSURE_ACTION), ensure_step(SETUP_ACTION)
        for key in ("shell", "env", "run"):
            self.assertEqual(
                ours.get(key),
                theirs.get(key),
                f"{ENSURE_ACTION.relative_to(ROOT)} and {SETUP_ACTION.relative_to(ROOT)} disagree on "
                f"the {STEP_NAME!r} step's {key}: change both together",
            )


class RustupCommandDetectionTests(unittest.TestCase):
    def test_commands(self):
        for script in (
            "rustup toolchain install 1.91.0 --profile minimal",
            'if ! rustup toolchain install "$t"; then',
            "cd cmux-tui && rustup target add x86_64-pc-windows-gnu",
            "  rustup default stable",
            "/usr/local/bin/rustup show",
        ):
            self.assertTrue(runs_rustup(script), script)

    def test_not_commands(self):
        for script in (
            "# rustup toolchain install 1.91.0",
            'echo "rustup is missing"',
            "cargo +1.91.0 check --workspace --locked",
            "RUSTUP_TOOLCHAIN=1.91.0 cargo check",
        ):
            self.assertFalse(runs_rustup(script), script)

    def test_the_msrv_job_before_the_fix_is_refused(self):
        job = {
            "runs-on": "cmux-linux",
            "steps": [
                {"uses": "actions/checkout@v6"},
                {"name": "Install zig", "run": "./scripts/install-zig-ci.sh"},
                {"name": "Install Rust 1.91", "run": "rustup toolchain install 1.91.0 --profile minimal"},
            ],
        }
        self.assertEqual(unprovided_rustup_steps(job), ["Install Rust 1.91"])

    def test_the_msrv_job_after_the_fix_passes(self):
        job = {
            "runs-on": "cmux-linux",
            "steps": [
                {"uses": "actions/checkout@v6"},
                {"name": STEP_NAME, "uses": "./.github/actions/ensure-rustup"},
                {"name": "Install Rust 1.91", "run": "rustup toolchain install 1.91.0 --profile minimal"},
            ],
        }
        self.assertEqual(unprovided_rustup_steps(job), [])

    def test_a_step_that_installs_rustup_itself_passes(self):
        job = {"steps": [{"run": "curl https://sh.rustup.rs | sh -s -- -y\nrustup default stable"}]}
        self.assertEqual(unprovided_rustup_steps(job), [])

    def test_a_container_job_brings_its_own_rust(self):
        job = {"container": "rust:1.95.0", "steps": [{"run": "rustup show active-toolchain"}]}
        self.assertEqual(unprovided_rustup_steps(job), [])


class WorkflowJobsTests(unittest.TestCase):
    def test_every_job_has_rustup_before_it_runs_rustup(self):
        problems = []
        for path in sorted(WORKFLOWS.glob("*.y*ml")):
            workflow = yaml.safe_load(path.read_text(encoding="utf-8")) or {}
            for job_id, job in (workflow.get("jobs") or {}).items():
                if not isinstance(job, dict):
                    continue
                for step in unprovided_rustup_steps(job):
                    problems.append(f"{path.name} job {job_id}: step {step!r}")
        self.assertEqual(
            problems,
            [],
            "these steps run rustup with nothing before them putting it on PATH; a runner without rustup on "
            "PATH fails them with 'rustup: command not found'. Add `uses: ./.github/actions/ensure-rustup` "
            "before the step (or set Rust up with ./.github/actions/setup-cmux-tui-rust).",
        )


if __name__ == "__main__":
    unittest.main(argv=[sys.argv[0], *sys.argv[1:]])
