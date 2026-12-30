#!/usr/bin/env python3
"""A started build on a base branch always finishes: no workflow cancels an in-progress run on main,
feat-cmux-next, nightly-next or a release tag.

Leo, about each new commit on main cancelling the compile already running (2026-12-05, paraphrased: he has
said this many times, stop doing it). GitHub keeps one run going and one waiting per concurrency group when
cancel-in-progress is false, so the newest commit still waits behind the running one and the middle commits
are skipped. With cancel-in-progress true, a busy base cancels every run before it finishes, and nothing
downstream (the golden compile, the nightly-next tick, the feed) ever sees a finished build.

This evaluates every workflow-level and job-level `concurrency.cancel-in-progress` (a literal or a `${{ }}`
expression) for each non-pull-request trigger the workflow has (push, schedule, workflow_dispatch with its
input defaults, workflow_run, workflow_call, repository_dispatch, release) on each base ref, and fails when it
can be true. A group that renders with the run's own github.run_id cancels nothing and is skipped. Pull-request runs may still cancel a
superseded run of the same pull request.

A run that may be cancelled on a base ref on purpose (a canceller workflow, a probe whose older run is
worthless) says so on the cancel-in-progress line: `# base-cancel-ok: <reason>`.

Handbook: cmuxterm-hq docs/handbook/base-push-cancels-the-running-build.md
Usage: [LINT_BASE_BRANCHES="main ..."] lint_base_cancel.py [WORKFLOW_DIR_OR_FILES...]   (default .github/workflows)
"""
from __future__ import annotations

import contextlib
import fnmatch
import json
import multiprocessing
import os
import pathlib
import re
import sys
import threading

import yaml

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
import gh_expressions  # noqa: E402  (finds each ${{ }}: a regex cuts at a }} in a string)

# The repository's base branches: a repo whose only base is main sets LINT_BASE_BRANCHES=main.
BASE_BRANCHES = tuple(b for b in os.environ.get("LINT_BASE_BRANCHES", "main feat-cmux-next nightly-next").split() if b)
TAG_REF = "refs/tags/v1.0.0"
PR_EVENTS = {"pull_request", "pull_request_target", "pull_request_review", "pull_request_review_comment",
             "merge_group", "issue_comment", "issues", "check_run", "check_suite", "status", "label",
             "discussion", "discussion_comment", "deployment_status", "branch_protection_rule", "create",
             "delete", "fork", "gollum", "milestone", "page_build", "project", "project_card",
             "project_column", "public", "registry_package", "watch"}
OK_MARK = "base-cancel-ok:"
# (workflow file, where) pairs that are not builds, for files a mark cannot be written into (a scheduled workflow
# whose text must match main's copy until a main twin lands). Each names why.
KNOWN_OK = {
    ("merge-freeze.yml", "job check"): "the PR freeze check: per-PR group, runs for pull_request_target; not a build",
}


_BASE_SAFE_LOADER = getattr(yaml, "CSafeLoader", yaml.SafeLoader)


class _Loader(_BASE_SAFE_LOADER):
    pass


def _construct_mapping(loader, node, deep=False):
    mapping = _Loader.__mro__[1].construct_mapping(loader, node, deep=deep)
    mapping["__line__"] = node.start_mark.line + 1
    return mapping


_Loader.add_constructor(yaml.resolver.BaseResolver.DEFAULT_MAPPING_TAG, _construct_mapping)
# YAML 1.1 reads a bare `on` as True; keep it a string.
_Loader.yaml_implicit_resolvers = {k: [(t, r) for t, r in v if t != "tag:yaml.org,2002:bool"]
                                   for k, v in _Loader.__mro__[1].yaml_implicit_resolvers.items()}


class _CallerLoader(_BASE_SAFE_LOADER):
    pass


_CallerLoader.yaml_implicit_resolvers = _Loader.yaml_implicit_resolvers


# ---------------------------------------------------------------- GitHub expression evaluation
TOKEN = re.compile(r"\s*(?:(?P<str>'(?:[^']|'')*')|(?P<num>-?\d+(?:\.\d+)?)|(?P<op>==|!=|<=|>=|&&|\|\||[!<>(),\[\]])"
                   r"|(?P<id>[A-Za-z_][A-Za-z0-9_\-]*(?:\.(?:[A-Za-z_*][A-Za-z0-9_\-]*))*)|(?P<dot>\.[A-Za-z_*][A-Za-z0-9_\-]*))")


class Unknown:
    """A value the lint cannot know (needs.*, steps.*, secrets.*): treated as an empty string."""


def tokenize(text):
    pos, out = 0, []
    text = text.strip()
    while pos < len(text):
        m = TOKEN.match(text, pos)
        if not m or m.end() == pos:
            raise ValueError(f"cannot read expression at {text[pos:pos+30]!r}")
        pos = m.end()
        kind = m.lastgroup
        out.append((kind, m.group(kind)))
    return out


def _num(v):
    if isinstance(v, bool):
        return 1.0 if v else 0.0
    if v is None:
        return 0.0
    if isinstance(v, (int, float)):
        return float(v)
    if isinstance(v, str):
        s = v.strip()
        if s == "":
            return 0.0
        try:
            return float(s)
        except ValueError:
            return float("nan")
    return float("nan")


def truthy(v):
    if v is None or v is False:
        return False
    if isinstance(v, (int, float)) and not isinstance(v, bool):
        return v != 0 and v == v
    if isinstance(v, str):
        return v != ""
    return True


def eq(a, b):
    if isinstance(a, str) and isinstance(b, str):
        return a.lower() == b.lower()
    if type(a) is type(b) and not isinstance(a, (int, float)):
        return a == b
    return _num(a) == _num(b)


def gstr(v):
    if v is None:
        return ""
    if isinstance(v, bool):
        return "true" if v else "false"
    if isinstance(v, float) and v.is_integer():
        return str(int(v))
    if isinstance(v, (dict, list)):
        return json.dumps(v)
    return str(v)


class Parser:
    def __init__(self, tokens, ctx):
        self.t, self.i, self.ctx = tokens, 0, ctx

    def peek(self):
        return self.t[self.i][1] if self.i < len(self.t) else None

    def take(self, want=None):
        tok = self.t[self.i]
        if want is not None and tok[1] != want:
            raise ValueError(f"expected {want}, got {tok[1]}")
        self.i += 1
        return tok

    def parse(self):
        v = self.orx()
        if self.i != len(self.t):
            raise ValueError(f"trailing tokens {self.t[self.i:]}")
        return v

    def orx(self):
        v = self.andx()
        while self.peek() == "||":
            self.take()
            r = self.andx()
            v = v if truthy(v) else r
        return v

    def andx(self):
        v = self.cmp()
        while self.peek() == "&&":
            self.take()
            r = self.cmp()
            v = r if truthy(v) else v
        return v

    def cmp(self):
        v = self.unary()
        while self.peek() in ("==", "!=", "<", ">", "<=", ">="):
            op = self.take()[1]
            r = self.unary()
            if op == "==":
                v = eq(v, r)
            elif op == "!=":
                v = not eq(v, r)
            else:
                a, b = _num(v), _num(r)
                v = {"<": a < b, ">": a > b, "<=": a <= b, ">=": a >= b}[op]
        return v

    def unary(self):
        if self.peek() == "!":
            self.take()
            return not truthy(self.unary())
        return self.primary()

    def primary(self):
        kind, val = self.take()
        if val == "(":
            v = self.orx()
            self.take(")")
            return self.index(v)
        if kind == "str":
            return val[1:-1].replace("''", "'")
        if kind == "num":
            return float(val)
        if kind == "id":
            low = val.lower()
            if low == "true":
                return True
            if low == "false":
                return False
            if low == "null":
                return None
            if self.peek() == "(":
                self.take("(")
                args = []
                while self.peek() != ")":
                    args.append(self.orx())
                    if self.peek() == ",":
                        self.take(",")
                self.take(")")
                return self.index(self.call(low, args))
            return self.index(self.lookup(val))
        raise ValueError(f"unexpected token {val}")

    def index(self, v):
        while self.i < len(self.t) and (self.t[self.i][0] == "dot" or self.peek() == "["):
            if self.t[self.i][0] == "dot":
                key = self.take()[1][1:]
                v = v.get(key, "") if isinstance(v, dict) else ""
                continue
            self.take("[")
            k = self.orx()
            self.take("]")
            v = v.get(gstr(k)) if isinstance(v, dict) else (v[int(_num(k))] if isinstance(v, list) and _num(k) < len(v) else None)
        return v

    def lookup(self, path):
        parts = path.split(".")
        cur = self.ctx
        for p in parts:
            if isinstance(cur, dict) and p in cur:
                cur = cur[p]
            elif isinstance(cur, dict) and p.lower() in {k.lower() for k in cur}:
                cur = next(v for k, v in cur.items() if k.lower() == p.lower())
            else:
                return ""
        return cur

    def call(self, name, args):
        if name == "contains":
            hay, needle = args
            if isinstance(hay, list):
                return any(eq(x, needle) for x in hay)
            return gstr(needle).lower() in gstr(hay).lower()
        if name == "startswith":
            return gstr(args[0]).lower().startswith(gstr(args[1]).lower())
        if name == "endswith":
            return gstr(args[0]).lower().endswith(gstr(args[1]).lower())
        if name == "format":
            fmt = gstr(args[0])
            return re.sub(r"\{(\d+)\}", lambda m: gstr(args[int(m.group(1)) + 1]), fmt.replace("{{", "\0").replace("}}", "\1")).replace("\0", "{").replace("\1", "}")
        if name == "fromjson":
            try:
                return json.loads(gstr(args[0]))
            except ValueError:
                return ""
        if name == "tojson":
            return json.dumps(args[0])
        if name == "join":
            sep = gstr(args[1]) if len(args) > 1 else ","
            return sep.join(gstr(x) for x in args[0]) if isinstance(args[0], list) else gstr(args[0])
        if name in ("always", "success"):
            return True
        if name in ("failure", "cancelled"):
            return False
        return ""


RUN_ID = "987654321987"


def interpolate(raw, ctx):
    """A string with ${{ }} pieces (a concurrency group) as GitHub renders it."""
    return gh_expressions.EXPRESSION.sub(lambda m: gstr(Parser(tokenize(m.group(1)), ctx).parse()), str(raw))


def evaluate(raw, ctx):
    """raw: a YAML scalar (bool, str with or without ${{ }})."""
    if isinstance(raw, bool):
        return raw
    if raw is None:
        return False
    s = str(raw).strip()
    m = gh_expressions.STRIPPED.fullmatch(s)
    if not m:
        return truthy(s) and s.lower() != "false"
    return truthy(Parser(tokenize(m.group(1)), ctx).parse())


# ---------------------------------------------------------------- contexts
def _triggers(doc):
    on = doc.get("on", doc.get(True))
    if isinstance(on, str):
        return {on: {}}
    if isinstance(on, list):
        return {e: {} for e in on}
    if isinstance(on, dict):
        return {k: (v or {}) for k, v in on.items() if k != "__line__"}
    return {}


def _input_defaults(spec):
    out = {}
    for name, inp in ((spec or {}).get("inputs") or {}).items():
        if name == "__line__" or not isinstance(inp, dict):
            continue
        d = inp.get("default", "")
        if inp.get("type") == "boolean":
            d = d if isinstance(d, bool) else str(d).lower() == "true"
        out[name] = d
    return out


def _branch_matches(spec, branch):
    if not isinstance(spec, dict):
        return True
    inc, exc = spec.get("branches"), spec.get("branches-ignore")
    if inc is None and exc is None:
        return spec.get("tags") is None  # tags-only push: no branch
    if inc is not None:
        return any(fnmatch.fnmatchcase(branch, p) for p in inc if not p.startswith("!"))
    return not any(fnmatch.fnmatchcase(branch, p) for p in exc)


def contexts(doc, callers=()):
    """Base-ref contexts the workflow runs in. A reusable workflow (workflow_call) runs in its callers' event:
    github.event_name there is the caller's, so it inherits each base-ref caller's contexts, with its own input
    defaults."""
    trig = _triggers(doc)
    for event, spec in trig.items():
        if event in PR_EVENTS:
            continue
        if event == "workflow_call":
            inputs = _input_defaults(spec)
            for caller in callers:
                for ctx in contexts(caller):
                    ctx = json.loads(json.dumps(ctx))
                    ctx["inputs"] = inputs
                    yield ctx
            continue
        refs = []
        if event == "push":
            refs = [f"refs/heads/{b}" for b in BASE_BRANCHES if _branch_matches(spec, b)]
            if isinstance(spec, dict) and spec.get("tags") is not None:
                refs.append(TAG_REF)
        elif event == "release":
            refs = [TAG_REF]
        elif event == "workflow_dispatch":
            refs = [f"refs/heads/{b}" for b in BASE_BRANCHES]
        else:  # schedule, workflow_run, repository_dispatch: the default branch
            refs = ["refs/heads/main"]
        inputs = _input_defaults(spec) if event == "workflow_dispatch" else {}
        for ref in refs:
            is_tag = ref.startswith("refs/tags/")
            name = ref.split("/", 2)[2]
            yield {
                "github": {"event_name": event, "ref": ref, "ref_name": name, "head_ref": "", "base_ref": "",
                           "ref_type": "tag" if is_tag else "branch", "repository": "manaflow-ai/cmux",
                           "event": {"action": "", "inputs": inputs, "workflow_run": {"head_branch": "main", "event": "push", "conclusion": "success"}},
                           "run_id": RUN_ID, "run_attempt": "1", "sha": "0" * 40},
                "inputs": inputs, "vars": {}, "env": {}, "needs": {}, "matrix": {}, "secrets": {}, "steps": {},
            }


def _concurrencies(doc):
    if isinstance(doc.get("concurrency"), dict):
        yield "workflow", doc["concurrency"]
    for job_id, job in (doc.get("jobs") or {}).items():
        if job_id != "__line__" and isinstance(job, dict) and isinstance(job.get("concurrency"), dict):
            yield f"job {job_id}", job["concurrency"]


def load(path: pathlib.Path):
    try:
        doc = yaml.load(path.read_text(), Loader=_Loader)
    except yaml.YAMLError:
        return None
    return doc if isinstance(doc, dict) else None


@contextlib.contextmanager
def _managed_fork_pool(workers: int):
    pool = multiprocessing.get_context("fork").Pool(processes=workers)
    try:
        yield pool
    except BaseException:
        pool.terminate()
        pool.join()  # bounded: pool workers terminated above
        raise
    else:
        pool.close()
        pool.join()  # bounded: pool closed after all slices finished


_POOL_FILES: list[pathlib.Path] = []
_POOL_CALLERS: dict[str, list[dict]] = {}


def _can_fork_pool(n_items: int, fn_name: str, fn_obj: object, *, min_items: int = 24) -> int:
    workers = min(os.cpu_count() or 1, 8)
    if (
        n_items >= min_items
        and workers >= 2
        and sys.platform != "win32"
        and threading.active_count() == 1
        and not multiprocessing.current_process().daemon
        and getattr(sys.modules.get(__name__), fn_name, None) is fn_obj
    ):
        return workers
    return 1


def _callers_slice(bounds: tuple[int, int]) -> list[tuple[str, dict]]:
    start, end = bounds
    files = _POOL_FILES
    pairs: list[tuple[str, dict]] = []
    for i in range(start, end):
        f = files[i]
        try:
            text = f.read_text(encoding="utf-8")
        except OSError:
            continue
        if "./.github/workflows/" not in text:
            continue
        try:
            doc = yaml.load(text, Loader=_CallerLoader)
        except yaml.YAMLError:
            continue
        if not isinstance(doc, dict):
            continue
        for job_id, job in (doc.get("jobs") or {}).items():
            uses = job.get("uses") if isinstance(job, dict) else None
            if isinstance(uses, str) and uses.startswith("./.github/workflows/"):
                pairs.append((uses.rsplit("/", 1)[1], doc))
    return pairs


def callers_of(files):
    """callee file name -> the docs of the workflows that call it (`uses: ./.github/workflows/<name>`)."""
    files = list(files)
    if not files:
        return {}
    global _POOL_FILES
    prev_files = _POOL_FILES
    _POOL_FILES = files
    try:
        n_items = len(files)
        workers = _can_fork_pool(n_items, "_callers_slice", _callers_slice, min_items=32)
        if workers >= 2:
            chunk = max(8, (n_items + workers * 2 - 1) // (workers * 2))
            slices = [(i, min(i + chunk, n_items)) for i in range(0, n_items, chunk)]
            try:
                out: dict[str, list[dict]] = {}
                with _managed_fork_pool(workers) as pool:
                    for pairs in pool.map(_callers_slice, slices):
                        for callee, doc in pairs:
                            out.setdefault(callee, []).append(doc)
                return out
            except (OSError, ValueError):
                pass
        out = {}
        for callee, doc in _callers_slice((0, n_items)):
            out.setdefault(callee, []).append(doc)
        return out
    finally:
        _POOL_FILES = prev_files


def lint_file(path: pathlib.Path, callers=()):
    text = path.read_text()
    if "cancel-in-progress" not in text and "\\x" not in text and "\\u" not in text:
        try:
            yaml.load(text, Loader=_BASE_SAFE_LOADER)
        except yaml.YAMLError as err:
            return [f"{path}: unreadable YAML ({err.__class__.__name__})"]
        return []
    lines = text.splitlines()
    try:
        doc = yaml.load(text, Loader=_Loader)
    except yaml.YAMLError as err:
        return [f"{path}: unreadable YAML ({err.__class__.__name__})"]
    if not isinstance(doc, dict):
        return []
    problems = []
    for where, conc in _concurrencies(doc):
        if "cancel-in-progress" not in conc:
            continue
        raw = conc["cancel-in-progress"]
        group = conc.get("group", "")
        start = conc.get("__line__", 1)
        cip_line = next((i + 1 for i in range(start - 1, min(len(lines), start + 40))
                         if re.match(r"\s*cancel-in-progress\s*:", lines[i])), start)
        window = "\n".join(lines[max(0, start - 2): cip_line + 1])
        if OK_MARK in window or (path.name, where) in KNOWN_OK:
            continue
        for ctx in contexts(doc, callers):
            try:
                if RUN_ID in interpolate(group, ctx):
                    continue  # a group of its own run cancels nothing
                hit = evaluate(raw, ctx)
            except (ValueError, IndexError) as err:
                problems.append(f"{path}:{cip_line}: {where}: cannot evaluate cancel-in-progress ({err})")
                break
            if hit:
                g = ctx["github"]
                problems.append(f"{path}:{cip_line}: {where}: cancel-in-progress is true on {g['event_name']} "
                                f"of {g['ref']}: a newer commit there cancels the running build. Make it "
                                f"`${{{{ github.event_name == 'pull_request' }}}}` (PR runs only), or mark the line "
                                f"`# {OK_MARK} <reason>`")
                break
    return problems


def _lint_slice(bounds: tuple[int, int]) -> list[str]:
    start, end = bounds
    files = _POOL_FILES
    calls = _POOL_CALLERS
    out: list[str] = []
    for i in range(start, end):
        f = files[i]
        out.extend(lint_file(f, calls.get(f.name, ())))
    return out


def lint_files(files: list[pathlib.Path], calls: dict[str, list[dict]]) -> list[str]:
    if not files:
        return []
    global _POOL_FILES, _POOL_CALLERS
    prev_files = _POOL_FILES
    prev_callers = _POOL_CALLERS
    _POOL_FILES = files
    _POOL_CALLERS = calls
    try:
        n_items = len(files)
        workers = _can_fork_pool(n_items, "_lint_slice", _lint_slice, min_items=24)
        if workers >= 2:
            chunk = max(4, (n_items + workers * 2 - 1) // (workers * 2))
            slices = [(i, min(i + chunk, n_items)) for i in range(0, n_items, chunk)]
            try:
                problems: list[str] = []
                with _managed_fork_pool(workers) as pool:
                    for part in pool.map(_lint_slice, slices):
                        problems.extend(part)
                return problems
            except (OSError, ValueError):
                pass
        return _lint_slice((0, n_items))
    finally:
        _POOL_FILES = prev_files
        _POOL_CALLERS = prev_callers


def _load_prism_cache():
    try:
        import lint_base_cancel_prism_cache  # noqa: E402
        return lint_base_cancel_prism_cache
    except Exception:
        return None


def main(argv):
    targets = [pathlib.Path(a) for a in argv] or [pathlib.Path(".github/workflows")]
    prism = _load_prism_cache()
    prism_sock = ""
    prism_digest = None
    prism_meta = None
    if prism is not None and not prism.is_cache_disabled():
        try:
            prism_sock = prism.resolve_prismd_socket()
            if prism_sock:
                this_file = pathlib.Path(__file__).resolve()
                prism_digest, prism_meta = prism.compute_ac_key(
                    targets=targets,
                    base_branches=BASE_BRANCHES,
                    script_path=this_file,
                    gh_expressions_path=this_file.with_name("gh_expressions.py"),
                )
                if prism_digest and prism_meta is not None:
                    cached = prism.ac_get_verdict(prism_sock, prism_digest, prism_meta)
                    if cached is not None:
                        print(
                            f"lint_base_cancel: {cached['file_count']} workflow(s), 0 cancel a running base build",
                            file=sys.stderr,
                        )
                        return 0
        except Exception:
            prism_sock = ""
            prism_digest = None
            prism_meta = None

    files = []
    for t in targets:
        files += sorted(list(t.glob("*.yml")) + list(t.glob("*.yaml"))) if t.is_dir() else [t]
    calls = callers_of(sorted({g for f in files for g in f.parent.glob("*.y*ml")}))
    problems = lint_files(files, calls)
    for p in problems:
        print(p)
    print(f"lint_base_cancel: {len(files)} workflow(s), {len(problems)} cancel a running base build", file=sys.stderr)
    if not problems and prism is not None and prism_sock and prism_digest and prism_meta is not None:
        with contextlib.suppress(Exception):
            prism.ac_put_verdict(prism_sock, prism_digest, prism_meta, len(files))
    return 1 if problems else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
