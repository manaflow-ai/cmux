#!/usr/bin/env python3
"""Swatinem/rust-cache never cleans a CARGO_HOME that sibling runners share.

The owned Macs run 7-14 runner instances as one user, so by default every job
shares ~/.cargo. rust-cache's post step (cleanRegistry, cache-all-crates:
false) deletes every crate source in $CARGO_HOME/registry/src. On a shared home
that broke the cargo builds of sibling runners mid-build (2026-11-08: runs
42477732646 and 42478799348 failed with "os error 2" less than a second after
another runner's cleanup began).

So a rust-cache step that can run on a persistent runner must come after a step
that gives the runner its own CARGO_HOME: the runner-cargo-home action, or
setup-cmux-tui-rust, which runs it after its toolchain install. A job may instead set CARGO_HOME
itself to anything but the shared $HOME/.cargo (job, workflow or step env, or an
earlier step that writes it to GITHUB_ENV), or keep the step off self-hosted runners with
`runner.environment != 'self-hosted'` in its `if`. Jobs whose every runner is a
literal ephemeral Linux or Windows label need nothing. A composite action under
.github/actions can be called from any job, so it needs the step itself.
"""

from __future__ import annotations

import os
import re
import subprocess
import sys
import tempfile
from pathlib import Path

import yaml

sys.path.insert(0, str(Path(__file__).resolve().parent))
import workflow_jobs  # noqa: E402

ROOT = Path(__file__).resolve().parents[1]
RUST_CACHE = "swatinem/rust-cache@"
OWN_HOME_ACTION = "./.github/actions/runner-cargo-home"
SETUP_ACTION = "./.github/actions/setup-cmux-tui-rust"
SCRIPT = "runner-cargo-home/runner-cargo-home.sh"
NOT_SELF_HOSTED = re.compile(r"runner\.environment\s*!=\s*'self-hosted'")
# Exact shapes of GitHub-hosted and Blacksmith ephemeral Linux/Windows labels.
# Anything else (a suffix such as -glaeda, a custom ubuntu-self-hosted, macOS)
# may be a persistent host that shares HOME with other runner instances.
EPHEMERAL_LABEL = re.compile(
    r"^(ubuntu-(\d{2}\.\d{2}|latest)(-arm)?|windows-(\d{4}|latest)"
    r"|blacksmith-\d+vcpu-(ubuntu-\d{4}(-arm)?|windows-\d{4}))$"
)


def is_rust_cache(step: object) -> bool:
    return isinstance(step, dict) and str(step.get("uses", "")).lower().startswith(RUST_CACHE)


def runner_labels(job: dict) -> list[str] | None:
    """The job's runs-on as each matrix cell writes it (a label list joined by ", "), or None when a matrix value
    is not static (a guard counts that job as able to take a persistent runner)."""
    return workflow_jobs.runs_on_cells(job)


def ephemeral_only(job: dict) -> bool:
    labels = runner_labels(job)
    if not labels:
        return False
    return all(isinstance(label, str) and "${{" not in label and EPHEMERAL_LABEL.match(label.strip())
               for label in labels)


SHARED_HOME = re.compile(r"(\$\{?HOME\}?|~|\$\{\{\s*env\.HOME\s*\}\})/\.cargo/?(\s|\"|'|$)")


def own_home_value(value: object) -> bool:
    """A CARGO_HOME value that is not the shared $HOME/.cargo (dtolnay/rust-toolchain writes that one)."""
    return not SHARED_HOME.search(f"{value} ")


def sets_cargo_home(env: object) -> bool:
    return isinstance(env, dict) and "CARGO_HOME" in env and own_home_value(env["CARGO_HOME"])


def gives_own_home(step: object) -> bool:
    """Whether this earlier step leaves the job a CARGO_HOME of its own."""
    if not isinstance(step, dict):
        return False
    uses = str(step.get("uses", ""))
    if uses in (OWN_HOME_ACTION, SETUP_ACTION):
        return True
    run = str(step.get("run", ""))
    return "CARGO_HOME" in run and "GITHUB_ENV" in run and own_home_value(run)


def step_label(step: dict) -> str:
    return str(step.get("name") or step.get("uses"))


def steps_failures(where: str, steps: list[object], covered: bool) -> tuple[int, list[str]]:
    found, failures = 0, []
    for index, step in enumerate(steps):
        if not is_rust_cache(step):
            continue
        found += 1
        if covered or sets_cargo_home(step.get("env")) or NOT_SELF_HOSTED.search(str(step.get("if", ""))):
            continue
        if any(gives_own_home(earlier) for earlier in steps[:index]):
            continue
        failures.append(
            f"{where}: '{step_label(step)}' can run on a runner that shares HOME with other runner "
            f"instances; add `uses: {OWN_HOME_ACTION}` before it (after the toolchain install)"
        )
    return found, failures


def workflow_failures(path: Path, document: dict) -> tuple[int, list[str]]:
    found, failures = 0, []
    for job_name, job in (document.get("jobs") or {}).items():
        if not isinstance(job, dict) or not isinstance(job.get("steps"), list):
            continue
        covered = ephemeral_only(job) or sets_cargo_home(workflow_jobs.effective_env(document, job))
        n, errors = steps_failures(f"{path} {job_name}", job["steps"], covered)
        found += n
        failures += errors
    return found, failures


def action_failures(path: Path, document: dict) -> tuple[int, list[str]]:
    return steps_failures(str(path), (document.get("runs") or {}).get("steps") or [], False)


def runs_own_home(step: object) -> bool:
    return isinstance(step, dict) and (SCRIPT in str(step.get("run", "")) or step.get("uses") == OWN_HOME_ACTION)


def undoes_own_home(step: object) -> bool:
    """A step after runner-cargo-home that a caller's later steps would not see the runner's own CARGO_HOME
    through: a rust-cache here, a toolchain install, or a write of another CARGO_HOME to GITHUB_ENV."""
    if not isinstance(step, dict):
        return False
    if is_rust_cache(step) or "rust-toolchain" in str(step.get("uses", "")).lower():
        return True
    run = str(step.get("run", ""))
    return "CARGO_HOME" in run and "GITHUB_ENV" in run


def setup_order_failures(steps: list[object]) -> list[str]:
    """setup-cmux-tui-rust runs runner-cargo-home.sh, and no later step of it undoes that CARGO_HOME. Steps that
    only use it (cmux#77279: read Cargo sources from the hash cache into it) may follow."""
    index = next((i for i, s in enumerate(steps) if runs_own_home(s)), None)
    if index is None:
        return ["setup-cmux-tui-rust/action.yml must run runner-cargo-home.sh"]
    return [f"setup-cmux-tui-rust/action.yml: '{step_label(s)}' comes after runner-cargo-home.sh and undoes "
            "or races the runner's own CARGO_HOME; move it before that step"
            for s in steps[index + 1:] if undoes_own_home(s)]


def provider_failures() -> list[str]:
    """The two providers really give the job its own CARGO_HOME, and nothing later in setup-cmux-tui-rust undoes it."""
    failures = []
    own = yaml.safe_load((ROOT / ".github/actions/runner-cargo-home/action.yml").read_text(encoding="utf-8"))
    if not any(SCRIPT.split("/")[1] in str(s.get("run", "")) for s in own["runs"]["steps"]):
        failures.append("runner-cargo-home/action.yml does not run runner-cargo-home.sh")
    setup = yaml.safe_load((ROOT / ".github/actions/setup-cmux-tui-rust/action.yml").read_text(encoding="utf-8"))
    failures += setup_order_failures(setup["runs"]["steps"])
    if not (ROOT / ".github/actions" / SCRIPT).is_file():
        failures.append(f".github/actions/{SCRIPT} is missing")
    return failures


def self_test() -> list[str]:
    errors = []
    for job, expected in [
        ({"runs-on": "ubuntu-24.04"}, True),
        ({"runs-on": "blacksmith-4vcpu-ubuntu-2404-arm"}, True),
        ({"runs-on": "blacksmith-6vcpu-macos-15"}, False),
        ({"runs-on": "blacksmith-4vcpu-ubuntu-2404-glaeda"}, False),
        ({"runs-on": ["self-hosted", "macOS"]}, False),
        ({"runs-on": "${{ vars.LINUX_RUNNER || 'blacksmith-32vcpu-ubuntu-2404' }}"}, False),
        ({"runs-on": "${{ matrix.runner }}", "strategy": {"matrix": {"include": [{"runner": "ubuntu-24.04"}]}}}, True),
        ({"runs-on": "${{ matrix.runner }}",
          "strategy": {"matrix": {"include": [{"runner": "ubuntu-24.04"}, {"runner": "macos-26"}]}}}, False),
    ]:
        if ephemeral_only(job) is not expected:
            errors.append(f"self-test: ephemeral_only({workflow_jobs.runs_on_cells(job)!r}) should be {expected}")
    cache = {"uses": "Swatinem/rust-cache@abc"}
    cases = [
        ("bare rust-cache on a mini", [{"uses": "x/rust-toolchain@1"}, cache], 1),
        ("runner-cargo-home first", [{"uses": OWN_HOME_ACTION}, cache], 0),
        ("setup-cmux-tui-rust first", [{"uses": SETUP_ACTION}, cache], 0),
        ("runner-cargo-home after", [cache, {"uses": OWN_HOME_ACTION}], 1),
        ("CARGO_HOME to GITHUB_ENV", [{"run": 'echo "CARGO_HOME=$RUNNER_TEMP/c" >> "$GITHUB_ENV"'}, cache], 0),
        ("step env", [dict(cache, env={"CARGO_HOME": "/x"})], 0),
        ("step env is the shared home", [dict(cache, env={"CARGO_HOME": "${{ env.HOME }}/.cargo"})], 1),
        ("dtolnay-style shared home to GITHUB_ENV",
         [{"run": 'echo CARGO_HOME=${CARGO_HOME:-"$HOME/.cargo"} >> $GITHUB_ENV'}, cache], 1),
        ("~/.cargo to GITHUB_ENV", [{"run": "echo CARGO_HOME=~/.cargo >> $GITHUB_ENV"}, cache], 1),
        ("never self-hosted", [dict(cache, **{"if": "runner.environment != 'self-hosted' && x"})], 0),
    ]
    for name, steps, want in cases:
        _, failures = steps_failures("self-test", steps, False)
        if len(failures) != want:
            errors.append(f"self-test: {name}: {len(failures)} failures, expected {want}")
    own_home = {"run": f'bash "$GITHUB_ACTION_PATH/../{SCRIPT}"'}
    for name, steps, want in [
        ("setup ends with runner-cargo-home", [{"uses": "x/rust-toolchain@1"}, own_home], 0),
        ("hash-cache read after runner-cargo-home", [own_home, {"run": "bash source-cache-cargo.sh"}], 0),
        ("rust-cache after runner-cargo-home", [own_home, cache], 1),
        ("toolchain after runner-cargo-home", [own_home, {"uses": "x/rust-toolchain@1"}], 1),
        ("shared home written after", [own_home, {"run": "echo CARGO_HOME=~/.cargo >> $GITHUB_ENV"}], 1),
        ("no runner-cargo-home", [{"uses": "x/rust-toolchain@1"}], 1),
    ]:
        if len(setup_order_failures(steps)) != want:
            errors.append(f"self-test: setup order: {name}: expected {want} failures")
    jobs = {"jobs": {"mini": {"runs-on": "macos-26", "steps": [cache]},
                     "hosted": {"runs-on": "ubuntu-24.04", "steps": [cache]},
                     "own": {"runs-on": "macos-26", "env": {"CARGO_HOME": "/x"}, "steps": [cache]}}}
    if len(workflow_failures(Path("self-test.yml"), jobs)[1]) != 1:
        errors.append("self-test: only the macOS job without its own CARGO_HOME should fail")
    return errors


def script_self_test() -> list[str]:
    """A one-runner host whose ~/.cargo has a directory this runner cannot write gets a CARGO_HOME
    of its own; one with a writable ~/.cargo keeps the default. rust-cache's restore stops at the
    first crate it cannot write into ~/.cargo/registry/cache, and cargo then cannot open it
    (session move tests on four Linux hosts, 2026-11-27)."""
    if os.geteuid() == 0:
        return []  # root writes everything; the unwritable case cannot be made here
    errors = []
    script = ROOT / ".github/actions" / SCRIPT
    with tempfile.TemporaryDirectory() as tmp:
        t = Path(tmp)
        idx = t / "home/.cargo/registry/cache/index"
        idx.mkdir(parents=True)
        (t / "r1/_work/_temp").mkdir(parents=True)
        (t / "r1/.runner").touch()
        for writable in (True, False):
            idx.chmod(0o755 if writable else 0o555)
            env_file = t / "env"
            env_file.write_text("")
            env = dict(os.environ, HOME=str(t / "home"), RUNNER_TEMP=str(t / "r1/_work/_temp"),
                       RUNNER_OS="Linux", GITHUB_ENV=str(env_file), GITHUB_PATH=str(t / "path"))
            env.pop("CARGO_HOME", None)
            done = subprocess.run(["bash", str(script)], env=env, capture_output=True, text=True, stdin=subprocess.DEVNULL)
            got = env_file.read_text()
            want = "" if writable else f"CARGO_HOME={t / 'r1/_work/.cargo-home'}\n"
            if done.returncode != 0 or got != want:
                errors.append(f"self-test: {SCRIPT} with a {'writable' if writable else 'read-only'} "
                              f"~/.cargo wrote {got!r}, expected {want!r} (exit {done.returncode}: {done.stderr})")
        idx.chmod(0o755)
    return errors


def main() -> int:
    failures = self_test() + script_self_test() + provider_failures()
    total = 0
    for path in sorted((ROOT / ".github/workflows").glob("*.y*ml")):
        document = yaml.safe_load(path.read_text(encoding="utf-8")) or {}
        found, errors = workflow_failures(path.relative_to(ROOT), document)
        total += found
        failures += errors
    for path in sorted((ROOT / ".github/actions").rglob("action.y*ml")):
        document = yaml.safe_load(path.read_text(encoding="utf-8")) or {}
        found, errors = action_failures(path.relative_to(ROOT), document)
        total += found
        failures += errors
    if total == 0:
        failures.append("no Swatinem/rust-cache step found; this guard is reading the wrong files")
    if failures:
        print("\n".join(failures), file=sys.stderr)
        return 1
    print(f"ok: {total} rust-cache steps clean only a CARGO_HOME of their own runner")
    return 0


if __name__ == "__main__":
    sys.exit(main())
