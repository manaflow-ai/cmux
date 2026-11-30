#!/usr/bin/env python3
"""actionlint must be pointed at the repository, not at a list of files.

Before this guard, the lint step named two workflows out of 89. A list is the
wrong shape for this job: the workflows it omits are exactly the ones nobody
remembered, and a list cannot omit a file loudly. Running actionlint with no
file arguments makes it discover every workflow itself, so a workflow added
tomorrow is linted tomorrow.

That only holds if two things stay true, which is what this checks: the lint
invocation keeps taking no paths, and it runs from a workflow with no path
filter -- a lint that only fires when certain files change cannot see a
workflow that was broken by an edit somewhere else.

Suppressions are allowed, but only in .github/actionlint.yaml, where every one
of them is visible together and next to a reason. This file pins the set, so
adding a suppression is an edit to a test rather than a line lost in a config.
"""

from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]
WORKFLOW_DIR = ROOT / ".github" / "workflows"
# The lint now runs in ci-guards.yml's routed `ci` group. The old standalone
# Testbox workflow remains dispatch-only for explicit diagnostics.
LINT_WORKFLOW = WORKFLOW_DIR / "ci-guards.yml"
CONFIG = ROOT / ".github" / "actionlint.yaml"

# Files actionlint is allowed to skip a rule in. An entry here is a deferred
# defect, not an exemption: the reason belongs beside it in actionlint.yaml.
# nightly.yml: only the constant `if: false` of the two retired release-surface
# ack jobs, kept in main's shape (see actionlint.yaml).
# backend.yml: only `concurrency.queue`, which GitHub accepts and the pinned
# actionlint's schema predates.
# cmux-mobile-ffi-release.yml: only the two FFI release App names its jobs read from
# their environment, not from an undeclared workflow_call secret (#67621).
SUPPRESSED = {
    ".github/workflows/backend.yml",
    ".github/workflows/cmux-mobile-ffi-release.yml",
    ".github/workflows/nightly.yml",
    ".github/workflows/test-ios.yml",
}

failures: list[str] = []


def check(condition: bool, message: str) -> None:
    if condition:
        print(f"ok: {message}")
    else:
        failures.append(message)
        print(f"FAIL: {message}")


def lint_step(text: str) -> str:
    start = text.find("      - name: Lint every workflow")
    if start == -1:
        return ""
    end = text.find("\n      - name: ", start + 1)
    return text[start:] if end == -1 else text[start:end]


def main() -> int:
    text = LINT_WORKFLOW.read_text(encoding="utf-8")
    step = lint_step(text)
    check(bool(step), "ci-guards.yml has a `Lint every workflow` step")

    # Lines that run the linter itself. A line that only hands the binary to another program
    # (ACTIONLINT="$RUNNER_TEMP/actionlint" python3 tests/test_ci_workflow_start_lint.py, #60110)
    # is not this invocation; the bare run below must still take no file arguments.
    invocation = [
        line.strip()
        for line in step.splitlines()
        if line.strip().startswith('"$RUNNER_TEMP/actionlint"')
    ]
    check(
        invocation == ['"$RUNNER_TEMP/actionlint"'],
        f"actionlint is invoked with no file arguments (found {invocation})",
    )
    check(
        "SHELLCHECK_OPTS" in step,
        "the shellcheck severity floor is set explicitly rather than inherited",
    )
    check(
        "./scripts/ci/install-actionlint.sh" in step and "ACTIONLINT_SHA256:" in step,
        "the linter is still the pinned, checksum-verified download",
    )

    # The reusable guard must keep the lint in the `ci` matrix group. Changes
    # to workflow definitions route that group through detect_linux_guard_changes.py.
    check(
        "matrix.group == 'ci'" in step,
        "the lint runs in the routed CI guard group",
    )

    config = CONFIG.read_text(encoding="utf-8")
    suppressed = {
        line.strip().rstrip(":")
        for line in config.splitlines()
        if line.startswith("  .github/workflows/")
    }
    check(
        suppressed == SUPPRESSED,
        f"the suppression list is unchanged (config has {sorted(suppressed)}, "
        f"this test expects {sorted(SUPPRESSED)})",
    )
    for path in sorted(suppressed):
        check(
            (ROOT / path).exists(),
            f"{path} is suppressed in actionlint.yaml and still exists",
        )

    if failures:
        print(f"\n{len(failures)} failure(s)")
        return 1
    print("\nactionlint covers every workflow")
    return 0


if __name__ == "__main__":
    import sys

    sys.exit(main())
