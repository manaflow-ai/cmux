#!/usr/bin/env python3
"""Run the Python tests that read a file this change edits: python_tests_reading_changes.py [--paths-file F] [--list]

A pull request that edits a file a Python test reads (a workflow's matrix, docs/privacy.md's generated table) but
not the test, and routes no step that runs the test, merges green and reds the base: #66350 (ci-web.yml's shard
matrix, tests/test_ci_step_table.py) and #66095 (docs/privacy.md, tests/test_egress_gate.py). ci/steps.toml `inputs`
are kept by hand and drift from what the tests read; this step derives the map instead, where it is used: the map
(INPUTS, the step's `inputs_from`) is built from the tree by ci_steps.load (derived_inputs), never committed. A
committed copy drifted on every base merge and refused the pull request until someone ran --write by hand (Leo,
2026-10-21: "don't commit generatable files"; cmuxterm-hq RFD 0048). scripts/ci/focused_tests.py
selects, for each changed path, the tests that name it, import it, or read it (a path or an enumerated folder they
spell, through the tests/ helpers they import: test_reads()), and this runs the selected linux-guard ones.
Detector: tests/test_python_tests_reading_changes.py fails when a test reading a file is not selected for it.

The change comes from $CI_PATHS_FILE (ci/run sets it), --paths-file, or the merge commit's diff against its first
parent. Nothing selected is a pass.
"""
from __future__ import annotations

import argparse
from collections.abc import Iterable, Mapping, Sequence
import inspect
import json
import os
import re
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts" / "ci"))
import focused_tests  # noqa: E402
import run_python_test_lane  # noqa: E402
from run_python_test_lane import recorded_seconds, shard, shard_argument  # noqa: E402

LANE = "linux-guard"
# The step's `inputs_from`: every path a linux-guard test reads. Built, gitignored; ci_steps.BUILT_INPUTS names the
# function that builds it. --write writes it for a look; nothing reads the file.
INPUTS = "ci/test-reads.txt"
HEAD_OUT_ENV = "CMUX_NEW_RED_ONLY_HEAD_OUT"
RECHECK_ENV = "CMUX_NEW_RED_ONLY_RECHECK_PATHS"
SHARD_ENV = "CMUX_PYTHON_CHANGED_SHARD"
COVERED_ENV = "CI_COVERED_PYTHON_TESTS"
# Four duration-balanced shards (python-tests-reading-changes-1..4) run at once in one linux job, beside its other
# steps, so each takes its share of the CPUs the job may use, at most MAX_JOBS. Each took min(8, os.cpu_count())
# workers before: 32 test processes, plus unittest_shard fan-out, on a pool slot of 8 vCPUs. A pull request that edits a
# workflow selects ~200 tests, and every shard hit its budget with tests killed mid-run (exit 124, not a red): cmux#81673
# job 150752143446 (61 files), and the same on three other runners that day.
MAX_JOBS = 8
CGROUP_ROOT = Path("/sys/fs/cgroup")
PROC_CGROUP = Path("/proc/self/cgroup")
_HEADER_RE = re.compile(r"^==> (\S+) (ok|FAILED \(exit -?\d+\)) in [0-9.]+s$")
_SUMMARY_HEADER_RE = re.compile(r"^==> \d+ tests in [0-9.]+s ")
_FAILED_SUMMARY_RE = re.compile(r"^FAILED: (\S+) \(exit -?\d+\)$")
# Mirror new_red_only.sh's red_lines() if/elif branches (`^red: ` takes precedence over test-id lines,
# splitting strictly on `\n` and using `[^ ]+::` to match grep -E) so base narrowing never omits a
# passing test when new_red_only.sh falls back to free-text line diffing.
_RED_LINE_RE = re.compile(r"^red: ")
_TEST_ID_RE = re.compile(r"^(?:(FAIL|ERROR): |(FAILED|ERROR) [^ ]+::|not ok [0-9]+|FAILED:? [^ ]+ \(exit -?[0-9]+\)$)")
_TIMEOUT_FOOTER_RE = re.compile(r"^run_python_test_lane: killed after [0-9]+s timeout$")
_TRACEBACK_RE = re.compile(r"^Traceback \(most recent call last\):$")
_ASSERTION_ERROR_RE = re.compile(r"^AssertionError(?:: |$)")


def _supports_keyword(function: object, keyword: str) -> bool:
    """Whether a focused-tests helper accepts a keyword added after older cmux trees."""
    try:
        return keyword in inspect.signature(function).parameters
    except (TypeError, ValueError):
        return False


def _tracked_inventory(root: Path) -> list[str] | None:
    """Use the shared Git listing when the checkout has the newer focused-tests API."""
    getter = getattr(focused_tests, "tracked_inventory", None)
    return getter(root) if callable(getter) else None


def _python_modules(root: Path, inventory: list[str] | None) -> dict[str, list[str]]:
    helper = focused_tests.python_modules
    if inventory is not None and _supports_keyword(helper, "inventory"):
        return helper(root, inventory=inventory)
    return helper(root)


def _test_reads(root: Path, corpus: dict[str, str], modules: dict[str, list[str]],
                inventory: list[str] | None) -> dict[str, set[str]]:
    helper = focused_tests.test_reads
    if inventory is not None and _supports_keyword(helper, "inventory"):
        return helper(root, corpus, modules, inventory=inventory)
    return helper(root, corpus, modules)


def derived_inputs(root: Path = ROOT) -> list[str]:
    """The globs the step routes on: a file a linux-guard test reads, `dir/**` for a small folder it enumerates."""
    registry = focused_tests.lanes(root)
    corpus = {test: text for test, text in focused_tests.python_tests(root).items()
              if registry.get(test, ("",))[0] == LANE}
    if not corpus:
        return []
    # Keep the full module index: an eligible test can read through a helper
    # that is itself unregistered or registered in another lane.
    # Only the module index, from git's listing: no scripts/ file is read, so a route job's sparse checkout
    # (ci_steps.BUILT_INPUTS_SPARSE) derives the same list as a full one.
    inventory = _tracked_inventory(root)
    modules = _python_modules(root, inventory)
    reads = _test_reads(root, corpus, modules, inventory)
    paths = set().union(*reads.values())
    files = set(inventory if inventory is not None else focused_tests.tracked(root, "."))
    return sorted(f"{p}/**" if ((p not in files) if files else (root / p).is_dir()) else p for p in paths)


def render(root: Path = ROOT) -> str:
    return ("# Built by scripts/ci/python_tests_reading_changes.py --write, for a look (gitignored): every file (and\n"
            "# small folder, as dir/**) a linux-guard Python test reads. ci_steps.load builds the same list for\n"
            "# python-tests-reading-changes' `inputs_from`; nothing reads this file.\n"
            + "".join(f"{g}\n" for g in derived_inputs(root)))


# The lane's seconds before no more tests start (run_python_test_lane.py --budget; a running one gets 60 s more).
# The step (900 s) holds two runs, this one and new_red_only.sh's on the base when this one is red, each also
# selecting (about 50 s): 2 x (50 + 300 + 60) = 820 s. Without one, a wide base-tier selection (every path since the
# last green tip) ran past the step's 900 s and showed no verdict (base linux run 46582641561, 2026-12-01).
BUDGET_SECONDS = 300.0


def budget() -> float:
    try:
        value = float(os.environ.get("PYTHON_TESTS_READING_CHANGES_BUDGET", BUDGET_SECONDS))
    except ValueError:
        return BUDGET_SECONDS
    return value if 0 < value < float("inf") else BUDGET_SECONDS


def changed(paths_file: str | None) -> list[str]:
    if paths_file and Path(paths_file).is_file():
        return sorted({line.strip() for line in Path(paths_file).read_text().splitlines() if line.strip()})
    # In the base's own tree (scripts/ci/new_red_only.sh) HEAD is the base: CMUX_GUARDS_HEAD_SHA names the change's
    # head, and the base selects what the head selected. Without it the base diffed its own last commit, selected
    # none (0 of 187 when a workflow changed) and passed, so every red the base already had read as the change's own.
    head = (os.environ.get("CMUX_GUARDS_HEAD_SHA") or "").strip()
    if head:
        return focused_tests.changed_files(ROOT, "HEAD", head)
    return focused_tests.changed_files(ROOT, "HEAD^1", "HEAD")


def select(files: list[str], root: Path = ROOT, inventory: list[str] | None = None) -> list[dict]:
    kwargs: dict[str, object] = {"names_data": False}
    if _supports_keyword(focused_tests.plan, "python_only"):
        kwargs["python_only"] = True
    if inventory is not None and _supports_keyword(focused_tests.plan, "inventory"):
        kwargs["inventory"] = inventory
    plan = focused_tests.plan(root, files, **kwargs)
    return [t for t in plan["python"] if t["lane"] == LANE]


# On a feat-cmux-next push, ci/run routes by the paths changed since the last green tip, and while the base is red
# that is days of merges: run 47606704451 (2026-12-06) selected about 800 tests, ran past the step's 900 s with 4
# reported, and left the base with no verdict on any of them. A pull request that touches .github/workflows then
# fails python-tests-reading-changes on tests red on the base (cmux#75381: test_ci_change_areas,
# test_ci_api_call_log_bootstrap, test_ci_checkout_lean, test_ci_cargo_delta_matched_entry), and base_red_excuse
# finds no base red to compare with, because the base run never reached them. Past CAP tests a push runs the tests
# its own merge reaches instead (HEAD^1..HEAD, what that pull request's own step ran; a merge that touches one
# workflow selects about 185), so each merge's readers get a base verdict and the merge that breaks one goes red on
# the base, under its own commit.
CAP = 250


def own_merge_files(root: Path = ROOT) -> list[str] | None:
    """The paths the change's own merge commit touches (its first parent to it), or None when they cannot be read.

    In the base's own tree (scripts/ci/new_red_only.sh) HEAD is the base, so HEAD^1..HEAD is the base's own last
    merge, not the change's: CMUX_GUARDS_HEAD_SHA names the change's head, and the base replay takes the same merge
    paths the head run took. A base tree from a shallow fetch also has no HEAD^1 at all: cmux#81951 (2026-12-14,
    cmuxterm-hq run 49228227946) crashed there with `git diff HEAD^1...HEAD` exit 128, the traceback was the whole
    base output, and the base's 11 shared failure lines read as the change's own. A diff git cannot answer keeps
    the caller's paths (None), never a crash."""
    head = (os.environ.get("CMUX_GUARDS_HEAD_SHA") or "").strip() or "HEAD"
    try:
        return focused_tests.changed_files(root, f"{head}^1", head)
    except (subprocess.CalledProcessError, OSError) as error:
        print(f"own merge paths unreadable ({head}^1...{head}: {error}); keeping the routed paths", file=sys.stderr)
        return None


def base_push_files(event: str, files: list[str], tests: list[dict], own: list[str] | None,
                    cap: int = CAP) -> list[str] | None:
    """The paths a push run should select from instead of FILES, or None to keep them: a push whose FILES select more
    than CAP tests takes its own merge's paths OWN."""
    if event == "pull_request" or len(tests) <= cap or not own:
        return None
    return own


def usable_cpus(proc_cgroup: Path = PROC_CGROUP, cgroup_root: Path = CGROUP_ROOT) -> int:  # as ci_process_tree's
    """The CPUs this process may run on: its affinity set, under every cgroup v2 cpu.max quota on its path (a pool
    slot's cmux-ci.slice CPUQuota) and any CMUX_CI_CPU_BUDGET grant the fleet worker sets, not the host's thread count
    os.cpu_count() reads."""
    try:
        cpus = len(os.sched_getaffinity(0))
    except (AttributeError, OSError):
        cpus = os.cpu_count() or 1
    raw_budget = (os.environ.get("CMUX_CI_CPU_BUDGET") or "").strip()
    if raw_budget.isdigit() and int(raw_budget) > 0:
        cpus = min(cpus, int(raw_budget))
    try:
        rel = next(line.split(":", 2)[2] for line in proc_cgroup.read_text().splitlines() if line.startswith("0::"))
    except (OSError, StopIteration, IndexError):
        return max(1, cpus)
    node = cgroup_root / rel.strip().lstrip("/")
    while True:
        try:
            quota, period = (node / "cpu.max").read_text().split()[:2]
            if quota != "max":
                cpus = min(cpus, max(1, int(quota) // int(period)))
        except (OSError, ValueError):
            pass
        if node == cgroup_root or node.parent == node:
            break
        node = node.parent
    return max(1, cpus)


SOLO_HEAVY_TEST_MIN_SECONDS = 120.0
SOLO_HEAVY_MAX_JOBS = 6


def worker_jobs(cpu_count: int | None = None, shards: int = 1) -> int:
    """Tests one shard runs at once: its 1/SHARDS of CPU_COUNT, at least one, at most MAX_JOBS."""
    return max(1, min(MAX_JOBS, (cpu_count or 1) // max(1, shards)))


def shard_worker_jobs(
    tests: Sequence[Mapping[str, object]],
    cpu_count: int | None = None,
    shards: int = 1,
    seconds: Mapping[str, float] | None = None,
    root: Path = ROOT,
) -> int:
    """worker_jobs, boosted when a shard holds only a single long unittest_shard-capable suite.

    When python-tests-reading-changes-1..4 split across 4 shards on an 8-vCPU runner, LPT sharding puts a
    single 500s suite (such as tests/test_cmux_next_prepush_gate.py) alone in shard 1 while shards 2..4
    finish in ~35s. Capping shard 1 at cpu_count // 4 = 2 leaves 6 CPUs idle for >2 min; granting up to
    SOLO_HEAVY_MAX_JOBS lets run_python_test_lane.py fan that solo suite across idle CPUs without raising
    concurrency for multi-test shards."""
    base = worker_jobs(cpu_count, shards)
    cpus = max(1, cpu_count or 1)
    if shards <= 1 or len(tests) != 1 or cpus <= base:
        return base
    path = str(tests[0].get("path") or "")
    if not path:
        return base
    rec = seconds if seconds is not None else _recorded_seconds_for(root)
    if rec.get(path, 0.0) < SOLO_HEAVY_TEST_MIN_SECONDS:
        return base
    try:
        from run_python_test_lane import supports_unittest_shard
    except ImportError:
        return base
    if not supports_unittest_shard(root / path):
        return base
    return min(MAX_JOBS, SOLO_HEAVY_MAX_JOBS, cpus)


def head_failed_paths(head_out: Path) -> set[str] | None:
    """Return test paths needed for new_red_only.sh's base comparison pass, or None to run all.

    Fails closed (returns None) unless HEAD_OUT contains a complete run_python_test_lane.py run
    (exactly one summary footer, no duplicate/nested headers, no unattributed structured lines),
    at least one failing test, and at least one structured/test-id failure line matching
    new_red_only.sh's red_lines() filter. Mirrors red_lines()'s `^red: ` precedence over test-id
    lines and retains any passing test whose block emitted a matching line.
    """
    try:
        # Read raw bytes so universal newlines do not turn bare `\r` into `\n`
        # (grep -E in new_red_only.sh splits strictly on LF).
        text = head_out.read_bytes().decode("utf-8", errors="replace")
    except OSError:
        return None
    failed: set[str] = set()
    summary_failed: set[str] = set()
    seen_headers: set[str] = set()
    red_paths: set[str] = set()
    test_id_paths: set[str] = set()
    traceback_paths: set[str] = set()
    structured_failure_paths: set[str] = set()
    current_path: str | None = None
    in_summary = False
    summary_count = 0
    for line in text.split("\n"):
        if _SUMMARY_HEADER_RE.match(line):
            summary_count += 1
            if summary_count > 1:
                return None
            current_path = None
            in_summary = True
            continue
        header = _HEADER_RE.match(line)
        if header:
            path = header.group(1)
            if path in seen_headers or in_summary:
                return None
            seen_headers.add(path)
            current_path = path
            if header.group(2) != "ok":
                failed.add(path)
            continue
        if in_summary:
            summary = _FAILED_SUMMARY_RE.match(line)
            if summary:
                path = summary.group(1)
                failed.add(path)
                summary_failed.add(path)
                continue
        if _RED_LINE_RE.match(line):
            if current_path is None:
                return None
            red_paths.add(current_path)
        elif _TEST_ID_RE.match(line):
            if current_path is None:
                return None
            test_id_paths.add(current_path)
        elif current_path is not None and current_path in failed and "\r" not in line:
            # Clean runner timeout footer (`exit 124`) or Python `Traceback` + `AssertionError`
            # inside a failed test block: new_red_only.sh stays in test-id mode via the summary's
            # `FAILED: <path> (exit <N>)` line. Unstructured crashes (e.g. SyntaxError) and
            # bare `\r` before FAIL: stay fail-closed (returning None).
            if _TIMEOUT_FOOTER_RE.match(line):
                structured_failure_paths.add(current_path)
            elif _TRACEBACK_RE.match(line):
                traceback_paths.add(current_path)
            elif current_path in traceback_paths and _ASSERTION_ERROR_RE.match(line):
                structured_failure_paths.add(current_path)
    if summary_count != 1 or not failed:
        return None
    if red_paths:
        return failed | red_paths
    if test_id_paths:
        return failed | test_id_paths
    if structured_failure_paths & summary_failed:
        return failed
    return None


def covered_paths(path: str | None) -> set[str]:
    """Return tests/test_*.py paths already covered by sibling blocking steps in the same job."""
    if os.environ.get("CMUX_DEDUP_COVERED_TESTS", "1") == "0" or not path:
        return set()
    try:
        return {line.strip() for line in Path(path).read_text(encoding="utf-8").splitlines() if line.strip()}
    except OSError:
        return set()


def exclude_covered(tests: list[dict], covered: set[str]) -> tuple[list[dict], int]:
    """Drop tests already covered by sibling blocking steps in the same job."""
    if not covered:
        return tests, 0
    kept = [t for t in tests if t["path"] not in covered]
    return kept, len(tests) - len(kept)


def narrow_base_tests(tests: list[dict], head_out: str | None) -> list[dict]:
    if not head_out:
        return tests
    needed = head_failed_paths(Path(head_out))
    if needed is None:
        return tests
    return [t for t in tests if t["path"] in needed]


_SHARD_FLAG_RE = re.compile(r"--shard(?:=|\s+)(\d+/\d+)")
_DIFF_SENSITIVE_MARKERS = ("guard_delta", "CI_PATHS_FILE", "CMUX_GUARDS_BASE_SHA")


def parse_shard_spec(run: str, step_name: str, env: Mapping[str, str] | None = None) -> tuple[int, int] | None:
    """Parse `(shard_index, shard_count)` for a python-tests-reading-changes step, or None to fail closed."""
    raw = (env or {}).get(SHARD_ENV)
    if not raw:
        match = _SHARD_FLAG_RE.search(run or "")
        raw = match.group(1) if match else ""
    if raw:
        try:
            return shard_argument(raw)
        except argparse.ArgumentTypeError:
            return None
    if step_name == "python-tests-reading-changes":
        return (1, 1)
    return None


def _recorded_seconds_for(root: Path) -> dict[str, float]:
    if root.resolve() == ROOT.resolve():
        return recorded_seconds()
    sec_file = getattr(run_python_test_lane, "SECONDS_FILE", None)
    if sec_file is None:
        return {}
    try:
        rel = Path(sec_file).resolve().relative_to(ROOT.resolve())
        return {str(k): float(v) for k, v in json.loads((root / rel).read_text(encoding="utf-8")).items()}
    except (OSError, ValueError, AttributeError):
        return {}


def _as_input_glob(path: str, file_set: set[str], root: Path) -> str:
    clean = path.strip("/")
    if not clean:
        return ""
    if path.endswith("/") or ((clean not in file_set) if file_set else (root / clean).is_dir()):
        return f"{clean}/**"
    return clean


def shard_key_scopes(
    root: Path,
    steps: Sequence[tuple[str, str]],
    paths: Sequence[str],
    covered: Iterable[str],
    env: Mapping[str, str],
    inventory: list[str] | None = None,
) -> dict[str, tuple[tuple[str, ...], tuple[str, ...], bool]]:
    """Resolve per-shard `(selected_tests, extra_input_globs, reads_changed)` for `ci_steps.step_key`.

    Narrows each python-tests-reading-changes shard to ONLY the tests that shard executes plus the files
    those specific tests read, transitively import, name in BASENAME_DIRS, or match via
    focused-tests-extra.json. Fails closed (returns `{}` or omits a step) on recheck/base-comparison
    modes, push runs exceeding CAP (which switch to `own_merge_files()`), unparseable shard specs,
    or unreadable selected tests.
    """
    if not steps or env.get(RECHECK_ENV) or env.get(HEAD_OUT_ENV):
        return {}
    files = sorted({p.strip() for p in paths if p and p.strip()})
    tests = select(files, root=root, inventory=inventory)
    if env.get("CMUX_DEDUP_COVERED_TESTS", "1") != "0":
        covered_set = {p.strip() for p in covered if p and p.strip()}
        if covered_set:
            tests, _ = exclude_covered(tests, covered_set)
    event = env.get("GITHUB_EVENT_NAME", "pull_request")
    if event != "pull_request" and len(tests) > CAP:
        return {}

    all_selected_paths = [t["path"] for t in tests]
    seconds = _recorded_seconds_for(root) if all_selected_paths else {}
    per_step_selected: dict[str, tuple[str, ...]] = {}
    for step_name, step_run in steps:
        spec = parse_shard_spec(step_run, step_name, env)
        if spec is None:
            continue
        k, n = spec
        chosen = shard(all_selected_paths, seconds, k, n) if (n > 1 and all_selected_paths) else all_selected_paths
        per_step_selected[step_name] = tuple(sorted(chosen))

    if not per_step_selected:
        return {}

    union_selected = sorted({p for sel in per_step_selected.values() for p in sel})
    if not union_selected:
        return {step_name: ((), (), False) for step_name in per_step_selected}

    selected_texts: dict[str, str] = {}
    for test_path in union_selected:
        try:
            selected_texts[test_path] = (root / test_path).read_text(encoding="utf-8", errors="replace")
        except OSError:
            return {}

    inv = list(inventory) if inventory is not None else _tracked_inventory(root)
    file_set = set(inv or ())
    modules = _python_modules(root, inv)
    reads_by_test = _test_reads(root, selected_texts, modules, inv)

    extra_rules: list[dict] = []
    extra_file = root / focused_tests.EXTRA
    if extra_file.is_file():
        try:
            extra_rules = json.loads(extra_file.read_text(encoding="utf-8")).get("rules", [])
        except (OSError, ValueError):
            return {}
    extra_by_test: dict[str, set[str]] = {}
    for rule in extra_rules:
        prefix = rule.get("prefix")
        if not prefix:
            continue
        glob = _as_input_glob(prefix, file_set, root)
        if not glob:
            continue
        for test_path in rule.get("python", ()):
            if test_path in selected_texts:
                extra_by_test.setdefault(test_path, set()).add(glob)

    basename_candidates: list[tuple[str, str | None]] = [
        (p, focused_tests.distinctive(p))
        for p in (inv or ())
        if p.startswith(focused_tests.BASENAME_DIRS)
    ]
    basename_index = (
        focused_tests.BasenameCandidateIndex(basename_candidates)
        if hasattr(focused_tests, "BasenameCandidateIndex")
        else None
    )
    module_texts: dict[str, str] = {}
    module_imports_cache: dict[str, set[str]] = {}

    def _module_text(rel: str) -> str:
        if rel not in module_texts:
            if rel in selected_texts:
                module_texts[rel] = selected_texts[rel]
            else:
                try:
                    module_texts[rel] = (root / rel).read_text(encoding="utf-8", errors="replace")
                except OSError:
                    module_texts[rel] = ""
        return module_texts[rel]

    def _imports_of_path(rel: str) -> set[str]:
        if rel not in module_imports_cache:
            module_imports_cache[rel] = focused_tests.python_imports(_module_text(rel))
        return module_imports_cache[rel]

    per_test_globs: dict[str, set[str]] = {}
    per_test_diff_sensitive: dict[str, bool] = {}
    for test_path, text in selected_texts.items():
        globs: set[str] = {test_path}
        pending = set(_imports_of_path(test_path) & modules.keys())
        seen_stems: set[str] = set()
        helper_texts: list[str] = [text]
        while pending:
            stem = pending.pop()
            if stem in seen_stems:
                continue
            seen_stems.add(stem)
            for mod_path in modules.get(stem, ()):
                globs.add(mod_path)
                if mod_path.startswith("tests/"):
                    helper_texts.append(_module_text(mod_path))
                pending.update((_imports_of_path(mod_path) & modules.keys()) - seen_stems)
        for read_path in reads_by_test.get(test_path, ()):
            g = _as_input_glob(read_path, file_set, root)
            if g:
                globs.add(g)
        globs.update(extra_by_test.get(test_path, ()))
        combined = "\n".join(helper_texts)
        if basename_index is not None:
            globs.update(basename_index.match_text(combined, exclude=test_path))
        else:
            for cand_path, dist_name in basename_candidates:
                if cand_path != test_path and (cand_path in combined or (dist_name and dist_name in combined)):
                    globs.add(cand_path)
        per_test_globs[test_path] = globs
        per_test_diff_sensitive[test_path] = any(m in combined for m in _DIFF_SENSITIVE_MARKERS)

    scopes: dict[str, tuple[tuple[str, ...], tuple[str, ...], bool]] = {}
    for step_name, selected_paths in per_step_selected.items():
        if not selected_paths:
            scopes[step_name] = ((), (), False)
            continue
        globs = set().union(*(per_test_globs[t] for t in selected_paths))
        reads_changed = any(per_test_diff_sensitive[t] for t in selected_paths)
        if reads_changed:
            globs.update(files)
        scopes[step_name] = (selected_paths, tuple(sorted(globs)), reads_changed)
    return scopes


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--paths-file", default=os.environ.get("CI_PATHS_FILE"))
    parser.add_argument("--write", action="store_true", help=f"write {INPUTS} (gitignored) for a look")
    parser.add_argument("--list", action="store_true", help="print the selection, run nothing")
    parser.add_argument("--shard", type=shard_argument, default=os.environ.get(SHARD_ENV),
                        metavar="K/N", help=f"select one duration-balanced shard (also settable with {SHARD_ENV})")
    parser.add_argument("--no-prism-cache", action="store_true",
                        help="disable fail-open prismd Action Cache lookup/write in run_python_test_lane.py")
    args = parser.parse_args(argv)
    if args.write:
        (ROOT / INPUTS).write_text(render(), encoding="utf-8")
        return 0
    files = changed(args.paths_file)
    tests = select(files)
    covered = covered_paths(os.environ.get(COVERED_ENV))
    recheck = None if args.list else os.environ.get(RECHECK_ENV)
    if covered and not recheck:
        tests, skipped_covered = exclude_covered(tests, covered)
        if skipped_covered:
            print(f"dedup ({COVERED_ENV}): skipped {skipped_covered} test(s) already covered by sibling blocking steps in this job")
    head_out = os.environ.get(HEAD_OUT_ENV)
    if head_out and not args.list:
        narrowed = narrow_base_tests(tests, head_out)
        if len(narrowed) < len(tests):
            print(f"base comparison ({HEAD_OUT_ENV}): narrowing {len(tests)} selected {LANE} test(s) "
                  f"to {len(narrowed)} test(s) failing on head")
            tests = narrowed
    if recheck:
        # new_red_only.sh's second head run of the files that carry failures the base lacks (see recheck_alone).
        wanted = set(Path(recheck).read_text(encoding="utf-8").split())
        tests = [t for t in tests if t["path"] in wanted]
        print(f"head recheck ({RECHECK_ENV}): running {len(tests)} of the {len(wanted)} file(s) named, alone")
    event = os.environ.get("GITHUB_EVENT_NAME", "pull_request")
    if not recheck and event != "pull_request" and len(tests) > CAP:
        own = base_push_files(event, files, tests, own_merge_files())
        if own is not None:
            print(f"{len(files)} path(s) since the last green tip select {len(tests)} {LANE} tests, past the {CAP} "
                  f"a {event} run finishes in the step's time: selecting from this merge's own {len(own)} path(s)")
            files, tests = own, select(own)
            if covered:
                tests, skipped_own = exclude_covered(tests, covered)
                if skipped_own:
                    print(f"dedup ({COVERED_ENV}): skipped {skipped_own} test(s) already covered by sibling blocking steps in this job")
    # Base replay and head recheck already select by the head log. Rebalancing either selection can drop a
    # failed test the wrapper is trying to compare.
    if args.shard and (args.list or not (head_out or recheck)):
        paths = [t["path"] for t in tests]
        selected = set(shard(paths, recorded_seconds(), *args.shard))
        tests = [t for t in tests if t["path"] in selected]
    for t in tests:
        print(f"{t['path']}  <- {t['why']}")
    print(f"{len(files)} changed path(s) select {len(tests)} {LANE} test(s)")
    if args.list or not tests:
        return 0
    # A budget, so the run and new_red_only.sh's second run on the base both end inside the step's 900 s (BUDGET).
    jobs = 1 if recheck else shard_worker_jobs(tests, usable_cpus(), args.shard[1] if args.shard else 1)
    cmd = [sys.executable, str(ROOT / "scripts/ci/run_python_test_lane.py"), "--lane", LANE,
           "--jobs", str(jobs), "--budget", str(budget())]
    if args.no_prism_cache:
        cmd.append("--no-prism-cache")
    for t in tests:
        cmd += ["--path", t["path"]]
    child_env = {k: v for k, v in os.environ.items() if k not in (HEAD_OUT_ENV, SHARD_ENV, COVERED_ENV)}
    # Keep the selection list from splitting the first test header in a captured log.
    sys.stdout.flush()
    return subprocess.run(cmd, cwd=ROOT, env=child_env).returncode


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))

