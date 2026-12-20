#!/usr/bin/env python3
"""No guard under tests/ reads a job's runs-on, environment, env or secrets raw: it reads them through
tests/workflow_jobs.py (resolve, runs_on_cells, environment_values, effective_env, effective_secrets).

A raw read fails open. `job["runs-on"]` is one string, so `${{ matrix.runner }}` hides every cell from a
route guard; `job["environment"]` is compared as written, so `Release` is not `release`; `job["env"]` misses
the workflow-level env every job inherits; `job.get("secrets")` stops at a `secrets: inherit` call. The resolve
step expands, normalizes and follows each of these, and names what it cannot read so the guard fails closed.

The detector parses every Python file under tests/ and names, by file and line:
- a read (`X["key"]`, `X.get("key")`, `"key" in X`) of runs-on, environment, env or secrets where X is a job: a
  loop or comprehension variable over a jobs mapping, a function parameter named `job`, `*_job` or `job_*`, a
  local or attribute named that way, a name bound to a jobs lookup (`build = doc["jobs"]["build"]`), or the
  lookup itself (`doc["jobs"]["build"]["runs-on"]`);
- a copy of a job by `{**job}` or `dict(job)`, which drops the workflow env and document a workflow_jobs.Job
  carries (copy with workflow_jobs.copy_job).
Writes (`job["runs-on"] = ...` in a fixture) are not reads. workflow_jobs.py itself is where the reads live.

ALLOWED is for a read that is not a guard's; each entry gives its reason, and an entry that no longer matches a
read fails. It also checks workflow_jobs.UNRESOLVED_MATRICES: an entry whose job is gone, or whose matrix now
resolves, fails.

runs-on has a stricter lint (RawRunsOnReads), because the job heuristic above misses a job reached through a name
it does not know (`build = JOBS.get("build-nightly-deltas")`; #40846 review F1): no Python file under tests/ or
scripts/ci/ reads the key `runs-on` from anything (`X["runs-on"]`, `X.get("runs-on")`, `.pop` / `.setdefault`,
`"runs-on" in X`) outside RUNS_ON_READERS, which is tests/workflow_jobs.py and may only shrink. scripts/ci/ is in
scope because it is CI-run code: a hand parse there misroutes jobs the same way. Read runs_on_cells, runs_on_values or
single_runs_on instead; a fixture keeps the route it writes in a local. Writes and dict-literal keys are not reads.
"""

from __future__ import annotations

import ast
import re
import sys
import unittest
from collections.abc import Iterable, Iterator
from pathlib import Path
from unittest import mock

TESTS = Path(__file__).resolve().parent
ROOT = TESTS.parent
sys.path.insert(0, str(TESTS))

import workflow_jobs  # noqa: E402

KEYS = frozenset({"runs-on", "environment", "env", "secrets"})
JOB_NAME = re.compile(r"(?:job|[A-Za-z0-9_]+_job|job_[A-Za-z0-9_]+)")
# A jobs mapping or a lookup in one: `jobs`, `self.jobs`, `doc["jobs"]`, `workflow_jobs.jobs(path)`.
JOBS_SOURCE = re.compile(r"(?:\bjobs\b|\[\s*['\"]jobs['\"]\s*\])")
JOBS_LOOKUP = re.compile(r"(?:\bjobs\b|\[\s*['\"]jobs['\"]\s*\]|\.get\(\s*['\"]jobs['\"][^()]*\)|\bjobs\([^)]*\))"
                         r"\s*(?:\[[^\[\]]+\]|\.get\([^()]*\))$")
# A value read from a job's steps is a step (`place = next(s for s in job["steps"] if ...)`): its env is the step's.
STEPS = re.compile(r"\bsteps\b")

# (file relative to tests/, the read as ast.unparse writes it): reason.
ALLOWED: dict[tuple[str, str], str] = {
    # The pre-fix reader the mutation test patches in: it reads the raw field on purpose, to show a fixture fails
    # without workflow_jobs.
    ("test_ci_job_list_fixture_mutations.py", "job.get('environment')"):
        "PreFixReader models the pre-fix literal environment read",
    ("test_ci_job_list_fixture_mutations.py", "{**job}"):
        "_plain_copy models the pre-fix job copy, which drops the workflow env, to show copy_job is needed",
    # Not workflow jobs: GitHub API job records and other dicts a test happens to name `job` or iterate as jobs.
    ("test_base_red_excuse.py", "dict(job, run_attempt=number)"): "a GitHub REST API job record (name, conclusion, run_attempt), not a workflow job",
    ("test_base_red_excuse.py", "{k: v for k, v in job.items() if k != 'run_id'}"): "a GitHub REST API job record (name, conclusion, run_attempt), not a workflow job",
    ('test_base_red_excuse.py', 'dict(base_job, id=2, run_id=20, head_sha=BASE_SHA)'):
        'a GitHub REST API job record (name, conclusion, run_attempt), not a workflow job',
    ('test_base_red_excuse.py', "dict(github.jobs[2], conclusion='success', steps=[dict(step, conclusion='success' if step['name'] == PrOnlyStepGitHub.LIVE else step['conclusion']) for step in github.jobs[2]['steps']])"):
        'a GitHub REST API job record (name, conclusion, run_attempt), not a workflow job',
    ('test_base_red_excuse.py', "dict(job, conclusion='success')"):
        'a GitHub REST API job record (name, conclusion, run_attempt), not a workflow job',
    ('test_base_red_excuse.py', 'dict(job, id=1, run_id=10, head_sha=HEAD)'):
        'a GitHub REST API job record (name, conclusion, run_attempt), not a workflow job',
    ('test_base_red_excuse.py', "dict(job, id=2, run_id=20, head_sha=BASE_SHA, conclusion='success', steps=green)"):
        'a GitHub REST API job record (name, conclusion, run_attempt), not a workflow job',
    ('test_base_red_excuse.py', "dict(self.gh.jobs[2], conclusion='success', steps=[dict(step, conclusion='success') for step in self.gh.jobs[2]['steps']])"):
        'a GitHub REST API job record (name, conclusion, run_attempt), not a workflow job',
    ('test_base_red_excuse.py', 'dict(self.gh.jobs[1], steps=framed_steps(steps))'):
        'a GitHub REST API job record (name, conclusion, run_attempt), not a workflow job',
    ('test_base_red_excuse.py', 'dict(job)'):
        'a GitHub REST API job record (name, conclusion, run_attempt), not a workflow job' + " (the fake GitHub's jobs listing)",
    ('test_base_red_excuse.py', 'dict(job, name=name)'):
        'a GitHub REST API job record (name, conclusion, run_attempt), not a workflow job',
    ('test_base_red_excuse.py', "dict(self.gh.jobs[2], steps=[{'number': 1, 'name': 'Set up job', 'status': 'completed', 'conclusion': 'success', 'started_at': '2026-10-30T23:15:20Z', 'completed_at': '2026-10-30T23:15:30Z'}, {'number': 2, 'name': 'swift test (macOS)', 'status': 'completed', 'conclusion': 'success', 'started_at': '2026-10-30T23:15:31Z', 'completed_at': '2026-10-30T23:16:37Z'}, {'number': 3, 'name': self.STEP, 'status': 'completed', 'conclusion': 'failure', 'started_at': '2026-10-30T23:16:38Z', 'completed_at': '2026-10-30T23:29:27Z'}, {'number': 4, 'name': 'Complete job', 'status': 'completed', 'conclusion': 'success', 'started_at': '2026-10-30T23:29:27Z', 'completed_at': '2026-10-30T23:29:27Z'}])"):
        'a GitHub REST API job record (name, conclusion, run_attempt), not a workflow job',
    ("test_ci_r2_artifact.py", "{**job, 'name': 'macos / ' + job['name']}"): "a GitHub REST API job record (name, conclusion, run_attempt), not a workflow job",
    ("test_ci_timing_readout.py", "dict(j)"): "a GitHub REST API job record (name, conclusion, run_attempt), not a workflow job",
    ("test_nightly_next_pipeline.py", "dict(jobs[0], conclusion=None)"): "a GitHub REST API job record (name, conclusion, run_attempt), not a workflow job",
    ("test_nightly_next_recovery.py", "dict(job)"): "a GitHub REST API job record (name, conclusion, run_attempt), not a workflow job (the republish receipt fixture)",
    ("test_publish_nightly_next_r2.py", "{**self.jobs['jobs'][0], 'conclusion': 'failure'}"): "a GitHub REST API job record (name, conclusion, run_attempt), not a workflow job",
    ("test_publish_nightly_next_r2.py", "{**self.jobs['jobs'][0], 'run_attempt': 2}"): "a GitHub REST API job record (name, conclusion, run_attempt), not a workflow job",
    ("test_test_reds.py", "dict(self.job, steps=[dict(s, status='completed') for s in self.job['steps'][:14]])"):
        "a GitHub REST API job record (name, conclusion, run_attempt), not a workflow job (LOST_JOB)",
    ("test_test_reds.py", "dict(self.job, steps=[dict(s, status='completed', conclusion='success') for s in self.job['steps']])"):
        "a GitHub REST API job record (name, conclusion, run_attempt), not a workflow job (LOST_JOB)",
    ("test_test_reds.py", "dict(self.job, conclusion='cancelled')"): "a GitHub REST API job record (name, conclusion, run_attempt), not a workflow job (LOST_JOB)",
    ('test_base_red_excuse.py', "dict(self.gh.jobs[2], steps=[{'number': 1, 'name': 'Set up job', 'status': 'completed', 'conclusion': 'success', 'started_at': '2026-10-30T23:15:20Z', 'completed_at': '2026-10-30T23:15:30Z'}, {'number': 2, 'name': 'swift test (macOS)', 'status': 'completed', 'conclusion': 'success', 'started_at': '2026-10-30T23:15:31Z', 'completed_at': '2026-10-30T23:16:37Z'}, {'number': 3, 'name': self.STEP, 'status': 'completed', 'conclusion': 'failure', 'started_at': '2026-10-30T23:16:38Z', 'completed_at': '2026-10-30T23:29:27Z'}, {'number': 4, 'name': 'Complete job', 'status': 'completed', 'conclusion': 'success', 'started_at': '2026-10-30T23:29:27Z', 'completed_at': '2026-10-30T23:29:27Z'}])"):
        'a GitHub REST API job record (name, conclusion, run_attempt), not a workflow job',
    ('test_base_red_excuse.py', "dict(github.jobs[2], conclusion='success', steps=[dict(step, conclusion='success' if step['name'] == PrOnlyStepGitHub.LIVE else step['conclusion']) for step in github.jobs[2]['steps']])"):
        'a GitHub REST API job record (name, conclusion, run_attempt), not a workflow job',
    ('test_base_red_excuse.py', "dict(job, conclusion='success')"):
        'a GitHub REST API job record (name, conclusion, run_attempt), not a workflow job',
    ('test_base_red_excuse.py', 'dict(base_job, id=2, run_id=20, head_sha=BASE_SHA)'):
        'a GitHub REST API job record (name, conclusion, run_attempt), not a workflow job',
    ('test_base_red_excuse.py', 'dict(job, id=1, run_id=10, head_sha=HEAD)'):
        'a GitHub REST API job record (name, conclusion, run_attempt), not a workflow job',
    ('test_base_red_excuse.py', "dict(job, id=2, run_id=20, head_sha=BASE_SHA, conclusion='success', steps=green)"):
        'a GitHub REST API job record (name, conclusion, run_attempt), not a workflow job',
    ('test_base_red_excuse.py', 'dict(job, name=name)'):
        'a GitHub REST API job record (name, conclusion, run_attempt), not a workflow job',
}


def _text(node: ast.AST) -> str:
    try:
        return ast.unparse(node)
    except Exception:  # noqa: BLE001 - an unparseable fragment is no job expression
        return ""


def _target_name(target: ast.AST) -> str | None:
    if isinstance(target, ast.Tuple) and target.elts:
        target = target.elts[-1]
    return target.id if isinstance(target, ast.Name) else None


_SCOPES = (ast.FunctionDef, ast.AsyncFunctionDef, ast.Lambda, ast.ClassDef)


def _scope_nodes(scope: ast.AST) -> Iterator[ast.AST]:
    """Every node of one scope (a module, function, lambda or class body), not those of the scopes inside it, where
    a name of the same spelling is another variable."""
    stack = list(ast.iter_child_nodes(scope))
    while stack:
        node = stack.pop()
        yield node
        if isinstance(node, _SCOPES):
            # The defaults and decorators belong to this scope; the body is its own.
            stack.extend(getattr(node.args, "defaults", []) if hasattr(node, "args") else [])
            continue
        stack.extend(ast.iter_child_nodes(node))


def _ast_mentions_jobs(node: ast.AST) -> bool:
    """Sound AST guard: True iff ast.unparse(node) could contain the word/key `jobs`."""
    for n in ast.walk(node):
        if isinstance(n, ast.Name) and n.id == "jobs":
            return True
        if isinstance(n, ast.Attribute) and n.attr == "jobs":
            return True
        if isinstance(n, ast.Constant):
            value = n.value
            if (isinstance(value, str) and "jobs" in value) or (isinstance(value, bytes) and b"jobs" in value):
                return True
        if isinstance(n, (ast.arg, ast.keyword)) and n.arg == "jobs":
            return True
    return False


def _job_names(nodes: list[ast.AST]) -> set[str]:
    names: set[str] = set()
    for node in nodes:
        if isinstance(node, (ast.For, ast.AsyncFor, ast.comprehension)):
            name = _target_name(node.target)
            if name and _ast_mentions_jobs(node.iter):
                source = _text(node.iter)
                if JOBS_SOURCE.search(source) and not STEPS.search(source):
                    names.add(name)
        elif isinstance(node, ast.Assign):
            if any(isinstance(t, ast.Name) for t in node.targets) and _ast_mentions_jobs(node.value):
                value_text = _text(node.value)
                if JOBS_LOOKUP.search(value_text) and not STEPS.search(value_text):
                    names.update(t.id for t in node.targets if isinstance(t, ast.Name))
    return names


def _is_job(node: ast.AST, names: set[str], *, check_jobs_lookup: bool = True) -> bool:
    if isinstance(node, ast.Name):
        return node.id in names or bool(JOB_NAME.fullmatch(node.id))
    if isinstance(node, ast.Attribute) and JOB_NAME.fullmatch(node.attr):
        return True
    if not check_jobs_lookup or not _ast_mentions_jobs(node):
        return False
    return bool(JOBS_LOOKUP.search(_text(node)))


def _is_one_job(node: ast.AST, names: set[str], *, check_jobs_lookup: bool = True) -> bool:
    """_is_job without the `job_*` spelling, which names a mapping of jobs (`job_results`) as often as one job."""
    if isinstance(node, ast.Name) and node.id.startswith("job_") and node.id not in names:
        return False
    return _is_job(node, names, check_jobs_lookup=check_jobs_lookup)


def _key(node: ast.AST) -> str | None:
    return node.value if isinstance(node, ast.Constant) and node.value in KEYS else None


def raw_reads(source: str) -> list[tuple[int, str]]:
    """(line, the read as written) for every raw job-field read and job copy in one file's source."""
    return _raw_reads_tree(ast.parse(source))


def _raw_reads_tree(tree: ast.AST, *, has_jobs_word: bool = True) -> list[tuple[int, str]]:
    found: list[tuple[int, str]] = []
    if not has_jobs_word:
        # When the source cannot mention `jobs`, _job_names() is empty and JOBS_LOOKUP cannot match,
        # so scope boundaries do not affect _is_job() (only literal JOB_NAME identifiers/attributes match).
        found.extend(_scope_reads(list(ast.walk(tree)), set(), check_jobs_lookup=False))
        return sorted(set(found))
    for scope in [tree, *(node for node in ast.walk(tree) if isinstance(node, _SCOPES))]:
        nodes = list(_scope_nodes(scope))
        found.extend(_scope_reads(nodes, _job_names(nodes), check_jobs_lookup=True))
    return sorted(set(found))


def _scope_reads(nodes: list[ast.AST], names: set[str], *, check_jobs_lookup: bool = True) -> list[tuple[int, str]]:
    found: list[tuple[int, str]] = []
    for node in nodes:
        node_type = type(node)
        if node_type is ast.Subscript:
            if type(node.ctx) is ast.Load and _key(node.slice) and _is_job(node.value, names, check_jobs_lookup=check_jobs_lookup):
                found.append((node.lineno, _text(node)))
        elif node_type is ast.Call:
            func = node.func
            func_type = type(func)
            if (func_type is ast.Attribute and func.attr == "get"
                    and node.args and _key(node.args[0])
                    and _is_job(func.value, names, check_jobs_lookup=check_jobs_lookup)):
                found.append((node.lineno, _text(node)))
            elif (func_type is ast.Name and func.id == "dict"
                  and len(node.args) == 1
                  and _is_job(node.args[0], names, check_jobs_lookup=check_jobs_lookup)):
                found.append((node.lineno, _text(node)))
        elif node_type is ast.Compare:
            if (_key(node.left) and type(node.ops[0]) in (ast.In, ast.NotIn)
                    and _is_job(node.comparators[0], names, check_jobs_lookup=check_jobs_lookup)):
                found.append((node.lineno, _text(node)))
        elif node_type is ast.Dict:
            if any(key is None and _is_job(value, names, check_jobs_lookup=check_jobs_lookup)
                   for key, value in zip(node.keys, node.values)):
                found.append((node.lineno, _text(node)))
        elif node_type is ast.DictComp:
            if any(type(gen.iter) is ast.Call and type(gen.iter.func) is ast.Attribute
                   and gen.iter.func.attr == "items"
                   and _is_one_job(gen.iter.func.value, names, check_jobs_lookup=check_jobs_lookup)
                   for gen in node.generators):
                found.append((node.lineno, _text(node)))
    return found


def tree_reads(files: Iterable[Path]) -> list[tuple[str, int, str]]:
    out = []
    for path in files:
        if path.name == "workflow_jobs.py":
            continue
        for line, read in raw_reads(path.read_text(encoding="utf-8")):
            out.append((path.relative_to(TESTS).as_posix(), line, read))
    return out


def python_files() -> list[Path]:
    return sorted(path for path in TESTS.rglob("*.py") if "__pycache__" not in path.parts)


def failures(reads: list[tuple[str, int, str]]) -> list[str]:
    found = {(name, read) for name, _, read in reads}
    out = [f"tests/{name}:{line}: reads a job field raw: {read} (read it through workflow_jobs.resolve)"
           for name, line, read in reads if (name, read) not in ALLOWED]
    out += [f"ALLOWED entry matches no read any more: {entry}" for entry in sorted(set(ALLOWED) - found)]
    return out


# The files (relative to the repository root) allowed to read runs-on raw. It may only shrink: RUNS_ON_READERS_CEILING
# is the set it started as.
RUNS_ON_READERS = frozenset({"tests/workflow_jobs.py"})
RUNS_ON_READERS_CEILING = frozenset({"tests/workflow_jobs.py"})
RUNS_ON = "runs-on"
_KEY_METHODS = frozenset({"get", "pop", "setdefault"})


def raw_runs_on_reads(source: str) -> list[tuple[int, str]]:
    """(line, the read as written) for every read of the key runs-on, from any object, in one file's source."""
    return _raw_runs_on_reads_tree(ast.parse(source))


def _raw_runs_on_reads_tree(tree: ast.AST) -> list[tuple[int, str]]:
    found: list[tuple[int, str]] = []
    for node in ast.walk(tree):
        node_type = type(node)
        if node_type is ast.Subscript:
            if (type(node.ctx) is ast.Load and type(node.slice) is ast.Constant
                    and node.slice.value == RUNS_ON):
                found.append((node.lineno, _text(node)))
        elif node_type is ast.Call:
            func = node.func
            if (type(func) is ast.Attribute and func.attr in _KEY_METHODS
                    and node.args and type(node.args[0]) is ast.Constant
                    and node.args[0].value == RUNS_ON):
                found.append((node.lineno, _text(node)))
        elif node_type is ast.Compare:
            if (type(node.left) is ast.Constant and node.left.value == RUNS_ON
                    and type(node.ops[0]) in (ast.In, ast.NotIn)):
                found.append((node.lineno, _text(node)))
    return sorted(set(found))


def runs_on_files() -> list[Path]:
    """Every Python file the runs-on lint reads: tests/ and scripts/ci/, the CI-run code that routes jobs."""
    ci = ROOT / "scripts" / "ci"
    return [*python_files(), *sorted(path for path in ci.rglob("*.py") if "__pycache__" not in path.parts)]


def runs_on_failures(files: Iterable[Path]) -> list[str]:
    return _runs_on_findings(
        (path.relative_to(ROOT).as_posix(), raw_runs_on_reads(path.read_text(encoding="utf-8")))
        for path in files
    )


def _runs_on_findings(observations: Iterable[tuple[str, list[tuple[int, str]]]]) -> list[str]:
    out = []
    reading = set()
    for name, reads in observations:
        if reads:
            reading.add(name)
        if name in RUNS_ON_READERS:
            continue
        out += [f"{name}:{line}: reads runs-on raw: {read} (read workflow_jobs.runs_on_cells, runs_on_values "
                f"or single_runs_on, which expand the matrix and refuse what they cannot resolve)"
                for line, read in reads]
    out += [f"RUNS_ON_READERS entry reads no runs-on any more; drop it: {name}"
            for name in sorted(RUNS_ON_READERS - reading)]
    out += [f"RUNS_ON_READERS may only shrink; {name} is new" for name in sorted(RUNS_ON_READERS - RUNS_ON_READERS_CEILING)]
    return out


_STRING_ESCAPES = (b"\\x", b"\\u", b"\\U", b"\\N{", b"\\0", b"\\1")
_JOB_ESCAPES = (b"\\x6a", b"\\x6A", b"\\u006a", b"\\u006A", b"\\U0000006a", b"\\U0000006A", b"\\152", b"\\N{")
_RUNS_ON_ESCAPES = (
    b"\\x72", b"\\x75", b"\\x6e", b"\\x6E", b"\\x73", b"\\x2d", b"\\x2D", b"\\x6f", b"\\x6F",
    b"\\u00", b"\\U0000", b"\\N{", b"\\162", b"\\165", b"\\156", b"\\163", b"\\055", b"\\55", b"\\157",
)


_NFKC_LATIN_PREFIXES = (b"\xef\xbc", b"\xef\xbd", b"\xf0\x9d")


_RUNS_ON_DASH_WINDOW = (
    b"ns-o", b"'s-o", b'"s-o', b"s-'", b's-"',
    b"'-o", b"'-'", b"'-\"", b'"-o', b'"-\'', b'"-"',
)
_RUNS_ON_U_WINDOW = (b"run", b"ru'", b'ru"', b"'un", b'"un', b"'u'", b'"u"')


def _may_read_runs_on(raw: bytes) -> bool:
    """Sound byte prefilter for _raw_runs_on_reads_tree (string constant equal to 'runs-on')."""
    if b"runs-on" in raw:
        return True
    if b"-" in raw and any(w in raw for w in _RUNS_ON_DASH_WINDOW) and any(w in raw for w in _RUNS_ON_U_WINDOW):
        return True
    if b"\\" in raw and any(esc in raw for esc in _RUNS_ON_ESCAPES):
        return True
    return False


def _may_read_job_fields(raw: bytes) -> bool:
    """Sound byte prefilter for _raw_reads_tree (job variable or jobs lookup + raw field read or copy)."""
    has_job = (
        b"job" in raw
        or any(prefix in raw for prefix in _NFKC_LATIN_PREFIXES)
        or (b"\\" in raw and any(esc in raw for esc in _JOB_ESCAPES))
    )
    if not has_job:
        return False
    if (b"env" in raw or b"secrets" in raw or b"runs-on" in raw
            or b"**" in raw or b"dict" in raw or b"items" in raw):
        return True
    if b"\\" in raw and any(esc in raw for esc in _STRING_ESCAPES):
        return True
    return False


def repository_findings() -> tuple[list[str], list[str]]:
    """Read and parse each repository source at most once for the two independent rules,
    skipping ast.parse when raw bytes cannot satisfy either rule."""
    raw_hits = []
    routes = []
    tests = set(python_files())
    for path in runs_on_files():
        check_raw = path in tests and path.name != "workflow_jobs.py"
        data = path.read_bytes()
        need_raw = check_raw and _may_read_job_fields(data)
        need_runs_on = _may_read_runs_on(data)
        if not need_raw and not need_runs_on:
            continue
        tree = ast.parse(data.decode("utf-8"))
        if need_raw:
            has_jobs = (
                b"jobs" in data
                or any(prefix in data for prefix in _NFKC_LATIN_PREFIXES)
                or (b"\\" in data and any(esc in data for esc in _JOB_ESCAPES))
            )
            raw_hits.extend((path.relative_to(TESTS).as_posix(), line, read)
                            for line, read in _raw_reads_tree(tree, has_jobs_word=has_jobs))
        if need_runs_on:
            routes.append((path.relative_to(ROOT).as_posix(), _raw_runs_on_reads_tree(tree)))
    return failures(raw_hits), _runs_on_findings(routes)


def matrix_audit_failures() -> list[str]:
    out = []
    for (workflow, job_id), reason in sorted(workflow_jobs.UNRESOLVED_MATRICES.items()):
        path = ROOT / ".github" / "workflows" / workflow
        if not reason.strip():
            out.append(f"{workflow}#{job_id}: an audited matrix needs its reason")
        if not path.is_file():
            out.append(f"{workflow}#{job_id}: the workflow is gone; drop the entry")
            continue
        job = workflow_jobs.jobs(workflow_jobs.document(path)).get(job_id)
        if job is None:
            out.append(f"{workflow}#{job_id}: the job is gone; drop the entry")
        elif workflow_jobs.runs_on_cells(job) is not None:
            out.append(f"{workflow}#{job_id}: its matrix resolves now; drop the entry")
    return out


class RepositoryFindingTests(unittest.TestCase):
    def test_shared_scan_matches_independent_rules_and_reads_each_source_once(self) -> None:
        import tempfile
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            tests = root / "tests"
            ci = root / "scripts" / "ci"
            tests.mkdir()
            ci.mkdir(parents=True)
            (tests / "test_fixture.py").write_text(
                "def route(job):\n    return job['env'], job.get('runs-on')\n", encoding="utf-8")
            (tests / "workflow_jobs.py").write_text(
                "def route(job):\n    return job['runs-on']\n", encoding="utf-8")
            (ci / "route.py").write_text("value = route.get('runs-on')\n", encoding="utf-8")
            with mock.patch.object(sys.modules[__name__], "ROOT", root), \
                 mock.patch.object(sys.modules[__name__], "TESTS", tests):
                expected = failures(tree_reads(python_files())), runs_on_failures(runs_on_files())
                with mock.patch.object(ast, "parse", wraps=ast.parse) as parse:
                    self.assertEqual(repository_findings(), expected)
                    self.assertEqual(parse.call_count, 3)
                self.assertTrue(expected[0])
                self.assertTrue(any("scripts/ci/route.py" in finding for finding in expected[1]))
                (ci / "route.py").write_text("value = 1\n", encoding="utf-8")
                self.assertFalse(any("scripts/ci/route.py" in finding for finding in repository_findings()[1]))

    def test_prefilter_skips_unrelated_files_and_matches_unfiltered_scan(self) -> None:
        """Differential equivalence: byte prefilter skips unrelated files while preserving 100% of findings,
        including split string concatenation and hex/unicode escapes."""
        import tempfile
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            tests = root / "tests"
            ci = root / "scripts" / "ci"
            tests.mkdir()
            ci.mkdir(parents=True)
            (tests / "workflow_jobs.py").write_text("def r(job):\n    return job['runs-on']\n", encoding="utf-8")
            (tests / "test_unrelated.py").write_text("x = 1 + 2\n", encoding="utf-8")
            (tests / "test_job_copy.py").write_text("def f(job):\n    return dict(job)\n", encoding="utf-8")
            (tests / "test_escaped_key.py").write_text("def f(job):\n    return job['\\x65nv']\n", encoding="utf-8")
            (ci / "unrelated_ci.py").write_text("y = {'foo': 'bar'}\n", encoding="utf-8")
            (ci / "split_runs_on.py").write_text("v = cfg.get('runs' '-on')\n", encoding="utf-8")
            (ci / "escaped_runs_on.py").write_text("v = cfg['\\x72uns-on']\n", encoding="utf-8")
            with mock.patch.object(sys.modules[__name__], "ROOT", root), \
                 mock.patch.object(sys.modules[__name__], "TESTS", tests):
                with mock.patch.object(ast, "parse", wraps=ast.parse) as parse:
                    fast = repository_findings()
                # Skips test_unrelated.py and unrelated_ci.py; parses the 5 candidate files once each.
                self.assertEqual(parse.call_count, 5)
                expected = failures(tree_reads(python_files())), runs_on_failures(runs_on_files())
                self.assertEqual(fast, expected)
                self.assertTrue(any("scripts/ci/split_runs_on.py" in f for f in fast[1]))
                self.assertTrue(any("scripts/ci/escaped_runs_on.py" in f for f in fast[1]))
                self.assertTrue(any("test_escaped_key.py" in f for f in fast[0]))


class GuardsReadThroughWorkflowJobs(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls._repository_snapshot = None

    @classmethod
    def repository_snapshot(cls):
        if cls._repository_snapshot is None:
            cls._repository_snapshot = tuple(tuple(rows) for rows in repository_findings())
        return cls._repository_snapshot

    def test_no_guard_reads_a_job_field_raw(self) -> None:
        self.assertEqual(list(self.repository_snapshot()[0]), [])

    def test_every_audited_matrix_is_still_unresolved(self) -> None:
        self.assertEqual(matrix_audit_failures(), [])

    def test_a_raw_read_in_a_guard_is_named(self) -> None:
        source = (
            "def route(job):\n    return job['runs-on']\n"
            "for name, body in doc['jobs'].items():\n    body.get('environment')\n"
            "build = doc['jobs']['build']\nok = 'secrets' in build\n"
            "x = workflow_jobs.jobs(p)['a']['env']\n"
            "copy = {**job, 'steps': []}\nother = dict(job)\n"
            "kept = {k: v for k, v in job.items() if k != 'environment'}\n"
        )
        self.assertEqual([line for line, _ in raw_reads(source)], [2, 4, 6, 7, 8, 9, 10])

    def test_no_file_but_workflow_jobs_reads_runs_on_raw(self) -> None:
        found = list(self.repository_snapshot()[1])
        self.assertEqual(found, [], "\n" + "\n".join(found))

    def test_a_raw_runs_on_read_from_any_name_is_named(self) -> None:
        # #40846 F1: `build` came from `JOBS.get(...)`, a name the job heuristic does not know.
        source = (
            "build = JOBS.get('build-nightly-deltas')\nok = 'x' in str(build.get('runs-on'))\n"
            "route = DOC['jobs']['a']['runs-on']\n"
            "merged = {**base, **change}['runs-on']\n"
            "gone = fixture.pop('runs-on')\nhas = 'runs-on' in thing\nkept = row.setdefault('runs-on', '')\n"
        )
        self.assertEqual([line for line, _ in raw_runs_on_reads(source)], [2, 3, 4, 5, 6, 7])

    def test_runs_on_writes_and_fixture_keys_are_not_reads(self) -> None:
        source = (
            "job['runs-on'] = 'x'\n[twin['runs-on']] = cells\nfixture = {'runs-on': route}\n"
            "del job['runs-on']\nworkflow_jobs.single_runs_on(job)\n"
        )
        self.assertEqual(raw_runs_on_reads(source), [])

    def test_the_runs_on_reader_list_only_shrinks(self) -> None:
        self.assertLessEqual(RUNS_ON_READERS, RUNS_ON_READERS_CEILING)
        self.assertEqual(RUNS_ON_READERS_CEILING, frozenset({"tests/workflow_jobs.py"}))

    def test_the_runs_on_lint_reads_scripts_ci(self) -> None:
        names = {path.relative_to(ROOT).as_posix() for path in runs_on_files()}
        self.assertIn("tests/workflow_jobs.py", names)
        self.assertIn("scripts/ci/runner_routing_table.py", names)

    def test_single_runs_on_refuses_what_it_cannot_read_as_one_route(self) -> None:
        self.assertEqual(workflow_jobs.single_runs_on({"runs-on": "ubuntu-24.04"}), "ubuntu-24.04")
        matrix = {"runs-on": "${{ matrix.runner }}", "strategy": {"matrix": {"runner": ["a", "b"]}}}
        unresolved = {"runs-on": "${{ matrix.runner }}", "strategy": {"matrix": "${{ fromJSON(needs.x.outputs.m) }}"}}
        for job in (matrix, unresolved, {}, {"uses": "./.github/workflows/x.yml"}):
            with self.subTest(job=job):
                with self.assertRaises(workflow_jobs.UnresolvedRunsOn):
                    workflow_jobs.single_runs_on(job)

    def test_runs_on_label_cells_keep_a_list_route_a_list(self) -> None:
        job = {"runs-on": ["self-hosted", "${{ matrix.arch }}"], "strategy": {"matrix": {"arch": ["x64", "arm64"]}}}
        self.assertEqual(workflow_jobs.runs_on_label_cells(job), [("self-hosted", "x64"), ("self-hosted", "arm64")])
        self.assertEqual(workflow_jobs.runs_on_cells(job), ["self-hosted, x64", "self-hosted, arm64"])
        self.assertEqual(workflow_jobs.runs_on_items({"runs-on": {"group": "g", "labels": "l"}}), ["l", "g"])

    def test_writes_steps_and_resolved_reads_are_not_named(self) -> None:
        source = (
            "job['runs-on'] = 'x'\n"
            "for step in job['steps']:\n    step.get('env')\n"
            "workflow_jobs.resolve(job).env['A']\n"
            "workflow_jobs.copy_job(job, {'steps': []})\n"
            "def other():\n    build = doc['jobs']['build']\n"
            "def step_env():\n    build = next(s for s in steps if s['id'] == 'b')\n    return build['env']\n"
        )
        self.assertEqual(raw_reads(source), [])


    def test_document_cache_isolates_mutations_preserves_aliases_and_respects_mocks(self) -> None:
        text = (
            "env: {PIN: orig}\n"
            "jobs:\n"
            "  a:\n"
            "    runs-on: ubuntu-24.04\n"
            "    steps: &shared\n"
            "      - run: echo ok\n"
            "    mirrors: *shared\n"
        )
        workflow_jobs._cached_yaml_document.cache_clear()
        self.addCleanup(workflow_jobs._cached_yaml_document.cache_clear)
        first = workflow_jobs.document(text)
        self.assertIs(first["jobs"]["a"]["steps"], first["jobs"]["a"]["mirrors"])
        first["jobs"]["a"]["steps"][0]["run"] = "mutated"
        first["env"]["PIN"] = "mutated"
        second = workflow_jobs.document(text)
        self.assertEqual(second["jobs"]["a"]["steps"][0]["run"], "echo ok")
        self.assertEqual(second["env"]["PIN"], "orig")
        self.assertIs(second["jobs"]["a"]["steps"], second["jobs"]["a"]["mirrors"])
        self.assertIsNot(first["jobs"]["a"]["steps"], second["jobs"]["a"]["steps"])
        self.assertEqual(workflow_jobs._cached_yaml_document.cache_info().hits, 1)
        # Patching yaml.load bypasses the text cache so mock-based tests observe every load.
        with mock.patch.object(workflow_jobs.yaml, "load", wraps=workflow_jobs.yaml.load) as load:
            workflow_jobs.document(text)
            self.assertEqual(load.call_count, 1)


if __name__ == "__main__":
    unittest.main()
