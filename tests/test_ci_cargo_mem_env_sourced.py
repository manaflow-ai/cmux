#!/usr/bin/env python3
"""A cargo compile in a job that can land on a memory-capped runner sources scripts/ci/cargo-mem-env.sh first.

A cmux-linux pool slot is 8 threads under a cgroup memory.max of 14 GiB, and a cmux-fleet-linux-x64 slot sees 96
threads under 24 GiB. cargo there starts one rustc per thread, and the acpmux, cmux_tui and cmux_tui_core rustc each
peak past 4 GiB, so the kernel SIGKILLs them: seven-language live conformance (run 46181076635, job 141091452357,
"Build exact headless cmux-tui") lost both acpmux and cmux-tui-core that way. #65402 added cargo-mem-env.sh (one job
per 6 GiB of the slot, the giant rustc one at a time) and sourced it in 16 single-build steps; #65573 then had to add
it to that job's live `cargo test` step, which was missed, and nothing stopped the next miss.

So: every workflow step (and every step of a local composite action such a job uses) whose `run:` may run
`cargo build|test|run|clippy|check|nextest run|install|...` in a job whose runs-on can resolve to a memory-capped
label (CAPPED, directly, through a matrix, a reusable workflow's input, a RUNNER_POOLS pool holding one, or
vars.LINUX_RUNNER) sources the script before its first such command:

    source "$GITHUB_WORKSPACE/scripts/ci/cargo-mem-env.sh"

A runs-on part nothing resolves (a matrix from a planning step's output) counts as capped: the guard fails closed.
A part that is only a repository variable other than LINUX_RUNNER (WINDOWS_RUNNER, CI_OVERFLOW_MAC, ...) names its
own OS and does not. A step that provably compiles nothing heavy carries `# cargo-mem-allow: <why>` in its run text.
A shell-run script that runs cargo itself is out of scope here (it reads its own cap, as cargo-groups.sh does).

    python3 tests/test_ci_cargo_mem_env_sourced.py
"""
from __future__ import annotations

import re
import sys
import tempfile
from pathlib import Path
from typing import Any, Iterator, Mapping

import yaml

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "tests"))
import runs_on_labels  # noqa: E402
import shell_invocations  # noqa: E402
import workflow_jobs  # noqa: E402

# The self-hosted Linux labels whose slots run under a cgroup memory.max (scripts/ci/cargo-mem-jobs.sh).
CAPPED = frozenset({"cmux-linux", "cmux-fleet-linux-x64"})
SCRIPT = "scripts/ci/cargo-mem-env.sh"
FIX = f'source "$GITHUB_WORKSPACE/{SCRIPT}"'
# cargo subcommands that compile the workspace (or a tool) at -j<threads>.
HEAVY = frozenset({"build", "b", "test", "t", "run", "r", "clippy", "check", "c", "nextest", "install", "bench",
                   "doc", "rustc", "zigbuild", "llvm-cov", "ndk"})
NEXTEST_HEAVY = frozenset({"run", "r", "archive", "list"})
GLOBAL_VALUE_OPTIONS = frozenset({"-C", "--config", "-Z", "--color"})
SOURCED = re.compile(r"(?m)^[^#\n]*?(?:(?<![\w.-])source|(?:^|[;&|(]\s*|^\s*)\.)\s+\S*cargo-mem-env\.sh\b")
ALLOW = re.compile(r"#[ \t]*cargo-mem-allow:[ \t]*(\S.*)")
CARGO_LINE = re.compile(r"(?<![\w./-])(?:\S*/)?cargo(?:\s+\+\S+)?(?:\s+(?:-\S+|--config\s+\S+))*\s+(\w[\w-]*)")
POOL = re.compile(r"fromJSON\(vars\.RUNNER_POOLS\)\.([a-z0-9_]+)")
OTHER_VARIABLE = re.compile(r"(?:fromJSON\()?vars\.[A-Za-z0-9_]+\)?")


def cargo_subcommand(words: list[str]) -> str | None:
    """The heavy subcommand a `cargo ...` command runs (`nextest` only for `nextest run|archive|list`), or None."""
    rest = [w for w in words[1:]]
    i = 0
    while i < len(rest):
        word = rest[i]
        if word.startswith("+"):
            i += 1
        elif word in GLOBAL_VALUE_OPTIONS:
            i += 2
        elif word.startswith("-"):
            i += 1
        else:
            break
    if i >= len(rest) or rest[i] not in HEAVY:
        return None
    if rest[i] == "nextest":
        tail = [w for w in rest[i + 1:] if not w.startswith("-")]
        return "nextest" if tail and tail[0] in NEXTEST_HEAVY else None
    return rest[i]


def heavy_cargo(run: str) -> list[str]:
    """The heavy cargo subcommands `run` may run."""
    found = []
    for invocation in shell_invocations.may_run(run):
        if invocation.words and invocation.words[0].rsplit("/", 1)[-1] == "cargo":
            sub = cargo_subcommand(invocation.words)
            if sub:
                found.append(sub)
    return found


def first_cargo_line(run: str) -> int | None:
    """The 0-based line of `run` holding its first heavy cargo command, comments skipped (None when no line reads
    as one: the command is built across lines)."""
    for index, line in enumerate(run.splitlines()):
        code = line.split("#", 1)[0] if line.lstrip().startswith("#") else line
        for match in CARGO_LINE.finditer(code):
            if match.group(1) in HEAVY:
                return index
    return None


def step_problem(run: str) -> str | None:
    """Why this run text needs the fix, or None when it compiles nothing heavy, sources the script first, or carries
    a reasoned allow comment."""
    subs = heavy_cargo(run)
    if not subs:
        return None
    allow = ALLOW.search(run)
    if allow and allow.group(1).strip():
        return None
    sourced = SOURCED.search(run)
    first = first_cargo_line(run)
    if sourced is not None:
        if first is None or run[: sourced.start()].count("\n") < first:
            return None
        return f"sources {SCRIPT} only after its first `cargo {subs[0]}`"
    return f"runs `cargo {subs[0]}` without sourcing {SCRIPT}"


def capped_labels(job: Mapping[str, Any], workflow: str, workflows: workflow_jobs.Workflows,
                  root: Path) -> list[str]:
    """Why the job's runs-on can land on a memory-capped slot (a label, a pool, an unresolved part), or []."""
    values, unresolved = workflow_jobs.runs_on_values(job, workflow, workflows)
    why = sorted(values & CAPPED)
    pools = runs_on_labels.declared_pools(root)
    for term in sorted(unresolved):
        text = term.strip()
        pool = POOL.fullmatch(text)
        if pool:
            if set(pools.get(pool.group(1), ())) & CAPPED:
                why.append(f"pool {pool.group(1)}")
        elif text == "vars.LINUX_RUNNER":
            why.append("vars.LINUX_RUNNER")
        elif not OTHER_VARIABLE.fullmatch(text):
            why.append(f"unresolved {text}")
    return why


def _node(mapping: yaml.Node | None, key: str) -> yaml.Node | None:
    if not isinstance(mapping, yaml.MappingNode):
        return None
    for k, v in mapping.value:
        if isinstance(k, yaml.ScalarNode) and k.value == key:
            return v
    return None


def run_lines(text: str, steps_path: tuple[str, ...]) -> dict[tuple[str, int], int]:
    """(job id or '', step index) -> the 1-based file line of that step's `run:` text's first line."""
    root = yaml.compose(text, Loader=yaml.SafeLoader)
    out: dict[tuple[str, int], int] = {}

    def steps_of(owner: yaml.Node | None, key: str) -> None:
        steps = _node(owner, "steps")
        if not isinstance(steps, yaml.SequenceNode):
            return
        for index, step in enumerate(steps.value):
            run = _node(step, "run")
            if isinstance(run, yaml.ScalarNode):
                block = run.style in ("|", ">")
                out[(key, index)] = run.start_mark.line + (2 if block else 1)

    if steps_path == ("runs",):
        steps_of(_node(root, "runs"), "")
    else:
        jobs = _node(root, "jobs")
        if isinstance(jobs, yaml.MappingNode):
            for k, v in jobs.value:
                steps_of(v, k.value)
    return out


def _steps(owner: Mapping[str, Any]) -> Iterator[tuple[int, Mapping[str, Any]]]:
    for index, step in enumerate(owner.get("steps") or []):
        if isinstance(step, Mapping) and isinstance(step.get("run"), str):
            yield index, step


def step_label(step: Mapping[str, Any], index: int) -> str:
    return str(step.get("name") or step.get("id") or f"step {index + 1}")


def problems(root: Path = ROOT) -> list[str]:
    workflow_dir = root / ".github" / "workflows"
    paths = sorted(workflow_dir.glob("*.y*ml"))
    documents = {p.name: workflow_jobs.document(p) for p in paths}
    texts = {p.name: p.read_text(encoding="utf-8") for p in paths}
    workflows = workflow_jobs.Workflows(documents)
    out: list[str] = []
    actions: dict[str, list[str]] = {}
    for name, document in documents.items():
        lines = run_lines(texts[name], ("jobs",))
        for job_id, job in (document.get("jobs") or {}).items():
            if not isinstance(job, Mapping):
                continue
            uses = [s.get("uses") for s in job.get("steps") or [] if isinstance(s, Mapping)]
            locals_ = [u.split("@", 1)[0][2:] for u in uses if isinstance(u, str) and u.startswith("./.github/actions/")]
            if not job.get("steps"):
                continue
            why = None
            for index, step in _steps(job):
                problem = step_problem(step["run"])
                if problem is None:
                    continue
                if why is None:
                    why = capped_labels(job, name, workflows, root)
                if not why:
                    break
                line = lines.get((str(job_id), index), 0) + (first_cargo_line(step["run"]) or 0)
                out.append(
                    f".github/workflows/{name}:{line}: job {job_id}, step {step_label(step, index)!r} {problem}; its "
                    f"runs-on can be memory-capped ({', '.join(why)}). Fix: add `{FIX}` before the first cargo "
                    f"command (or, if it compiles nothing heavy, `# cargo-mem-allow: <why>`).")
            if locals_:
                why = why if why is not None else capped_labels(job, name, workflows, root)
                if why:
                    for action in locals_:
                        actions.setdefault(action.rstrip("/"), []).append(f"{name} job {job_id}")
    for action, users in sorted(actions.items()):
        for file_name in ("action.yml", "action.yaml"):
            path = root / action / file_name
            if path.is_file():
                break
        else:
            continue
        text = path.read_text(encoding="utf-8")
        runs = (yaml.safe_load(text) or {}).get("runs") or {}
        lines = run_lines(text, ("runs",))
        for index, step in _steps(runs):
            problem = step_problem(step["run"])
            if problem is None:
                continue
            out.append(
                f"{action}/{file_name}:{lines.get(('', index), 0) + (first_cargo_line(step['run']) or 0)}: step {step_label(step, index)!r} {problem}; it is "
                f"used by {users[0]} (+{len(users) - 1} more), whose runs-on can be memory-capped. Fix: add `{FIX}` "
                f"before the first cargo command (or, if it compiles nothing heavy, `# cargo-mem-allow: <why>`).")
    return out


def self_test() -> None:
    """Fixtures: a capped job's bare cargo test fails; sourcing first, an allow comment, an uncapped job, a cargo
    in a comment or an echo, and `cargo nextest --version` pass; sourcing after the cargo fails."""
    assert cargo_subcommand(["cargo", "+nightly", "--locked", "build", "-p", "x"]) == "build"
    assert cargo_subcommand(["cargo", "-C", "dir", "test"]) == "test"
    assert cargo_subcommand(["cargo", "nextest", "--version"]) is None
    assert cargo_subcommand(["cargo", "nextest", "run", "--profile", "ci"]) == "nextest"
    assert cargo_subcommand(["cargo", "fmt", "--check"]) is None
    assert cargo_subcommand(["cargo", "metadata"]) is None
    assert step_problem("echo cargo build\n# cargo test\n") is None
    assert step_problem("cargo test -p x\n") is not None
    assert step_problem(f"set -e\n{FIX}\ncargo test -p x\n") is None
    assert step_problem(f'. "$GITHUB_WORKSPACE/{SCRIPT}"\ncargo build\n') is None
    assert step_problem(f"cargo build\n{FIX}\n") is not None
    assert step_problem("# cargo-mem-allow: builds a 3-crate tool\ncargo install x\n") is None
    assert step_problem("# cargo-mem-allow:\ncargo install x\n") is not None
    assert step_problem("timeout 900 \\\n  cargo build -p x\n") is not None
    capped = "runs-on: ${{ github.repository_owner != 'manaflow-ai' && 'ubuntu-24.04' || 'cmux-linux' }}"
    workflow = (
        "name: fixture\non: push\njobs:\n"
        f"  capped:\n    {capped}\n    steps:\n"
        "      - name: Build it\n        run: |\n          set -euo pipefail\n          cargo build -p acpmux\n"
        f"      - name: Sourced\n        run: |\n          {FIX}\n          cargo test -p acpmux\n"
        "  hosted:\n    runs-on: blacksmith-16vcpu-ubuntu-2404\n    steps:\n"
        "      - run: cargo test -p acpmux\n"
        "  pooled:\n    runs-on: ${{ fromJSON(vars.RUNNER_POOLS).linux_32 }}\n    steps:\n"
        "      - uses: ./.github/actions/build-it\n"
        "      - run: cargo clippy -p acpmux\n"
        "  windows:\n    runs-on: ${{ vars.WINDOWS_RUNNER || 'windows-2025' }}\n    steps:\n"
        "      - run: cargo test -p acpmux\n"
    )
    action = ("name: build-it\nruns:\n  using: composite\n  steps:\n"
              "    - shell: bash\n      run: |\n        cargo build --release -p cmux-shotdiff\n")
    with tempfile.TemporaryDirectory() as directory:
        root = Path(directory)
        (root / ".github" / "workflows").mkdir(parents=True)
        (root / ".github" / "actions" / "build-it").mkdir(parents=True)
        (root / ".github" / "workflows" / "fixture.yml").write_text(workflow, encoding="utf-8")
        (root / ".github" / "actions" / "build-it" / "action.yml").write_text(action, encoding="utf-8")
        (root / ".github" / "runners.json").write_text(
            '{"pools": {"linux_32": {"members": ["cmux-fleet-linux-x64", "blacksmith-32vcpu-ubuntu-2404"]}}}',
            encoding="utf-8")
        got = problems(root)
    assert len(got) == 3, got
    assert got[0].startswith(".github/workflows/fixture.yml:10: job capped, step 'Build it' runs `cargo build`"), got
    assert "(cmux-linux)" in got[0] and FIX in got[0], got
    assert got[1].startswith(".github/workflows/fixture.yml:23: job pooled, step 'step 2' runs `cargo clippy`"), got
    assert "pool linux_32" in got[1], got
    assert got[2].startswith(".github/actions/build-it/action.yml:7: step 'step 1' runs `cargo build`"), got


def main() -> int:
    self_test()
    found = problems()
    if found:
        print("\n".join(found))
        print(f"{len(found)} cargo step(s) can run on a memory-capped slot without {SCRIPT} "
              "(the kernel SIGKILLs rustc there: run 46181076635)")
        return 1
    print(f"ok: every cargo compile step a memory-capped runner can take sources {SCRIPT}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
