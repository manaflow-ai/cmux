#!/usr/bin/env python3
"""Every test file a pull request changes runs on that pull request, or the selection fails (2026-12-06).

A suite that runs only the test files its steps name, or a tier that runs no suite until the land ask, lets a pull
request's own changed tests go unrun while its check is green. This routes each changed test file from the diff alone:

  - a test file this script can run by itself (Python, shell) is listed in `run`; `--run` runs each, its own
    command, and fails on any failure (a unittest file must also end with its own `Ran N tests` and N > 0);
  - a test file whose kind only a whole suite runs (Rust, Go, ...) names that suite in `suites`; the workflow turns
    the suite on whatever the tier;
  - a test file a pull-request workflow names, or whose folder it runs a test runner in, is `routed` when that workflow
    starts for the file on this pull request's base branch; so is one a step of ci/steps.toml runs that way;
  - a file no job runs, in a folder CONFIG["unrun"] lists, is `allowed` with NOT_RUN and a warning, never "routed"
    (2026-12-25: hundreds were credited to a workflow that starts for another base branch or runs another folder);
  - a file a job runs, but whose red a CONFIG["not_required"] list lets through, is `allowed` with NOT_HELD and a warning;
  - a file in ALLOW (it cannot run on a Linux runner) is `allowed`, reported with its reason;
  - anything else is `unmapped`, and the selection exits 1 naming it: never dropped silently.

  python3 FILE < changed-paths                 # GitHub outputs: changed_tests=..., suites=...
  python3 FILE --explain < changed-paths       # the whole routing as JSON
  python3 FILE --run PATH...                   # run each file, its own command
The per-repository part is CONFIG below; the rest is the same in every repository that carries this file.
"""
from __future__ import annotations

import argparse
import concurrent.futures
import fnmatch
import functools
import json
import os
import re
import shutil
import subprocess
import sys
from pathlib import Path
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))  # this script's siblings, under `python3 -I` too
from ci_process_tree import run_bounded  # noqa: E402

# --- per repository -------------------------------------------------------------------------------------------------
ROOT_GUESS = Path(__file__).resolve().parents[2]

CONFIG = {
    "depth": 2,  # folders between the repository root and this file (scripts/ci/)
    "allow": "scripts/ci/changed-tests-allow.txt",
    # Folders whose test files no pull-request job runs yet: reported as a warning. A file outside them fails.
    "unrun": "scripts/ci/changed-tests-unrun.txt",
    # FOLDER/test/not-required.txt: the tests of FOLDER whose red does not hold a change back (cmux#89415).
    "not_required": ["cloud-ts/test/not-required.txt"],
    "steps": ["ci/steps.toml", "ci/steps.d/"],
    # Kinds whose runner must also run in the file's folder (or name it); the others count any runner of the kind.
    "in_folder": ("js",),
    # (kind, path regex, suites): none here; the route hook and the pull-request workflows route the rest.
    "suites": [],
    "cwd": {},
    "python_package_roots": {"evals/computer-use/cueval/": "evals/computer-use"},
    # A test file of a kind not run here routes when a pull-request workflow whose path filter admits it runs that
    # kind's runner.
    "runners": {
        "go": r"\bgo test\b",
        "rust": r"\bcargo (nextest run|test)\b|cmux-tui-rust-check\.sh|cargo-test-selected\.sh",
        "js": r"\bbun (run )?test\b|\bvitest\b|node --test|run-webviews-tests\.sh|run-tests\.sh|\b(npm|pnpm|yarn) test\b|\b(npm|pnpm|yarn|bun) run test",
        "swift": r"\bswift test\b|xcodebuild[^\n]*\btest\b|package-test-lane\.sh",
        "ruby": r"\brspec\b",
    },
    "route_hook": lambda path, kind, read: _route(path, kind, read),
    "command_hook": lambda path, root: _command(path, root),
    "replay_before": "pr-workflows",
    "replay_runners": {"py": r"run_python_test_lane\.py|focused_tests\.py"},
    "replay_before_hook": lambda path, read: _ran_before(path, read),
}


def _registry(read) -> dict[str, dict]:
    """tests/test-execution.d: {path: {"lane": ..., "reason": ...}} (scripts/ci/test_execution_registry.py)."""
    import tomllib  # noqa: PLC0415

    cached = _registry.__dict__.get("memo")
    # Keep the reader itself alive: a numeric id can be reused after the
    # previous reader is collected. Disk readers enumerate their own checkout.
    if cached and cached[0] is read:
        return cached[1]
    out: dict[str, dict] = {}
    root = read.root if isinstance(read, _DiskReader) else ROOT_GUESS
    d = root / "tests" / "test-execution.d"
    names = sorted(p.name for p in d.glob("*.toml")) if d.is_dir() else []
    for name in names:
        text = read(f"tests/test-execution.d/{name}")
        if not text:
            continue
        try:
            for t in tomllib.loads(text).get("test", []):
                out[t["path"]] = t
        except (tomllib.TOMLDecodeError, KeyError, TypeError):
            continue
    _registry.memo = (read, out)
    return out


def _route(path: str, kind: str, read):
    """Route tests owned by the Python registry, webview CI, and the PR pipeline."""
    if path == "tests/test_ci_workflow_growth_warn.py":
        return ("routed", "ci-guards.yml runs it beside the ci-stable workflow-growth script")
    if kind == "py" and path.startswith("tests/"):
        entry = _registry(read).get(path)
        lane = (entry or {}).get("lane", "")
        if lane.startswith("macos"):
            return ("allowed", f"lane {lane} needs macOS; its workflow runs it (tests/test-execution.d)")
        # linux-guard runs through its lane runner; manual, legacy or unregistered runs by itself: a manual entry
        # means no workflow step runs it, so its own change is the one time CI does.
        return ("run", "")
    if kind == "js" and path.startswith("webviews/"):
        return ("routed", "ci-web.yml react-apps-check: webviews_affected.py runs a changed test file itself")
    if kind == "go" and path.startswith("daemon/remote/"):
        return ("routed", "ci/steps.toml: remote-daemon-behavior runs Go daemon tests")
    return None


def _command(path: str, root):
    # A shell script named like a test that has its own test beside it (DIR/tests/NAME.test.sh) is the script under
    # test, not a test: scripts/cef/test-embedder-step.sh is a cmux-ci step that exits 2 on no arguments, and
    # scripts/cef/tests/test-embedder-step.test.sh is its test (cmux#85273). Its change runs that test.
    if path.endswith(".sh"):
        own = Path(path).parent / "tests" / (Path(path).stem + ".test.sh")
        if (Path(root) / own).is_file():
            return (["bash", str(own)], root)
    if path.startswith("tests/") and path.endswith(".py"):
        entry = _registry(disk(root)).get(path) or {}
        if entry.get("lane") == "linux-guard":
            return (["python3", "scripts/ci/run_python_test_lane.py", "--lane", "linux-guard", "--path", path], root)
    return None


def _ran_before(path: str, read):
    """The replay's "before" for a tests/ Python file: the registry at that commit names its lane. linux-guard and the
    macOS lanes ran it; manual, legacy or no entry means no workflow step did."""
    if not (path.startswith("tests/") and path.endswith(".py")):
        return None
    lane = (_registry(read).get(path) or {}).get("lane", "")
    return lane == "linux-guard" or lane.startswith("macos")
# --------------------------------------------------------------------------------------------------------------------
ROOT = Path(__file__).resolve().parents[CONFIG["depth"]]

KINDS = {
    # Match every conventional Python test basename.  Keep the prefix form broad enough for CI helpers such as
    # ``scripts/ci/test_compile_carry.py``; the previous alternation could silently miss that path in a merged
    # checkout even though the basename is an ordinary ``test_*.py`` test.
    "py": re.compile(r"(^|/)(test[^/]*|[^/]+[-_]test)\.py$"),
    "sh": re.compile(r"(^|/)(test[-_][^/]*|[^/]*[-_]test)\.(sh|bash|zsh)$"),
    "go": re.compile(r"_test\.go$"),
    "rust": re.compile(r"(^|/)tests/[^/]+\.rs$"),
    "js": re.compile(r"(^|/)([^/]+\.(test|spec)\.(ts|tsx|mts|cts|js|jsx|mjs|cjs)|test_[^/]*\.(ts|mjs|js))$"),
    "swift": re.compile(r"(^|/)Tests/.*Tests?\.swift$"),
    "ruby": re.compile(r"(^|/)(test_[^/]*|[^/]*_(test|spec))\.rb$"),
}
RUNNABLE = ("py", "sh")
PR_EVENTS = ("pull_request", "pull_request_target")


def kind_of(path: str) -> str | None:
    # A fixture is test input, not a test. (A vendored copy is a test: allow its folder with the reason, ALLOW.)
    if any(f"/{d}/" in f"/{path}" for d in ("fixtures", "testdata")):
        return None
    for kind, rx in KINDS.items():
        if rx.search(path):
            return kind
    return None


def allowed(text: str) -> dict[str, str]:
    out = {}
    for line in text.splitlines():
        line = line.strip()
        if line and not line.startswith("#"):
            path, _, why = line.partition("#")
            out[path.strip()] = why.strip() or "allowed"
    return out


def allow_reason(allow: dict[str, str], path: str) -> str | None:
    """The allow list's reason for a path: its own line, or a folder line ending in / that holds it."""
    if path in allow:
        return allow[path]
    return next((why for p, why in allow.items() if p.endswith("/") and path.startswith(p)), None)


@functools.lru_cache(maxsize=8192)
def _glob_regex(pattern: str) -> re.Pattern:
    """GitHub's path-filter glob: ** crosses folders, * and ? do not."""
    out, i = "", 0
    while i < len(pattern):
        if pattern.startswith("**/", i):
            out, i = out + "(?:.*/)?", i + 3
        elif pattern.startswith("**", i):
            out, i = out + ".*", i + 2
        elif pattern[i] == "*":
            out, i = out + "[^/]*", i + 1
        elif pattern[i] == "?":
            out, i = out + "[^/]", i + 1
        else:
            out, i = out + re.escape(pattern[i]), i + 1
    return re.compile(out + "$")


def admits(patterns: list, path: str, ignore: bool = False) -> bool:
    matched = False
    for pattern in patterns:
        pattern = str(pattern)
        negated = pattern.startswith("!")
        if _glob_regex(pattern[1:] if negated else pattern).match(path):
            matched = not negated
    return not matched if ignore else matched


def pr_workflows(read, files) -> list[tuple[str, str]]:
    """[(workflow path, text)] for each workflow a pull request changing `path` starts: callers filter by path."""
    out = []
    for f in files:
        if f.startswith(".github/workflows/") and f.endswith((".yml", ".yaml")):
            text = read(f)
            if text is not None:
                out.append((f, text))
    return out


@functools.lru_cache(maxsize=8192)
def pr_filters(text: str, base: str = ""):
    """{event: (kind, patterns) or None} for the pull-request events a workflow takes, or {}. With BASE, only the
    events whose `branches` filters take a pull request into it."""
    try:
        import yaml  # noqa: PLC0415 - runners and fleet hosts have PyYAML; only routing needs it
    except ImportError:
        return {}
    try:
        doc = yaml.load(text, Loader=getattr(yaml, "CSafeLoader", yaml.SafeLoader))
    except yaml.YAMLError:
        return {}
    events = doc.get("on", doc.get(True)) if isinstance(doc, dict) else None
    if isinstance(events, str):
        events = {events: None}
    elif isinstance(events, list):
        events = {e: None for e in events}
    elif not isinstance(events, dict):
        return {}
    out = {}
    for event in PR_EVENTS:
        if event in events:
            cfg = events[event] if isinstance(events[event], dict) else {}
            if base and ("branches" in cfg and not admits(_list(cfg["branches"]), base)
                         or "branches-ignore" in cfg and admits(_list(cfg["branches-ignore"]), base)):
                continue
            if "paths" in cfg:
                out[event] = ("paths", list(cfg["paths"] or []))
            elif "paths-ignore" in cfg:
                out[event] = ("paths-ignore", list(cfg["paths-ignore"] or []))
            else:
                out[event] = None
    return out


def _list(value) -> list:
    return [value] if isinstance(value, str) else list(value or [])


NOT_RUN = "no job runs this changed test file on this pull request: "
NOT_HELD = "this changed test file runs, but a red does not hold the pull request back in "
# `cd web`, `cd "$GITHUB_WORKSPACE/web"`: the folder a script's next commands run in.
CD = re.compile(r"""\bcd +["']?(?:\$\{?GITHUB_WORKSPACE\}?/|\./)?([\w./@-]+)""")
# `bun run --cwd web`, `npm --prefix web`, `pnpm -C web`: the folder of that one command. git, tar and make take -C too,
# so it is read only in the command that has the runner.
ONE_COMMAND = re.compile(r"""(?:--cwd|--prefix|-C)[ =]+["']?(?:\$\{?GITHUB_WORKSPACE\}?/|\./)?([\w./@-]+)""")


def covers(run: str, cwd: str, runner: str, path: str) -> bool:
    """(pure) Whether the script RUN, started in CWD, runs PATH's tests: it has a RUNNER line that names PATH, its
    folder (or a glob holding it), or one that runs in a folder that holds PATH."""
    if path in run and re.search(runner, run):
        return True
    into = lambda folder, to: os.path.normpath(os.path.join(folder, to.strip("/")))  # noqa: E731
    folder = cwd.strip("./")
    for line in run.replace("\\\n", " ").splitlines():
        for command in re.split(r"&&|\|\||[;|]", line):
            if move := CD.search(command):
                folder = into(folder, move[1])
            if not re.search(runner, command):
                continue
            own = ONE_COMMAND.search(command)
            here = into(folder, own[1]) if own else folder
            if here and here != "." and path.startswith(here + "/"):
                return True
            for word in re.findall(r"[\w./*@-]+", command):
                word = os.path.normpath(os.path.join(here, word)) if "/" in word or "*" in word else ""
                # FOLDER/scripts/run-tests.sh runs the tests of FOLDER (web, cloud-ts).
                word = word.removesuffix("/scripts/run-tests.sh")
                if word and word != "." and (path == word or path.startswith(word + "/") or _glob_regex(word).match(path)):
                    return True
    return False


def not_required(read, lists: list[str], path: str) -> str | None:
    """What of the test file PATH a list lets be red: the whole file, or the tests it names. A line is `FILE: NAME`, a
    file, or a folder ending in /, from the list's own FOLDER; then ` # why`."""
    for listed in lists:
        folder = listed.rsplit("/", 2)[0] + "/"
        if not path.startswith(folder):
            continue
        rel, names = path[len(folder):], []
        for line in (read(listed) or "").splitlines():
            file, _, name = re.split(r"\s# ", line.strip(), maxsplit=1)[0].strip().partition(": ")
            if not file or file.startswith("#"):
                continue
            if name:
                names += [name] if file == rel else []
            elif rel == file or (file.endswith("/") and rel.startswith(file)):
                return f"any of its tests ({listed})"
        if names:
            return f"{len(names)} of its tests ({listed}): {'; '.join(names)}"
    return None


@functools.lru_cache(maxsize=1024)
def job_scripts(text: str) -> tuple[tuple[str, str], ...]:
    """((script, folder), ...) of a workflow's steps that a pull request can start."""
    import yaml  # noqa: PLC0415 - as pr_filters
    try:
        doc = yaml.load(text, Loader=getattr(yaml, "CSafeLoader", yaml.SafeLoader))
    except yaml.YAMLError:
        return ()
    where = lambda o: str(((o.get("defaults") or {}).get("run") or {}).get("working-directory") or "")  # noqa: E731
    out = []
    for job in ((doc or {}).get("jobs") or {}).values():
        # `github.event_name != 'pull_request' && ...` as a job's own condition: never on a pull request.
        if not isinstance(job, dict) or re.search(r"(^|&& *)github\.event_name != 'pull_request'( *&&|$)", str(job.get("if") or "").strip("${} ")):
            continue
        for step in job.get("steps") or []:
            if isinstance(step, dict) and step.get("run"):
                out.append((str(step["run"]), str(step.get("working-directory") or where(job) or where(doc))))
    return tuple(out)


def table_steps(read, names: list[str], files) -> dict[str, dict]:
    """{name: step} of the step table: each file of NAMES, and the .toml files of a folder NAMES ends in /."""
    import tomllib  # noqa: PLC0415
    out: dict[str, dict] = {}
    for name in names:
        for f in sorted(f for f in files if f.startswith(name) and f.endswith(".toml")) if name.endswith("/") else [name]:
            try:
                out.update(tomllib.loads(read(f) or "").get("step", {}))
            except tomllib.TOMLDecodeError:
                continue
    return out


class _DiskReader:
    def __init__(self, root: Path):
        self.root = root

    def __call__(self, f: str) -> str | None:
        p = self.root / f
        if p.is_file() and not p.is_symlink():
            try:
                return p.read_text(errors="replace")
            except OSError:
                return None
        return None


def disk(root: Path):
    return _DiskReader(root)


def tracked(root: Path) -> list[str]:
    try:
        out = subprocess.run(["git", "ls-files", "-z"], cwd=root, capture_output=True, check=True).stdout
        return [p for p in out.decode().split("\0") if p]
    except (OSError, subprocess.CalledProcessError):
        return [str(p.relative_to(root)) for p in root.rglob("*") if p.is_file() and ".git" not in p.parts]


PY_TEST_MARK = re.compile(r"^\s*(?:(?:async\s+)?def test\w*\s*\(|class Test\w*|class \w+\([^)]*TestCase[^)]*\)\s*:|"
                          r"import (?:unittest|pytest)\b|from (?:unittest|pytest)\b)", re.M)


def defines_tests(text: str) -> bool:
    """A Python file named like a test is one only if it defines or imports tests (unittest, pytest, a test_ function
    or Test class)."""
    return bool(PY_TEST_MARK.search(text))


def route(changed: list[str], root: Path = ROOT, exists=None, read=None, files=None, config=None, base: str = "") -> dict:
    """{"run", "suites", "routed", "allowed", "unmapped"} for the changed paths.

    BASE: the branch the pull request goes into; a workflow that takes no pull request into it starts for nothing here.

    exists(path): the head has it (a deleted test has nothing to run). read(path), files: the tree's text and its
    file list (a replay passes a past commit's)."""
    config = config or CONFIG
    read = read or disk(root)
    exists = exists or (lambda p: read(p) is not None)
    allow = allowed(read(config["allow"]) or "")
    r = {"run": [], "suites": {}, "routed": {}, "allowed": {}, "unmapped": []}
    flows = None
    # Each workflow's text and runner pattern stay fixed for this route.
    # Cache the regex scan (including misses); pr_filters already caches YAML.
    @functools.cache
    def has_runner(pattern: str, text: str) -> bool:
        return re.search(pattern, text) is not None
    for path in dict.fromkeys(p.strip() for p in changed):
        kind = kind_of(path) if path else None
        if kind is None or not exists(path):
            continue
        if re.search(r"\s", path):
            r["unmapped"].append(path)
            continue
        if kind == "py" and not defines_tests(read(path) or ""):
            # Named like a test, defines none: a script (scripts/ci/test_reds.py, the base-red classifier, failed
            # cmux#76625 with "the following arguments are required: command"). Its own tests sit in a test file.
            continue
        why = allow_reason(allow, path)
        if why is not None:
            r["allowed"][path] = why
            continue
        suites = [s for k, rx, ss in config["suites"] if k == kind and re.search(rx, path) for s in ss]
        if suites:
            for s in suites:
                r["suites"].setdefault(s, []).append(path)
            continue
        hook = config.get("route_hook")
        hooked = hook(path, kind, read) if hook else None
        if hooked:
            verdict, why = hooked
            if verdict == "run":
                r["run"].append(path)
            else:
                r[verdict][path] = why
            continue
        if kind in config.get("runnable", RUNNABLE):
            r["run"].append(path)
            continue
        if flows is None:
            files = files if files is not None else tracked(root)
            flows = pr_workflows(read, files)
            steps = table_steps(read, config.get("steps", []), files)
        why = None
        in_folder = kind in config.get("in_folder", ())
        runner = config.get("runners", {}).get(kind)
        for wf, text in flows:
            # Only a literal test path or the kind's runner can make this
            # workflow qualify. Avoid parsing unrelated workflow YAML and
            # compiling its path globs; preserve original workflow order.
            named = path in text
            if not named and not (runner and has_runner(runner, text)):
                continue
            filters = pr_filters(text, base)
            if not filters or not any(f is None or admits(f[1], path, ignore=f[0] == "paths-ignore")
                                      for f in filters.values()):
                continue
            if in_folder and not any(covers(run, cwd, runner, path) for run, cwd in job_scripts(text)):
                continue
            if named:
                why = f"{wf} names it and starts for it"
            else:
                why = f"{wf} starts for it and runs {kind} tests"
            break
        if not why and runner:
            why = next((f"ci/steps.toml: {name} runs it" for name, step in steps.items()
                        if (step.get("tier") != "push" or step.get("land_gate")) and admits(step.get("inputs") or ["**"], path)
                        and covers(str(step.get("run") or ""), "", runner, path)), None)
        if why and (soft := not_required(read, config.get("not_required", []), path)):
            r["allowed"][path] = NOT_HELD + soft
        elif why:
            r["routed"][path] = why
        elif config.get("unrun") and (known := allow_reason(allowed(read(config["unrun"]) or ""), path)) is not None:
            r["allowed"][path] = NOT_RUN + known
        else:
            r["unmapped"].append(path)
    r["run"].sort()
    r["unmapped"].sort()
    return r


def command(path: str, root: Path = ROOT, config=None) -> tuple[list[str], Path]:
    config = config or CONFIG
    if config.get("command_hook"):
        hooked = config["command_hook"](path, root)
        if hooked:
            return hooked
    cwd = root
    for prefix, d in config["cwd"].items():
        if path.startswith(prefix):
            cwd = root / d
    rel = os.path.relpath(root / path, cwd)
    if kind_of(path) == "sh":
        return ["bash", rel], cwd
    src = (root / path).read_text(errors="replace")
    # A script-style test (top-level checks, no unittest and no pytest `def test_`) runs as a script: under
    # unittest discover it ran at import, found no TestCase and exited 5 "NO TESTS RAN" after printing PASS
    # (tests/test_nightly_next_delta_check.py in cmux#76341's run 47753758767).
    script_style = "__main__" in src or not (UNITTEST.search(src) or PYTEST_FUNCTION.search(src))
    # Opt-in package roots preserve relative imports for both entrypoint styles.
    # Keep this outside command_hook so run_one still checks the executed test count.
    for prefix, parent in config.get("python_package_roots", {}).items():
        if path.startswith(prefix):
            package_root = root / parent
            parts = (root / path).relative_to(package_root).with_suffix("").parts
            if not all(part.isidentifier() for part in parts):
                raise ValueError(f"invalid Python test module path: {path}")
            module = ".".join(parts)
            if script_style:
                return [sys.executable, "-m", module], package_root
            return [sys.executable, "-m", "unittest", module, "-v"], package_root
    if script_style:
        return [sys.executable, rel], cwd
    d = os.path.dirname(rel) or "."
    return [sys.executable, "-m", "unittest", "discover", "-s", d, "-t", d, "-p", os.path.basename(rel), "-v"], cwd


RAN = re.compile(r"^Ran (\d+) tests? in ", re.M)
UNITTEST = re.compile(r"^\s*(import .*\bunittest\b|from unittest[ .])", re.M)
PYTEST_FUNCTION = re.compile(r"^(async )?def test_", re.M)


def run_one(path: str, root: Path, timeout: int) -> tuple[str, bool, str]:
    cmd, cwd = command(path, root)
    try:
        p = run_bounded(cmd, cwd=cwd, capture_output=True, text=True, timeout=timeout,
                           stdin=subprocess.DEVNULL)
    except subprocess.TimeoutExpired as e:
        out = (e.stdout or "") + (e.stderr or "") if isinstance(e.stdout, str) else ""
        return path, False, f"{out}\ntimed out after {timeout} s"
    out = p.stdout + p.stderr
    ok = p.returncode == 0
    hooked = bool(CONFIG.get("command_hook") and CONFIG["command_hook"](path, root))  # its runner judges it
    if ok and not hooked and kind_of(path) == "py" and UNITTEST.search((root / path).read_text(errors="replace")):
        counts = RAN.findall(out)
        if not counts or int(counts[-1]) == 0:
            ok = False
            out += "\nexit 0, but no final `Ran N tests` with N > 0: the file ran no test"
    return path, ok, f"$ (cd {os.path.relpath(cwd, root)} && {' '.join(cmd)})  exit {p.returncode}\n{out}"


# The lines that name a failing test, as the base-red classifier reads them (scripts/ci/test_reds.py TEST_FAILED):
# unittest's FAIL/ERROR headers, pytest's FAILED summary, Go's --- FAIL and cargo's "test X ... FAILED", and the bare
# `FAIL: test_name` a test file with its own runner prints (tests/test_ci_change_areas.py). Without that last form the
# check found no failing test in such a file, printed only its log's tail, and called a base red the pull request's
# (cmux#76071, 2026-12-13: 6 of 263 failed on the PR, 9 of 263 on feat-cmux-next, "its head run names no failing test").
FAILING_TEST_LINE = re.compile(r"^(?:(?:FAIL|ERROR|UNEXPECTED SUCCESS): \S+ \(.*|(?:FAIL|ERROR): test\w*|FAILED \S+::\S+.*"
                               r"|\s*--- FAIL: \S+ \(.*"
                               r"|test \S+ \.\.\. FAILED)$", re.M)
SHOWN_CHARS = 20000


def shown(out: str, limit: int = SHOWN_CHARS) -> str:
    """OUT as its log group prints it: its last LIMIT characters, after the failing-test lines the cut dropped. Before
    2026-12-06 only the tail printed, so a long assertion diff pushed every FAIL: header out of the log: cmux#75241's
    tests/test_cmux_next_route.py printed "FAILED (failures=4)" naming none, and base_red_excuse could not tell its
    reds from the base's ("its log reports more failing tests than it names")."""
    if len(out) <= limit:
        return out
    cut_at = len(out) - limit
    dropped = [m.group(0).strip() for m in FAILING_TEST_LINE.finditer(out) if m.start() < cut_at]
    head = "".join(f"{line}\n" for line in dropped)
    note = (f"[failing tests named above the cut; the output's last {limit} characters follow]\n" if dropped
            else f"[the output's last {limit} characters]\n")
    return head + note + out[cut_at:]


# A changed test file that fails the same way at the merge parent (2026-12-09). The check runs only on pull requests,
# so the base-red classifier has no base verdict to compare its red with and refused it ("no feat-cmux-next run of its
# workflow has a verdict for it to compare with"): 73 of the 165 PRs refused that way in the 24 h to 2026-12-09
# 23:50Z were this check. cmux#78613 changed scripts/cmux-next/loop.py and its tests/test_loop_shim.py, whose three
# ShimRefreshedOnPush tests already failed on feat-cmux-next. With a BASE (--base, or CHANGED_TESTS_BASE: the
# workflow's merge parent HEAD^1), each failed file runs again at BASE in a detached worktree. Its red is the base's
# only when the file exists there, both runs name failing tests, and every test failing at the head fails at BASE
# too; then it is reported and not counted. A crash, a timeout, a run naming no failing test, a file new in the PR or
# any test failing only at the head stays a failure. Detector: tests/test_changed_test_files_merge_parent.py.
def failing_tests(out: str) -> set[str]:
    """The failing tests OUT names (FAILING_TEST_LINE), without their timing or message."""
    return {re.sub(r"\s+\(\d+(?:\.\d+)?s\)$", "", m.group(0).strip()) for m in FAILING_TEST_LINE.finditer(out)
            if "_FailedTest" not in m.group(0)}  # a module that did not import: a crash, never a test to compare


def base_worktree(root: Path, base: str, stable: Path | str | None = None) -> Path | None:
    """A detached worktree of ROOT at BASE with ci-stable laid over it as the head had it (staged_tests.lay_base:
    STABLE, $CI_STABLE_ROOT or $RUNNER_TEMP/ci-infra-stable), or None when git cannot make one (BASE not fetched) or
    the lay fails: a base run of other bytes than the head's never excuses a red (cmux#82289, 2026-12-14)."""
    import tempfile
    import staged_tests
    where = Path(tempfile.mkdtemp(prefix="changed-tests-base-"))
    try:
        made = subprocess.run(["git", "-C", str(root), "worktree", "add", "--detach", str(where / "tree"), base],
                              capture_output=True, text=True, stdin=subprocess.DEVNULL)
    except OSError:
        shutil.rmtree(where, ignore_errors=True)
        raise
    if made.returncode != 0:
        shutil.rmtree(where, ignore_errors=True)
        return None
    tree = where / "tree"
    try:
        laid = staged_tests.lay_base(tree, stable)
    except (SystemExit, OSError) as exc:
        print(f"::warning::could not lay ci-stable over the merge parent's worktree ({exc}); no red is excused")
        remove_base_worktree(root, tree)
        return None
    if laid is None:
        print("base rerun: no ci-stable root (CI_STABLE_ROOT, $RUNNER_TEMP/ci-infra-stable); the merge parent runs "
              "its own tests/ and scripts/ci, as this run's head did")
    return tree


def remove_base_worktree(root: Path, tree: Path) -> None:
    """Release only this invocation's detached checkout, even if replay made untracked files."""
    try:
        removed = subprocess.run(["git", "-C", str(root), "worktree", "remove", "--force", str(tree)],
                                 capture_output=True, text=True, stdin=subprocess.DEVNULL)
        if removed.returncode != 0:
            print(f"::warning::could not remove base replay worktree {tree}: {removed.stderr.strip()}")
            return
        tree.parent.rmdir()
    except OSError as exc:
        print(f"::warning::could not clean base replay worktree {tree}: {exc}")


def same_at_base(path: str, head_out: str, base_root: Path | None, timeout: int) -> tuple[bool, str]:
    """Whether PATH's red at the head is the base's: (True, why) only on the rule above, else (False, why)."""
    head = failing_tests(head_out)
    if not head:
        return False, "its head run names no failing test (a crash, a timeout or a summary only)"
    if base_root is None:
        return False, "the merge parent could not be checked out"
    if not (base_root / path).is_file():
        return False, "the file does not exist at the merge parent"
    _, ok, out = run_one(path, base_root, timeout)
    if ok:
        return False, "it passes at the merge parent"
    base = failing_tests(out)
    if new := sorted(head - base):
        return False, f"failing only at the head: {new}"
    return True, f"its {len(head)} failing test(s) fail at the merge parent too: {sorted(head)}"


UNITTEST_SUMMARY = re.compile(
    r"^Ran (\d+) tests? in [^\n]+\n\s*\n(?:OK|FAILED)(?: \(([^\n]*)\))?\s*$", re.M
)


def reported_counts(out: str) -> tuple[int | None, int | None]:
    """One complete unittest summary's reported count and skips; never guess from other runners."""
    matches = list(UNITTEST_SUMMARY.finditer(out))
    if len(matches) != 1 or len(RAN.findall(out)) != 1:
        return None, None
    match = matches[0]
    skips = re.search(r"(?:^|, )skipped=(\d+)(?:,|$)", match[2] or "")
    return int(match[1]), int(skips[1]) if skips else 0


def observed_commit(root: Path, ref: str) -> str | None:
    """An observation of the checkout ref, not an immutable worktree attestation."""
    try:
        p = subprocess.run(["git", "-C", str(root), "rev-parse", "--verify", ref + "^{commit}"],
                           capture_output=True, text=True, stdin=subprocess.DEVNULL, timeout=5)
    except (OSError, subprocess.TimeoutExpired):
        return None
    sha = p.stdout.strip()
    return sha if p.returncode == 0 and re.fullmatch(r"[0-9a-f]{40}", sha) else None


def run(paths: list[str], root: Path = ROOT, jobs: int = 4, timeout: int = 600, base: str | None = None,
        stable: Path | str | None = None) -> int:
    checkout_start = observed_commit(root, "HEAD")
    comparison_base = observed_commit(root, base) if base else None
    failed, base_reds = [], []
    results = []
    with concurrent.futures.ThreadPoolExecutor(max_workers=max(1, jobs)) as pool:
        for path, ok, out in pool.map(lambda p: run_one(p, root, timeout), paths):
            print(f"::group::{'ok' if ok else 'FAILED'} {path}")
            print(shown(out))
            print("::endgroup::")
            results.append((path, ok, out))
    # Crashes, timeouts and import failures without a named failing test can never
    # be excused as a base red. Do not materialize the entire base for those alone.
    base_root = base_worktree(root, base, stable) if base and any(not ok and failing_tests(out) for _, ok, out in results) else None
    try:
        for path, ok, out in results:
            if ok:
                continue
            if base:
                shared, why = same_at_base(path, out, base_root, timeout)
                if shared:
                    print(f"::warning file={path}::changed test file fails the same way at the merge parent {base}, "
                          f"a base red, not this pull request's: {why}")
                    base_reds.append(path)
                    continue
                print(f"changed test file {path} is not a base red at {base}: {why}")
            print(f"::error file={path}::changed test file failed")
            failed.append(path)
    finally:
        if base_root is not None:
            remove_base_worktree(root, base_root)
    checkout_end = observed_commit(root, "HEAD")
    for path, ok, out in results:
        count, skips = reported_counts(out)
        receipt = {"schema": 1, "path": path, "checkout_at_start": checkout_start,
                   "checkout_at_end": checkout_end, "comparison_base": comparison_base,
                   "verdict": "file_passed" if ok else "base_red" if path in base_reds else "failed",
                   "reported_tests": count, "reported_skips": skips}
        print("changed-test-file-receipt: " + json.dumps(receipt, separators=(",", ":")))
    print(f"{len(paths) - len(failed) - len(base_reds)} of {len(paths)} changed test files passed"
          + (f"; red at the merge parent too: {base_reds}" if base_reds else "")
          + (f"; failed: {failed}" if failed else ""))
    return 1 if failed else 0


def main(argv: list[str]) -> int:
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("--root", default=str(ROOT))
    ap.add_argument("--explain", action="store_true", help="print the whole routing as JSON")
    ap.add_argument("--run", nargs="*", metavar="PATH", help="run each test file, its own command")
    ap.add_argument("-j", type=int, default=4)
    ap.add_argument("--timeout", type=int, default=600)
    ap.add_argument("--base", default=os.environ.get("CHANGED_TESTS_BASE") or None,
                    help="with --run: a failed file is run again at this ref (the merge parent), and a red it shares "
                         "test for test is reported, not counted (also CHANGED_TESTS_BASE)")
    ap.add_argument("--ci-stable", default=None, metavar="DIR",
                    help="with --base: the ci-stable checkout laid over the head, laid over the merge parent too "
                         "(default $CI_STABLE_ROOT, else $RUNNER_TEMP/ci-infra-stable)")
    a = ap.parse_args(argv)
    root = Path(a.root)
    if a.run is not None:
        return run(a.run, root, a.j, a.timeout, a.base, a.ci_stable)
    r = route(sys.stdin.read().splitlines(), root, base=os.environ.get("GITHUB_BASE_REF") or "")
    if a.explain:
        print(json.dumps(r, indent=2))
    else:
        print(f"changed_tests={' '.join(r['run'])}")
        print(f"suites={' '.join(sorted(r['suites']))}")
    for path, why in r["allowed"].items():
        if why.startswith(NOT_RUN):
            print(f"::warning file={path}::{why} ({CONFIG['unrun']})", file=sys.stderr)
            continue
        if why.startswith(NOT_HELD):
            print(f"::warning file={path}::{why}", file=sys.stderr)
            continue
        print(f"changed test file not run here ({CONFIG['allow']}): {path}: {why}", file=sys.stderr)
    for suite, paths in r["suites"].items():
        print(f"changed test files turn on {suite}: {' '.join(paths)}", file=sys.stderr)
    for path, why in r["routed"].items():
        print(f"changed test file routed: {path}: {why}", file=sys.stderr)
    if r["unmapped"]:
        for path in r["unmapped"]:
            print(f"::error file={path}::changed test file no CI job runs: give its kind or path a suite in "
                  f"{Path(__file__).name}'s CONFIG, name it in a pull-request workflow, or allow it in "
                  f"{CONFIG['allow']} with the reason", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
