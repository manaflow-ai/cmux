#!/usr/bin/env python3
"""Run cmux's CI guard tests from this repository against a manaflow-ai/cmux checkout.

Leo, 2026-12-07: "i merged all those things. those 99% feel like infra/ci. so idk why it's still going in the
monorepo." cmux's CI scripts (scripts/ci/**) and the tests that guard its workflows live here (cmux/), so a CI fix
lands in cmux-infra on green and never needs a product PR. GitHub reads workflow YAML only from the repository it
runs in, so .github/workflows stays in cmux; these tests read it from the cmux checkout they are given.

How a run works:
  1. overlay: cmux/scripts/ci/** and cmux/tests/** from this repository are copied over the cmux checkout
     (ROOT = parents[1] in every test, so a test reads the cmux tree it sits in);
  2. each file in cmux/guards.txt runs by itself from the cmux root (python3 FILE or bash FILE), in parallel, each
     inside --timeout;
  3. a failed file runs again on the base: the same cmux commit with --base-infra's copy over it (the pull request's
     base of this repository, or ci-stable on a main run), or cmux's own files when the base has none. A file red on
     the base too is base red: named with its failure lines, not this change's, and it fails no run. The run fails on
     a file that passes on the base and fails here (a new red), and on a cmux test of a script this change alters that
     fails more cases here than on the base. The base itself says which reds are base reds, on every run: no hand-kept
     list does. cmux-infra#8197's cmux/base_reds.txt failed every main run on a base red it did not record, so each
     red cmux's feat-cmux-next made froze ci-stable until someone added its line (2026-12-14: #8405, then #8673).

  run_guards.py --cmux PATH [--base-infra PATH] [--jobs N] [--timeout S] [--only FILE...]

--cmux is overwritten in place (a disposable CI checkout, or a `git worktree add`); the base rerun uses a
`git worktree` of the same commit next to it.
"""
from __future__ import annotations

import argparse
import concurrent.futures
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import threading
import time
from contextlib import ExitStack, contextmanager
from pathlib import Path

HERE = Path(__file__).resolve().parent  # cmux-infra/cmux


REQUIREMENTS = HERE / "requirements.txt"  # the guards' declared Python dependencies (PyYAML: 270 tests read workflow YAML)

# These guards took the longest on two four-worker hosted runs. Start them early so
# they can overlap the rest of the manifest instead of holding the last worker open.
LONG_GUARDS = (
    "tests/test_script_module_loads.py",
    "tests/test_ios_sim_ui_profile.py",
    "tests/test_git_fixture_cleanup.py",
    "tests/test_ci_cmux_next_compile_status.py",
    "tests/test_fresh_home_launch_smoke.py",
    "tests/test_nightly_next_recovery.py",
    "tests/test_ci_job_list_fixture_mutations.py",
    "tests/test_seed_zig_package_archives.sh",
)


# The module each requirement installs, where its import name differs from its distribution name.
IMPORT_NAMES = {"pyyaml": "yaml"}


def requirement_modules(text: str) -> list[str]:
    """The import name of each requirement line ("PyYAML>=6" -> "yaml", "bashlex>=0.18" -> "bashlex")."""
    import re
    out = []
    for line in text.splitlines():
        line = line.split("#", 1)[0].strip()
        if not line:
            continue
        name = re.split(r"[<>=!~;\[ ]", line, maxsplit=1)[0].strip().lower()
        out.append(IMPORT_NAMES.get(name, name.replace("-", "_")))
    return out


def missing_requirements() -> list[str]:
    """Every REQUIREMENTS module this Python cannot import. 2026-12-09 (cmux-infra#3491's guard shard): only yaml
    was checked, so a runner with PyYAML but no bashlex never built the venv and
    tests/test_check_ghostty_zig_workflows.py sat in "base red" on ModuleNotFoundError."""
    import importlib.util
    return [m for m in requirement_modules(REQUIREMENTS.read_text()) if importlib.util.find_spec(m) is None]


def prepare_guard_venv(cache: Path, requirements: Path) -> Path:
    """Publish a reusable venv only after pip completes; concurrent callers share the install."""
    import fcntl
    import hashlib

    # A new namespace prevents older runners from mistaking our in-progress install for a cache hit.
    # Venvs also depend on the interpreter that creates them, not just the requirements text.
    identity = f"{sys.implementation.cache_tag}:{sys.executable}:{sys.version}".encode()
    digest = hashlib.sha256(identity + b"\0" + requirements.read_bytes()).hexdigest()[:12]
    cache.mkdir(parents=True, exist_ok=True)
    venv = cache / f"cmux-guards-venv-v2-{digest}"
    py = venv / "bin" / "python3"
    ready = venv / ".install-complete"
    with (cache / f"{venv.name}.lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        if not ready.is_file() or not py.is_file():
            ready.unlink(missing_ok=True)
            subprocess.run([sys.executable, "-m", "venv", str(venv)], check=True)
            subprocess.run([str(py), "-m", "pip", "install", "--quiet", "--disable-pip-version-check", "-r",
                            str(requirements)], check=True)
            ready.touch()
    return py


def ensure_requirements() -> None:
    """Re-run under a completed cached venv when this Python lacks requirements."""
    if os.environ.get("CMUX_GUARDS_VENV") == "0":
        return
    missing = missing_requirements()
    if not missing:
        return
    if os.environ.get("CMUX_GUARDS_IN_VENV") == "1":
        raise SystemExit(f"guard venv is missing required modules: {', '.join(missing)}")
    cache = Path(os.environ.get("XDG_CACHE_HOME", Path.home() / ".cache"))
    py = prepare_guard_venv(cache, REQUIREMENTS)
    os.environ["CMUX_GUARDS_IN_VENV"] = "1"
    os.execv(str(py), [str(py), str(Path(__file__).resolve()), *sys.argv[1:]])


OWNER_PATHS = ".cmux-guard-owned-paths.json"


def overlay_owned_paths(src: Path) -> list[str]:
    """The paths the owner supplies to the disposable guard checkout."""
    paths = set()
    for sub in ("scripts/ci", "tests"):
        directory = src / sub
        if not directory.is_dir():
            continue
        for path in directory.rglob("*"):
            relative = path.relative_to(src)
            if "__pycache__" in relative.parts or path.name.endswith(".pyc"):
                continue
            if path.is_file() or path.is_symlink():
                paths.add(relative.as_posix())
    return sorted(paths)


def overlay(src: Path, cmux: Path) -> None:
    """Copy src/scripts/ci and src/tests over cmux, keeping modes.

    A file cmux's .github/ci-infra.manifest lists (one this repository owns) that src no longer has is removed, as
    the retired sync removed it, so a deletion here is judged on the tree it will make: a scan over scripts/ci would
    otherwise still find the stale copy. Files cmux owns (not in the manifest) stay.

    A test cmux holds with the exact bytes of src/staged/tests/X (an infra-reviewed copy of a cmux pull request's edit,
    scripts/ci/staged_tests.py) keeps cmux's bytes: once that pull request lands, its test runs here, not the older
    cmux/tests/X, so ci-stable does not hold on a test edit cmux-infra already accepted."""
    staged_tests = _staged_tests()
    keep = staged_tests.kept(src / staged_tests.STAGED, staged_tests.tree_reader(cmux))
    kept_bytes = {rel: (cmux / rel).read_bytes() for rel in keep}
    for sub in ("scripts/ci", "tests"):
        s = src / sub
        if not s.is_dir():
            continue
        shutil.copytree(s, cmux / sub, dirs_exist_ok=True, symlinks=True,
                        ignore=shutil.ignore_patterns("__pycache__", "*.pyc"))
    copies = staged_tests.staged_copies(src / staged_tests.STAGED)
    for rel in keep:
        # cmux's bytes equal one staged copy of rel: the primary or a tests/X.<tag>.staged variant (there may be no primary)
        want = kept_bytes[rel]
        match = next(f for f, d in sorted(copies[rel].items()) if d == staged_tests.sha256(want))
        shutil.copyfile(match, cmux / rel)
        print(f"{rel}: cmux's copy runs (cmux-infra staged these bytes)", flush=True)
    for relative in owned_paths(cmux):
        if relative.startswith(("scripts/ci/", "tests/")) and not (src / relative).exists():
            stale = cmux / relative
            if stale.is_file() or stale.is_symlink():
                stale.unlink()
    # tests/test_ci_workflow_guards_are_wired.py counts what this list runs as wired: it reads it at the tree's root.
    if (src / "guards.txt").is_file():
        shutil.copy2(src / "guards.txt", cmux / "guards.txt")
        # Owner-only evidence from the exact overlay source, including base
        # comparisons. The retired product manifest cannot describe this tree.
        (cmux / OWNER_PATHS).write_text(
            json.dumps(overlay_owned_paths(src)) + "\n", encoding="utf-8")


def _staged_tests():
    """scripts/ci/staged_tests.py beside this file (loaded by path: scripts/ci is not a package)."""
    import importlib.util
    spec = importlib.util.spec_from_file_location("staged_tests", HERE / "scripts" / "ci" / "staged_tests.py")
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


def owned_paths(cmux: Path) -> list[str]:
    """The paths cmux's .github/ci-infra.manifest lists ("<sha256>  <path>" lines); none without a manifest."""
    manifest = cmux / ".github" / "ci-infra.manifest"
    if not manifest.is_file():
        return []
    out = []
    for line in manifest.read_text(encoding="utf-8").splitlines():
        parts = line.split(None, 1)
        if len(parts) == 2 and not line.startswith("#"):
            out.append(parts[1].strip())
    return out


def guards(src: Path) -> list[str]:
    """Manifest paths in order, each once: two PRs adding the same line merge cleanly,
    and a repeated line must not red every shard and freeze ci-stable (2026-12-14)."""
    lines = [line.strip() for line in (src / "guards.txt").read_text().splitlines()
             if line.strip() and not line.startswith("#")]
    planned = list(dict.fromkeys(lines))
    for path in sorted({p for p in lines if lines.count(p) > 1}):
        print(f"run_guards: guards.txt lists {path} more than once; running it once", file=sys.stderr)
    return planned


# A cmux test with no copy under tests/ here runs in cmux's jobs against ci-infra/stable's scripts, so a change that
# breaks it reddens feat-cmux-next only after stable moves, where no change of this repository can fix the test.
# 2026-12-14: cmux-infra#8243 made nightly_speed.py record queue:<job> stages; cmux's own tests/test_nightly_speed.py
# still asserted the old stage set, and `nightly speed budget / speed` was red on feat-cmux-next until cmux#83888.
# On that day 365 cmux-only tests read a published script and 34 of them were in guards.txt. Leo, 2026-12-04: "fix
# every single class of problem". So each one runs here when this change alters a script it reads: green on the base
# and red here is this change's own red, and the fix is a copy of the test under tests/ here (it is then published
# with the script, and run_guards and the cmux jobs run that copy).
_SCRIPT_PATH = re.compile(r"""scripts["']?\s*[,/]\s*["']?ci["']?\s*[,/]\s*["']?([A-Za-z0-9_]+)\.py""")
_IMPORT = re.compile(r"^\s*(?:import|from)\s+([A-Za-z0-9_]+)", re.M)
_SCRIPTS_CI = re.compile(r"scripts.{0,12}ci")


def changed_scripts(src: Path, base_src: Path) -> set[str]:
    """Module names of src/scripts/ci/*.py whose bytes differ from base_src's (new ones included)."""
    out = set()
    for path in (src / "scripts" / "ci").glob("*.py"):
        base = base_src / "scripts" / "ci" / path.name
        if not base.is_file() or base.read_bytes() != path.read_bytes():
            out.add(path.stem)
    return out


def scripts_read(text: str, modules: set[str]) -> set[str]:
    """Which of MODULES a test's TEXT loads: by a scripts/ci/X.py path, or `import X` once it names scripts/ci."""
    found = set(_SCRIPT_PATH.findall(text))
    if _SCRIPTS_CI.search(text):
        found |= set(_IMPORT.findall(text))
    return found & modules


def script_readers(cmux: Path, src: Path, base_src: Path | None) -> list[str]:
    """cmux's own tests/**/test_*.py (no copy under src/tests) that read a script this change alters; none with no
    base to compare against."""
    if base_src is None or not (base_src / "scripts" / "ci").is_dir():
        return []
    changed = changed_scripts(src, base_src)
    if not changed:
        return []
    listed = subprocess.run(["git", "-C", str(cmux), "ls-files", "-z", "--", "tests"],
                            capture_output=True, check=True).stdout.decode(errors="replace")
    out = []
    for rel in filter(None, listed.split("\0")):
        name = rel.rsplit("/", 1)[-1]
        if not (name.startswith("test_") and name.endswith(".py")) or (src / rel).exists():
            continue
        try:
            text = (cmux / rel).read_text(encoding="utf-8", errors="replace")
        except OSError:
            continue
        if scripts_read(text, changed):
            out.append(rel)
    return sorted(out)


_FAILING = re.compile(r"^(?:FAIL|ERROR): (\S+) \(([^)]*)\)", re.M)


def failing_names(out: str) -> set[str]:
    """The cases a guard file's OUTPUT names as failing (unittest's FAIL:/ERROR: lines); with none named, its last line
    with paths blanked, so a file that dies before unittest still compares by why it died."""
    names = {f"{where}:{name}" for name, where in _FAILING.findall(out)}
    if names:
        return names
    last = [line.strip() for line in out.splitlines() if line.strip()]
    return {re.sub(r"(?:/[^\s'\"/]+)+/?", "<path>", last[-1])} if last else set()


# Each guard file's median seconds of its worker over recent main runs (shard balancing). A file red on head holds its
# worker for its head run and its base rerun, so its cost is both: on 2026-12-11 the two base-red files of about 220 s
# each held a shard for about 440 s while the balance counted 173 and 191 s (cmux-infra runs 48856139414,
# 48857061730, 48859896611), so two of six shards ran about 450 s and four about 200 s.
TIMES = HERE / "guard_times.json"

def shard(paths: list[str], index: int, count: int, times: dict[str, float]) -> list[str]:
    """The files of shard INDEX (0-based) of COUNT: longest first, each to the shard with the least time so far (LPT),
    a file with no measured time counted at the median. Every shard computes the same split from the same inputs, so
    the shards together run each file exactly once. Within the shard the order is longest first."""
    if count < 1 or not 0 <= index < count:
        raise ValueError("guard shard index must be within its positive shard count")
    known = sorted(times.get(p) for p in paths if times.get(p) is not None)
    default = known[len(known) // 2] if known else 1.0
    # The historical table rounds elapsed seconds to tenths. A recorded 0.0
    # still consumes a worker; zero-cost entries otherwise all accumulate on
    # the least-loaded shard without ever increasing its estimated load.
    cost = {p: max(0.05, times.get(p, default)) for p in paths}
    loads, mine = [0.0] * count, []
    for p in sorted(paths, key=lambda p: (-cost[p], p)):
        k = min(range(count), key=lambda i: (loads[i], i))
        loads[k] += cost[p]
        if k == index:
            mine.append(p)
    return mine


def run_one(path: str, root: Path, timeout: int) -> tuple[str, bool, float, str]:
    cmd = ["bash", path] if path.endswith(".sh") else [sys.executable, path]
    t = time.monotonic()
    env = dict(os.environ, PYTHONDONTWRITEBYTECODE="1")
    try:
        p = subprocess.run(cmd, cwd=root, capture_output=True, text=True, timeout=timeout, env=env,
                           stdin=subprocess.DEVNULL)
        ok, out = p.returncode == 0, (p.stdout + p.stderr)
    except subprocess.TimeoutExpired as e:
        ok, out = False, f"timed out after {timeout}s\n{(e.stdout or b'')[-2000:]!r}"
    return path, ok, time.monotonic() - t, out


def case_timings(path: str, output: str) -> list[str]:
    """Bounded timing records already emitted by the fresh-home test runner."""
    if path != "tests/test_fresh_home_launch_smoke.py":
        return []
    import re
    rows = output.splitlines()
    header = "Slowest fresh-home smoke cases:"
    for index in range(len(rows) - 1, -1, -1):
        if rows[index] != header:
            continue
        found = []
        for row in rows[index + 1:index + 11]:
            if not re.fullmatch(r"\s*\d+\.\d{3}s\s+[A-Za-z0-9_.]+\s*", row):
                break
            found.append(row.strip())
        return found
    return []


def run_all(paths: list[str], root: Path, jobs: int, timeout: int, *,
            prioritize: bool = False, on_fail=None) -> dict[str, tuple[bool, float, str]]:
    """Run every guard file; on_fail(path), when given, runs in the same worker right after a file fails (the base rerun),
    so a red file's base verdict is ready while the rest of the manifest still runs."""
    order = list(range(len(paths)))
    if prioritize:
        priority = {path: index for index, path in enumerate(LONG_GUARDS)}
        order.sort(key=lambda index: priority.get(paths[index], len(priority)))

    def work(path: str):
        result = run_one(path, root, timeout)
        if on_fail is not None and not result[1]:
            on_fail(path)
        return result

    res = {}
    with concurrent.futures.ThreadPoolExecutor(jobs) as pool:
        futures = {index: pool.submit(work, paths[index]) for index in order}
        for future in concurrent.futures.as_completed(futures.values()):
            if future.exception() is None:
                path, ok, dt, out = future.result()
                print(f"{'ok  ' if ok else 'FAIL'} {dt:6.1f}s {path}", flush=True)
                if timing := case_timings(path, out):
                    print(f"::group::case timings: {path}\n" + "\n".join(timing) + "\n::endgroup::", flush=True)
        # Keep the summary and unexpected exception order tied to the input.
        for index in range(len(paths)):
            path, ok, dt, out = futures[index].result()
            res[path] = (ok, dt, out)
    return res


def base_red_reason(out: str, lines: int = 12) -> str:
    """The lines that say why a guard file failed (FAIL:/ERROR:/Error/assertion lines), else its last lines."""
    import re
    text = out.splitlines()
    picked = [l for l in text if re.match(r"\s*(FAIL:|ERROR:|FAIL |[A-Za-z_.]*(Error|Exception)\b)", l)]
    return "\n".join((picked or text)[-lines:]) or "(no output)"


@contextmanager
def base_tree(cmux: Path, base_infra: Path | None):
    """Own only this run's temporary checkout; release it even if overlay or a guard raises."""
    with tempfile.TemporaryDirectory(prefix="cmux-guards-base.") as tmp:
        tree = Path(tmp) / "cmux"
        subprocess.run(["git", "-C", str(cmux), "worktree", "add", "-q", "--detach", str(tree), "HEAD"], check=True)
        try:
            if base_infra is not None and (base_infra / "guards.txt").is_file():
                overlay(base_infra, tree)
            yield tree
        finally:
            subprocess.run(["git", "-C", str(cmux), "worktree", "remove", "--force", str(tree)], check=True)


def guard_execution_receipt(paths: list[str], head: dict[str, tuple[bool, float, str]],
                            base_reds: list[str], flaky: list[str], new_reds: list[str], *,
                            product_sha: str, shard_spec: str | None) -> dict:
    """One explicit file-level verdict per planned path, independent of aggregate CI success."""
    planned = set(paths)
    classes = {"base_red": set(base_reds), "flaky": set(flaky), "new_red": set(new_reds)}
    verdicts = {}
    for path in sorted(planned):
        matching = [name for name, group in classes.items() if path in group]
        if path not in head:
            verdicts[path] = "missing"
        elif head[path][0]:
            verdicts[path] = "unclassified" if matching else "passed"
        else:
            verdicts[path] = matching[0] if len(matching) == 1 else "unclassified"
    unexpected = sorted(set(head) - planned)
    duplicates = len(paths) - len(planned)
    complete = not (unexpected or duplicates or any(v in ("missing", "unclassified") for v in verdicts.values()))
    return {"schema": 1, "product_sha": product_sha, "shard": shard_spec,
            "selected_count": len(paths), "reported_count": len(head), "verdicts": verdicts,
            "unexpected": unexpected, "duplicate_count": duplicates, "complete": complete}


def main(argv: list[str] | None = None) -> int:
    ensure_requirements()
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("--cmux", type=Path, required=True)
    ap.add_argument("--base-infra", type=Path, help="the base's cmux/ folder of this repository")
    ap.add_argument("--jobs", type=int, default=os.cpu_count() or 4)
    ap.add_argument("--timeout", type=int, default=600)
    ap.add_argument("--only", nargs="*", help="run these guard files only")
    ap.add_argument("--shard", help="I/N: run only shard I (1-based) of N, balanced by --times")
    ap.add_argument("--times", type=Path, default=TIMES, help="guard file -> seconds JSON for --shard")
    a = ap.parse_args(argv)
    cmux = a.cmux.resolve()
    if not (cmux / ".github" / "workflows").is_dir():
        print(f"{cmux}: not a cmux checkout (no .github/workflows)", file=sys.stderr)
        return 2
    # Without the base nothing is compared: every red is charged as new and no cmux test of an altered script runs. CI
    # always has a base (cmux-guards.yml lays HERE's parent commit's cmux/ at base/cmux), so its absence there is a
    # broken step, said here instead of a run that quietly checks less.
    if a.base_infra is not None and not (a.base_infra / "guards.txt").is_file():
        print(f"::error::--base-infra {a.base_infra} has no guards.txt: not the base's cmux/ folder", file=sys.stderr)
        return 2
    if a.base_infra is None and not a.only and os.environ.get("GITHUB_ACTIONS") == "true":
        print("::error::run_guards.py in CI needs --base-infra (the base's cmux/ folder): without it no cmux test of an "
              "altered script runs and no red is compared with the base", file=sys.stderr)
        return 2
    paths = a.only or guards(HERE)
    if len(set(paths)) != len(paths):
        ap.error("duplicate guard paths in execution plan")
    readers = [] if a.only else [p for p in script_readers(cmux, HERE, a.base_infra.resolve() if a.base_infra else None)
                                  if p not in paths]
    if readers:
        print(f"cmux's own tests of the scripts this change alters ({len(readers)}): {readers}", flush=True)
        paths = paths + readers
    prioritize = not a.only
    if a.shard is not None:
        i, separator, n = a.shard.partition("/")
        try:
            if not separator:
                raise ValueError("missing shard separator")
            index, count = int(i) - 1, int(n)
            if count < 1 or not 0 <= index < count:
                raise ValueError("shard index out of range")
        except ValueError:
            ap.error("--shard must be I/N with 1 <= I <= N")
        times = json.loads(a.times.read_text()) if a.times.is_file() else {}
        paths = shard(paths, index, count, times)
        prioritize = False  # shard() already ordered them longest first
        print(f"shard {a.shard}: {len(paths)} guard files, about {sum(times.get(p, 0) for p in paths):.0f} s measured",
              flush=True)
    overlay(HERE, cmux)
    # A file that fails is rerun on the base the moment it fails, in its own worker, not after the whole manifest:
    # on 2026-12-08 100 of 636 files were red on head and base alike, and the second pass over them took about 400 s
    # of the step's 1090 s (cmux-infra run 48138196484).
    base_dir: Path | None = None
    base_resources = ExitStack()
    base_lock = threading.Lock()
    base: dict[str, tuple[bool, float, str]] = {}
    head_retry: dict[str, bool] = {}

    def rerun_on_base(path: str) -> None:
        nonlocal base_dir
        with base_lock:
            if base_dir is None:
                base_dir = base_resources.enter_context(
                    base_tree(cmux, a.base_infra.resolve() if a.base_infra else None))
        if (base_dir / path).exists():
            _, ok, dt, out = run_one(path, base_dir, a.timeout)
            base[path] = (ok, dt, out)
            print(f"base {'green' if ok else 'red  '} {dt:6.1f}s {path}", flush=True)  # its worker's other half
            if ok:
                # Green on the base: run it once more on head. A change that broke it fails again; a timing test that
                # lost a race on a loaded runner passes. 2026-12-09: main's cmux-guards runs 48385779545 and
                # 48386391021 each failed on one such file (test_fetch_ghostty_zig_packages.sh's 2 s stall, then
                # test_hung_test_watchdog.py), so ci-stable, which moves only on a green main run, held for an hour.
                head_retry[path] = run_one(path, cmux, a.timeout)[1]

    # run_all joins every worker before exiting, so the shared checkout outlives every base comparison.
    with base_resources:
        head = run_all(paths, cmux, a.jobs, a.timeout, prioritize=prioritize, on_fail=rerun_on_base)
    failed = [p for p, (ok, _, _) in head.items() if not ok]
    new_reds, base_reds, flaky = [], [], []
    for p in failed:
        if head_retry.get(p):
            flaky.append(p)
        else:
            (base_reds if p in base and not base[p][0] else new_reds).append(p)
    # A cmux test of a script this change alters that is red on the base too is still this change's red when the change
    # makes a case of it fail that the base does not: the replay of cmux-infra#8243 has test_nightly_speed.py red on a
    # Mac base (1 case) and red on head (2 cases), and counting it base red would pass exactly the change this catches.
    for p in [p for p in base_reds if p in readers]:
        more = sorted(failing_names(head[p][2]) - failing_names(base[p][2]))
        if more:
            base_reds.remove(p)
            new_reds.append(p)
            print(f"::error file=cmux/{p}::{p} (cmux's own test of a script this change alters) is red on the base too, "
                  f"and this change makes more of it fail: {more}")
    for p in flaky:  # named on the page every run, so a flaky file is seen and fixed, never silently passed
        print(f"::warning::{p} failed once on head, passed on the base and on a head retry (flaky):\n"
              f"{base_red_reason(head[p][2])}")
    for p in new_reds:
        why = "red on the base with fewer cases" if p in base and not base[p][0] else "green on the base"
        print(f"\n===== {p} (red here, {why}) =====\n{head[p][2][-6000:]}")
    # A base red is excused, so it is never fixed unless its reason is on the page: on 2026-12-09 cmux-infra#3491's
    # shard named 23 base reds and not one failure line, and the count only grew. Each one's last lines, folded.
    for p in base_reds:
        print(f"::group::base red: {p}\n{base_red_reason(head[p][2])}\n::endgroup::")
    sha = subprocess.run(["git", "-C", str(cmux), "rev-parse", "HEAD"], capture_output=True, text=True).stdout.strip()
    receipt = guard_execution_receipt(paths, head, base_reds, flaky, new_reds,
                                      product_sha=sha, shard_spec=a.shard)
    print("guard-execution-receipt: " + json.dumps(receipt, sort_keys=True), flush=True)
    if not receipt["complete"]:
        print("::error::guard execution receipt is incomplete or inconsistent")
    passed = [p for p, (ok, _, _) in head.items() if ok]
    print(f"\ncmux {sha}: {len(passed)} of {len(paths)} guard files passed; "
          f"base red ({len(base_reds)}): {base_reds}; flaky ({len(flaky)}): {flaky}; new red ({len(new_reds)}): {new_reds}")
    # A reader red on the base the same way is cmux's own red, not this change's: named, never charged.
    for p in base_reds:
        if p in readers:
            print(f"::warning file=cmux/{p}::{p} (cmux's own test of a script this change alters) is red on the base the same way")
    # A base red is red on this run's base too, so this change did not make it: it fails no run, main or pull request.
    # Only a red the base does not share (new_reds) holds ci-stable.
    return 1 if new_reds or not receipt["complete"] else 0


if __name__ == "__main__":
    sys.exit(main())
