#!/usr/bin/env python3
"""The unit test checks of cmux-tui-spec.yml's clippy job, on one build: a pass, a red or no verdict.

The job runs three checks after clippy: the frame work contracts (acpmux-tui and the cmux_tui library), the cmux_tui
library's tests of the changed modules, and cmux-host's identity tests. Each was its own `cargo test -p ONE --lib`.
Cargo resolves features for the packages one command names, so each command built the shared crates again: 72 of the
497 crates acpmux-tui and cmux-tui-lib share resolve to other features (serde_json, tokio, cmux-tui-platform, ...), and
80 of our own crates were compiled twice in one job (cmux#88974, job 160177911835, 2026-12-25). It built the first
binary in 10 min, was cut off 12 min into the second and skipped the third with a warning, which read as green.

Here every package a change needs is named in ONE `cargo test --no-run`, so a shared crate is compiled once. Then each
package's own test binary runs with its own filter. The job keeps its three steps: the first one builds for all three
and writes the packages it named to STATE; a later step names the same ones, so cargo finds everything built. A step
that finds no STATE (the first one was skipped) builds only what its own check needs.

A check whose build or run did not finish in the job's time judged nothing. It says so in one annotation that starts
`no verdict: ` (needs_verdict.NO_VERDICT_PREFIX) and the command exits 3: scripts/ci/base_red_excuse.py refuses the
merge with "re-run it" and never compares it with the base. A real red wins (exit 1), as needs_verdict.py's rule says.

    python3 -I scripts/ci/cmux_tui_unit_checks.py --step frame-work --state FILE --repo . --base SHA --deadline EPOCH

A run that is not a pull request's runs every fixed check: its build is what pull requests start from.
"""
from __future__ import annotations

import argparse
import json
import os
import re
import subprocess
import sys
import time
from dataclasses import dataclass, field
from pathlib import Path
from typing import NamedTuple

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))  # this script's siblings, under `python3 -I` too
import cmux_tui_lib_changed_tests as changed_tests  # noqa: E402
from ci_process_tree import run_bounded  # noqa: E402
from needs_verdict import EXIT_FAIL, EXIT_NO_VERDICT, NO_VERDICT_PREFIX  # noqa: E402

WORKSPACE = "cmux-tui"
PASSED = re.compile(r"test result: ok\. [1-9][0-9]* passed")
FAILED_TEST = re.compile(r"^test (\S+) \.\.\. FAILED$", re.M)
PASS, RED, NONE = "pass", "red", "no verdict"
STEPS = ("frame-work", "changed-modules", "host-identity")


class Check(NamedTuple):
    step: str
    title: str
    package: str
    inputs: tuple[str, ...]  # the crates whose inputs decide whether a pull request runs it
    filters: tuple[str, ...] | None  # None: the tests of the changed modules (cmux_tui_lib_changed_tests.py)


@dataclass
class Outcome:
    """What each check gave: (title, PASS | RED | NONE, why)."""
    rows: list[tuple[str, str, str]] = field(default_factory=list)
    earlier_red: bool = False  # an earlier step of this job was red

    def add(self, title: str, state: str, why: str) -> None:
        self.rows.append((title, state, why))

    def exit_code(self) -> int:
        states = {state for _title, state, _why in self.rows}
        if RED in states or (self.earlier_red and NONE in states):
            return EXIT_FAIL
        return EXIT_NO_VERDICT if NONE in states else 0


def checks(repo: Path) -> list[Check]:
    # The cmux_tui library is the cmux-tui-lib package's since #60340, cmux-tui's before it: a replay checks out an
    # older tree with this run's scripts, so the package is the one that tree has.
    library = "cmux-tui-lib" if (repo / changed_tests.MANIFEST).is_file() else "cmux-tui"
    return [
        Check("frame-work", "frame work contracts (acpmux-tui)", "acpmux-tui", ("acpmux-tui", "acpmux"), ("frame_work",)),
        Check("frame-work", "frame work contracts (cmux-tui)", library, ("cmux-tui",), ("frame_work",)),
        Check("changed-modules", "cmux-tui-lib tests of the changed modules", library, (), None),
        Check("host-identity", "Cloud host identity tests", "cmux-host", ("cmux-host",), ("identity",)),
    ]


def touches(repo: Path, crate: str, changed: list[str]) -> bool:
    script = Path(__file__).resolve().parent / "cargo_test_verdict.py"
    ran = subprocess.run([sys.executable, "-I", str(script), "touches", f"{WORKSPACE}/crates/{crate}"], cwd=repo,
                         input="\n".join(changed) + "\n", stdout=subprocess.DEVNULL, text=True)
    if ran.returncode not in (0, 1):
        return True  # the reader itself failed: run the check
    return ran.returncode == 0


def needed(repo: Path, changed: list[str] | None, pull_request: bool) -> list[Check]:
    """The checks this run owes. CHANGED is None without a readable diff. A run that is not a pull request's owes every
    fixed check, and the changed modules' tests as well when it has a base to compare with."""
    out = []
    root = changed_tests.library_root(repo)
    for check in checks(repo):
        if check.filters is None:
            if changed is not None and root and any(changed_tests.module_of(root, path) is not None for path in changed):
                out.append(check)
        elif not pull_request or changed is None or any(touches(repo, crate, changed) for crate in check.inputs):
            out.append(check)
    return out


def test_binaries(messages: str) -> dict[str, tuple[str, str]]:
    """package name -> (its lib test binary, its manifest's folder), from cargo's JSON messages."""
    found = {}
    for line in messages.splitlines():
        if not line.startswith("{"):
            continue
        try:
            message = json.loads(line)
        except ValueError:
            continue
        if message.get("reason") == "compiler-artifact" and message.get("executable") \
                and message.get("profile", {}).get("test"):
            folder = os.path.dirname(message["manifest_path"])
            found[os.path.basename(folder)] = (message["executable"], folder)
    return found


def bounded(command: list[str], cwd: Path, deadline: float, **popen: object) -> tuple[int, str]:
    """(exit code, output); 124 when DEADLINE came first."""
    left = deadline - time.time()
    if left < 1:
        return 124, ""
    try:
        ran = run_bounded(command, cwd=cwd, timeout=left, stdout=subprocess.PIPE, text=True, errors="replace", **popen)
        return ran.returncode, ran.stdout
    except subprocess.TimeoutExpired as expired:
        out = expired.stdout or ""
        return 124, out.decode(errors="replace") if isinstance(out, bytes) else out


def build(repo: Path, packages: list[str], deadline: float) -> tuple[int, dict[str, tuple[str, str]]]:
    command = ["cargo", "test", "--locked", *(word for package in packages for word in ("-p", package)), "--lib",
               "--no-run", "--message-format=json-render-diagnostics"]
    print("+", " ".join(command), flush=True)
    code, out = bounded(command, repo / WORKSPACE, deadline)
    return code, test_binaries(out)


def run_binary(binary: tuple[str, str], arguments: list[str], deadline: float) -> tuple[int, str]:
    executable, folder = binary
    # What `cargo test` sets for a test at run time and a test reads with std::env::var.
    env = {**os.environ, "CARGO_MANIFEST_DIR": folder, "CARGO_PKG_NAME": os.path.basename(folder)}
    return bounded([executable, *arguments], Path(folder), deadline, stderr=subprocess.STDOUT, env=env)


def judge(repo: Path, check: Check, binary: tuple[str, str], changed: list[str] | None, deadline: float,
          outcome: Outcome) -> None:
    arguments = list(check.filters or ())
    if check.filters is None:
        code, listing = run_binary(binary, ["--list"], deadline)
        if code == 124:
            return outcome.add(check.title, NONE, "the job's time ran out before its tests were listed")
        if code != 0:
            print(listing)
            return outcome.add(check.title, RED, f"its test binary could not list its tests (exit {code})")
        selected, untested = changed_tests.filters(changed_tests.library_root(repo), changed or [],
                                                   changed_tests.listed(listing))
        if untested:
            changed_tests.summary(f"{check.title}: no test names these changed files' modules: {', '.join(untested)}")
        if selected == []:
            return outcome.add(check.title, PASS, "no test in the changed modules")
        arguments = selected or []
    start = time.time()
    code, out = run_binary(binary, arguments, deadline)
    print(out)
    took = f"{time.time() - start:.0f} s"
    if code == 124:
        outcome.add(check.title, NONE, "the job's time ran out while its tests ran")
    elif code != 0:
        failed = FAILED_TEST.findall(out)
        outcome.add(check.title, RED, f"{len(failed)} failed: {' '.join(failed[:10])}" if failed else f"exit {code}")
    elif not PASSED.search(out):
        outcome.add(check.title, RED, f"{' '.join(arguments) or 'the run'} selected no test")
    else:
        outcome.add(check.title, PASS, took)


def report(outcome: Outcome) -> int:
    code = outcome.exit_code()
    for title, state, why in outcome.rows:
        changed_tests.summary(f"{title}: {state} ({why})")
        if state == RED:
            print(f"::error title={title}::{why}")
        elif state == NONE:
            # Beside a red it is a warning: the red decides, and an error line that starts "no verdict: " would have
            # the land gate ask for a re-run instead of naming the red.
            print(f"::{'warning' if code == EXIT_FAIL else 'error'} title={title}::{NO_VERDICT_PREFIX}{title}: {why}; "
                  "re-run this job")
    if any(state == NONE for _title, state, _why in outcome.rows) and (path := os.environ.get("GITHUB_ENV")):
        with open(path, "a") as env:
            env.write("CLIPPY_BUILD_COLD=true\n")  # the job's R2 save keys an unfinished build as partial
    return code


def read_state(path: Path) -> dict:
    try:
        state = json.loads(path.read_text())
    except (OSError, ValueError):
        return {}
    return state if isinstance(state, dict) else {}


def run(repo: Path, step: str, state_file: Path, base: str, event: str, deadline: float) -> int:
    changed = None
    if changed_tests.SHA.match(base):
        diff = subprocess.run(["git", "diff", "--no-renames", "--name-only", base, "HEAD"], cwd=repo,
                              stdout=subprocess.PIPE, text=True)
        changed = diff.stdout.split("\n")[:-1] if diff.returncode == 0 else None
    todo = needed(repo, changed, event == "pull_request")
    mine = [check for check in todo if check.step == step]
    state = read_state(state_file)
    packages = state.get("packages") or list(dict.fromkeys(
        check.package for check in (todo if step == STEPS[0] else mine)))
    state["packages"] = packages
    state_file.write_text(json.dumps(state))
    if not mine:
        changed_tests.summary(f"cmux-tui unit checks ({step}): no input of theirs changed; nothing to run.")
        return 0
    outcome = Outcome(earlier_red=bool(state.get("red")))
    start = time.time()
    code, binaries = build(repo, packages, deadline)
    changed_tests.summary(f"cmux-tui unit checks ({step}): one build of {', '.join(packages)}: "
                          f"{time.time() - start:.0f} s, exit {code}")
    for check in mine:
        if code == 124:
            outcome.add(check.title, NONE, "the job's time ran out during the build")
        elif code != 0:
            outcome.add(check.title, RED, f"the build failed (exit {code})")
        elif check.package not in binaries:
            outcome.add(check.title, RED, f"the build made no test binary for {check.package}")
        else:
            judge(repo, check, binaries[check.package], changed, deadline, outcome)
    if any(state_ == RED for _title, state_, _why in outcome.rows):
        state_file.write_text(json.dumps({**state, "red": True}))
    return report(outcome)


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--repo", type=Path, default=Path.cwd())
    parser.add_argument("--step", choices=STEPS, required=True)
    parser.add_argument("--state", type=Path, required=True, help="where the job's first step leaves the packages it built")
    parser.add_argument("--base", default="")
    parser.add_argument("--event", default=os.environ.get("GITHUB_EVENT_NAME", ""))
    parser.add_argument("--deadline", type=float, required=True, help="epoch seconds the run stops at")
    args = parser.parse_args(argv)
    return run(args.repo.resolve(), args.step, args.state, args.base, args.event, args.deadline)


if __name__ == "__main__":
    sys.exit(main())
