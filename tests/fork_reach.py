"""Which runs-on labels a fork's pull request (or another outsider event) can reach in .github/workflows (RFD 0272).

Each job's `if` and `runs-on` is evaluated under a fork pull_request context by a small three-valued GitHub
expression evaluator: a value it cannot know (vars, needs outputs, labels, run_attempt) is Unknown, and both
branches of a condition on an Unknown are followed, so every label any run could take is listed. A reusable
workflow (`uses: ./.github/workflows/X.yml`) is followed with its `with:` values. Labels are classified as
hosted (GitHub's images), sponsored (Blacksmith, Namespace: throwaway VMs) or owned (anything else: our hosts).
tests/test_ci_fork_reachable_owned_labels.py fails on an owned label a fork's code can reach.
"""
from __future__ import annotations

import functools
import json
import re
import sys
from pathlib import Path

import yaml

sys.path.insert(0, str(Path(__file__).resolve().parent))
import workflow_jobs  # noqa: E402


class Unknown:
    def __init__(self, src: str):
        self.src = src

    def __repr__(self):
        return f"<{self.src}>"

    def __hash__(self):
        return hash(self.src)

    def __eq__(self, other):
        return isinstance(other, Unknown) and other.src == self.src


TOKEN = re.compile(r"""\s*(?:(?P<num>-?\d+(?:\.\d+)?)|(?P<str>'(?:[^']|'')*')|(?P<op>==|!=|<=|>=|&&|\|\||[!<>()\[\],.*])|(?P<id>[A-Za-z_][A-Za-z0-9_-]*))""")


_YAML_LOADER = getattr(yaml, "CSafeLoader", yaml.SafeLoader)
_ORIG_SAFE_LOAD = yaml.safe_load


@functools.lru_cache(maxsize=4096)
def _tokenize_cached(s: str) -> tuple[tuple[str, str], ...]:
    out: list[tuple[str, str]] = []
    i = 0
    while i < len(s):
        if s[i:].strip() == "":
            break
        m = TOKEN.match(s, i)
        if not m or m.end() == i:
            raise ValueError(f"bad token at {s[i:i+30]!r}")
        i = m.end()
        for k in ("num", "str", "op", "id"):
            if m.group(k) is not None:
                v = m.group(k)
                if k == "str":
                    v = v[1:-1].replace("''", "'")
                out.append((k, v))
    return tuple(out)


def tokenize(s: str):
    return list(_tokenize_cached(s))


def truthy(v):
    if isinstance(v, Unknown):
        return None
    if isinstance(v, (list, dict)):
        return True
    return bool(v) and v != 0


def cap(vals):
    seen, out = set(), []
    for v in vals:
        key = json.dumps(v, sort_keys=True) if isinstance(v, (list, dict)) else (type(v).__name__, repr(v))
        if key not in seen:
            seen.add(key)
            out.append(v)
    return out[:64]


class Ctx:
    def __init__(self, resolve):
        self.resolve = resolve


class Parser:
    def __init__(self, toks, ctx):
        self.t, self.i, self.ctx = toks, 0, ctx

    def peek(self, v=None):
        if self.i >= len(self.t):
            return None
        tok = self.t[self.i]
        return tok if v is None or tok[1] == v and tok[0] == "op" else None

    def take(self, v=None):
        tok = self.t[self.i]
        if v is not None and tok[1] != v:
            raise ValueError(f"expected {v} got {tok}")
        self.i += 1
        return tok

    # returns list of possible values
    def expr(self):
        return self.or_()

    def or_(self):
        left = self.and_()
        while self.peek("||"):
            self.take()
            start = self.i
            right = self.and_()
            out = []
            for v in left:
                t = truthy(v)
                if t is True:
                    out.append(v)
                elif t is False:
                    out.extend(right)
                else:
                    out.append(v)
                    out.extend(right)
            left = cap(out)
        return left

    def and_(self):
        left = self.cmp()
        while self.peek("&&"):
            self.take()
            right = self.cmp()
            out = []
            for v in left:
                t = truthy(v)
                if t is False:
                    out.append(v)
                elif t is True:
                    out.extend(right)
                else:
                    out.append(False)
                    out.extend(right)
            left = cap(out)
        return left

    def cmp(self):
        left = self.unary()
        while self.peek() and self.peek()[0] == "op" and self.peek()[1] in ("==", "!=", "<", ">", "<=", ">="):
            op = self.take()[1]
            right = self.unary()
            out = []
            for a in left:
                for b in right:
                    if isinstance(a, Unknown) or isinstance(b, Unknown) or op not in ("==", "!="):
                        out.extend([True, False])
                        continue
                    aa = a.lower() if isinstance(a, str) else a
                    bb = b.lower() if isinstance(b, str) else b
                    if isinstance(aa, str) != isinstance(bb, str):
                        try:
                            aa, bb = float(aa if aa is not None else 0), float(bb if bb is not None else 0)
                        except (TypeError, ValueError):
                            out.append(op == "!=")
                            continue
                    out.append((aa == bb) if op == "==" else (aa != bb))
            left = cap(out)
        return left

    def unary(self):
        if self.peek("!"):
            self.take()
            vals = self.unary()
            out = []
            for v in vals:
                t = truthy(v)
                out.extend([True, False] if t is None else [not t])
            return cap(out)
        return self.postfix()

    def postfix(self):
        kind, v = self.take()
        if kind == "op" and v == "(":
            vals = self.expr()
            self.take(")")
            return self.access(vals)
        if kind == "str":
            return [v]
        if kind == "num":
            return [float(v)]
        if kind == "id":
            low = v.lower()
            if low in ("true", "false"):
                return [low == "true"]
            if low == "null":
                return [None]
            if self.peek("("):
                self.take("(")
                args = []
                if not self.peek(")"):
                    args.append(self.expr())
                    while self.peek(","):
                        self.take()
                        args.append(self.expr())
                self.take(")")
                return self.access(self.call(low, args))
            path = [v]
            dynamic = False
            while True:
                if self.peek("."):
                    self.take()
                    nxt = self.take()
                    path.append(nxt[1])
                elif self.peek("["):
                    self.take()
                    idx = self.expr()
                    self.take("]")
                    if len(idx) == 1 and isinstance(idx[0], str):
                        path.append(idx[0])
                    else:
                        dynamic = True
                        path.append("?")
                else:
                    break
            if dynamic or "*" in path:
                return [Unknown(".".join(path))]
            return self.ctx.resolve(path)
        raise ValueError(f"unexpected {kind} {v}")

    def access(self, vals):
        while self.peek(".") or self.peek("["):
            if self.take()[1] == ".":
                keys = [self.take()[1]]
            else:
                keys = self.expr()
                self.take("]")
            out = []
            for v in vals:
                for k in keys:
                    if isinstance(v, dict) and isinstance(k, str):
                        out.append(v.get(k))
                    elif isinstance(v, list) and isinstance(k, float) and 0 <= int(k) < len(v):
                        out.append(v[int(k)])
                    else:
                        out.append(Unknown(f"{getattr(v, 'src', 'value')}.{k}"))
            vals = cap(out)
        return vals

    def call(self, name, args):
        def combos(lists):
            if not lists:
                yield []
                return
            for v in lists[0]:
                for rest in combos(lists[1:]):
                    yield [v] + rest
        out = []
        for a in combos(args):
            if name in ("always", "success", "failure", "cancelled"):
                out.extend([True, False] if name != "always" else [True])
                continue
            if any(isinstance(x, Unknown) for x in a):
                if name in ("contains", "startswith", "endswith"):
                    out.extend([True, False])
                else:
                    out.append(Unknown(f"{name}()"))
                continue
            try:
                if name == "contains":
                    h, n = a
                    if isinstance(h, list):
                        out.append(any((x.lower() if isinstance(x, str) else x) == (n.lower() if isinstance(n, str) else n) for x in h))
                    else:
                        out.append(str(n).lower() in str(h).lower())
                elif name == "startswith":
                    out.append(str(a[0]).lower().startswith(str(a[1]).lower()))
                elif name == "endswith":
                    out.append(str(a[0]).lower().endswith(str(a[1]).lower()))
                elif name == "fromjson":
                    out.append(json.loads(a[0]))
                elif name == "tojson":
                    out.append(json.dumps(a[0]))
                elif name == "format":
                    fmt = a[0]
                    s = re.sub(r"\{(\d+)\}", lambda m: str(a[int(m.group(1)) + 1]), fmt.replace("{{", "\0").replace("}}", "\1"))
                    out.append(s.replace("\0", "{").replace("\1", "}"))
                elif name == "join":
                    out.append((a[1] if len(a) > 1 else ",").join(map(str, a[0])) if isinstance(a[0], list) else str(a[0]))
                else:
                    out.append(Unknown(f"{name}()"))
            except Exception:
                out.append(Unknown(f"{name}()!"))
        return cap(out)


def evaluate(expr: str, resolve):
    toks = _tokenize_cached(expr)
    p = Parser(toks, Ctx(resolve))
    vals = p.expr()
    if p.i != len(toks):
        raise ValueError(f"trailing tokens in {expr!r}")
    return vals


sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts" / "ci"))
import gh_expressions  # noqa: E402  (finds each ${{ }}: a regex cuts at a }} in a string)

EXPR = gh_expressions.EXPRESSION


@functools.lru_cache(maxsize=4096)
def _unwrap_expr(s: str) -> str | None:
    if "${{" not in s:
        return None
    m = EXPR.fullmatch(s)
    return m.group(1) if m else None


def eval_value(value, resolve):
    """A YAML scalar that may hold ${{ }}: possible values."""
    if not isinstance(value, str):
        return [value]
    s = value.strip()
    inner = _unwrap_expr(s)
    if inner is not None:
        return evaluate(inner, resolve)
    if "${{" in s:
        parts = EXPR.split(s)
        results = [""]
        for i, part in enumerate(parts):
            if i % 2 == 0:
                results = [r + part for r in results]
            else:
                vals = evaluate(part, resolve)
                if any(isinstance(v, Unknown) for v in vals):
                    return [Unknown("interp:" + s)]
                results = cap([r + str(v) for r in results for v in vals])
        return results
    return [s]


def eval_if(cond, resolve):
    if cond is None:
        return [True]
    if isinstance(cond, bool):
        return [cond]
    s = str(cond).strip()
    inner = _unwrap_expr(s)
    if inner is not None:
        s = inner
    elif "${{" in s:
        return [Unknown("if-interp")]
    vals = evaluate(s, resolve)
    return [truthy(v) for v in vals]


HOSTED = re.compile(r"^(ubuntu|macos|windows)-[a-z0-9.\-]+$|^ubuntu-latest$|^macos-latest$|^windows-latest$")
SPONSORED = re.compile(r"^(blacksmith-|nscloud-|namespace-profile-)")


def classify(label) -> str:
    if isinstance(label, Unknown):
        return "unknown"
    if isinstance(label, list):
        kinds = {classify(x) for x in label}
        for k in ("unknown", "owned", "sponsored", "hosted"):
            if k in kinds:
                return k
        return "owned"
    if isinstance(label, dict):
        return "owned"  # group: runner groups are org self-hosted
    if not isinstance(label, str) or not label:
        return "unknown"
    if HOSTED.match(label):
        return "hosted"
    if SPONSORED.match(label):
        return "sponsored"
    return "owned"


def triggers(doc) -> set[str]:
    on = doc.get("on", doc.get(True))
    if isinstance(on, str):
        return {on}
    if isinstance(on, list):
        return set(on)
    if isinstance(on, dict):
        return set(on)
    return set()


OUTSIDER = {"pull_request", "pull_request_target", "issue_comment", "workflow_run", "pull_request_review",
            "pull_request_review_comment", "issues", "discussion", "discussion_comment"}


def make_resolver(event: str, matrix: dict | None, inputs: dict | None,
                  action: str | None = None, skipped_needs: set[str] | None = None):
    fixed = {
        "github.event_name": event,
        "github.repository": "manaflow-ai/cmux",
        "github.repository_owner": "manaflow-ai",
        "github.event.repository.full_name": "manaflow-ai/cmux",
        "github.event.pull_request.head.repo.full_name": "outsider/cmux",
        "github.event.pull_request.head.repo.fork": True,
        "github.event.pull_request.head.repo.owner.login": "outsider",
        "github.event.pull_request.base.repo.full_name": "manaflow-ai/cmux",
        "github.event.pull_request.base.ref": "feat-cmux-next",
        "github.base_ref": "feat-cmux-next",
        "github.event.workflow_run.head_repository.full_name": "outsider/cmux",
        "github.event.workflow_run.head_repository.fork": True,
        "github.event.workflow_run.event": "pull_request",
        "github.event.workflow_run.repository.full_name": "manaflow-ai/cmux",
    }
    if event == "pull_request":
        fixed["github.ref"] = "refs/pull/1/merge"
        fixed["github.ref_name"] = "1/merge"
        fixed["github.ref_type"] = "branch"
        fixed["github.head_ref"] = "patch-1"
    else:
        fixed["github.ref"] = "refs/heads/feat-cmux-next"
        fixed["github.ref_name"] = "feat-cmux-next"
        fixed["github.head_ref"] = "patch-1" if event == "pull_request_target" else ""
    if event not in ("pull_request", "pull_request_target"):
        fixed.pop("github.event.pull_request.base.ref")
        fixed.pop("github.base_ref")
    if action is not None:
        fixed["github.event.action"] = action
    fixed_lower = {k.lower(): v for k, v in fixed.items()}

    def resolve(path):
        key = ".".join(path)
        lk = key.lower()
        if lk in fixed_lower:
            return [fixed_lower[lk]]
        if path[0] == "secrets":
            return [""] if event == "pull_request" else [Unknown(key)]
        if path[0] == "inputs" and inputs is None and event == "pull_request":
            # A direct pull_request run has no workflow_dispatch/workflow_call inputs.
            return [""]
        if len(path) >= 3 and path[0] == "needs" and path[1] in (skipped_needs or set()):
            if path[2:] == ["result"]:
                return ["skipped"]
            if path[2] == "outputs":
                return [""]
        if path[0] == "matrix" and matrix is not None:
            if len(path) == 2 and path[1] in matrix:
                return cap(matrix[path[1]])
            return [Unknown(key)]
        if key == "inputs.owned_head_repos":
            # The repositories whose pull requests count as ours: never an outsider's fork.
            return ['["manaflow-ai/cmux"]']
        if path[0] == "inputs" and inputs is not None and len(path) == 2:
            if path[1] in inputs:
                return inputs[path[1]]
        return [Unknown(key)]

    return resolve


def matrix_values(strategy) -> dict | None:
    if not isinstance(strategy, dict):
        return None
    mat = strategy.get("matrix")
    if not isinstance(mat, dict):
        return None if mat is None else {}
    vals: dict = {}
    for k, v in mat.items():
        if k in ("include", "exclude"):
            continue
        if isinstance(v, list):
            vals[k] = v
        else:
            vals[k] = [Unknown(f"matrix.{k}")]
    for inc in mat.get("include") or [] if isinstance(mat.get("include"), list) else []:
        if isinstance(inc, dict):
            for k, v in inc.items():
                vals.setdefault(k, []).append(v)
    return vals


def flatten_label_values(vals, resolve):
    out = []
    for v in vals:
        if isinstance(v, str) and "${{" in v:
            out.extend(eval_value(v, resolve))
        elif isinstance(v, list):
            inner = []
            for x in v:
                inner.extend(flatten_label_values([x], resolve))
            out.append(inner if len(inner) != 1 else inner[0])
        else:
            out.append(v)
    return out


def audit(root: Path):
    wf_dir = root / ".github" / "workflows"
    docs = {}
    for p in sorted(wf_dir.glob("*.y*ml")):
        try:
            raw = p.read_text()
            loaded = yaml.load(raw, Loader=_YAML_LOADER) if yaml.safe_load is _ORIG_SAFE_LOAD else yaml.safe_load(raw)
            docs[p.name] = loaded or {}
        except Exception as e:  # noqa: BLE001
            print(f"WARN {p.name}: {e}", file=sys.stderr)
    findings = []

    def walk(name, doc, event, inputs, via, action=None, depth=0):
        jobs = doc.get("jobs") or {}
        # A job whose `if` is false cannot produce an output. Resolve that fact to a fixed point because YAML order
        # need not be dependency order. An unknown or unreadable `if` remains reachable.
        skipped: set[str] = set()

        def dependencies(job):
            needs = job.get("needs") or []
            return {needs} if isinstance(needs, str) else set(needs) if isinstance(needs, list) else set()

        deps = {job_id: dependencies(job) for job_id, job in jobs.items() if isinstance(job, dict)}
        cached_if: dict[str, tuple[frozenset[str], list | None, Exception | None]] = {}

        while True:
            new = set()
            for job_id, job in jobs.items():
                if not isinstance(job, dict) or job_id in skipped:
                    continue
                rel_skipped = frozenset(skipped & deps[job_id])
                prev = cached_if.get(job_id)
                if prev is not None and prev[0] == rel_skipped:
                    continue
                resolve = make_resolver(event, None, inputs, action, rel_skipped)
                try:
                    ifv = eval_if(job.get("if"), resolve)
                    cached_if[job_id] = (rel_skipped, ifv, None)
                    if all(v is False for v in ifv):
                        new.add(job_id)
                except Exception as exc:  # noqa: BLE001
                    cached_if[job_id] = (rel_skipped, None, exc)
            if not new:
                break
            skipped.update(new)
        for job_id, job in jobs.items():
            if not isinstance(job, dict):
                continue
            rel_skipped = frozenset(skipped & deps[job_id])
            base_resolve = make_resolver(event, None, inputs, action, rel_skipped)
            prev = cached_if.get(job_id)
            if prev is not None and prev[0] == rel_skipped:
                if prev[2] is not None:
                    ifv = [None]
                    findings.append(dict(wf=name, job=job_id, event=event, via=via, kind="parse-error", detail=f"if: {prev[2]}"))
                else:
                    ifv = prev[1]
            else:
                try:
                    ifv = eval_if(job.get("if"), base_resolve)
                except Exception as e:  # noqa: BLE001
                    ifv = [None]
                    findings.append(dict(wf=name, job=job_id, event=event, via=via, kind="parse-error", detail=f"if: {e}"))
            if all(v is False for v in ifv):
                continue
            uses = job.get("uses")
            if isinstance(uses, str) and uses.startswith("./.github/workflows/") and depth < 4:
                callee = uses.split("/")[-1].split("@")[0]
                sub = docs.get(callee)
                if sub is not None:
                    with_vals = {}
                    for k, v in (job.get("with") or {}).items():
                        try:
                            with_vals[k] = eval_value(v, base_resolve)
                        except Exception:  # noqa: BLE001
                            with_vals[k] = [Unknown(f"inputs.{k}")]
                    on = sub.get("on", sub.get(True))
                    wc = on.get("workflow_call") if isinstance(on, dict) else None
                    for k, spec in ((wc or {}).get("inputs") or {}).items():
                        if k not in with_vals and isinstance(spec, dict) and "default" in spec:
                            try:
                                with_vals[k] = eval_value(spec["default"], base_resolve)
                            except Exception:  # noqa: BLE001
                                with_vals[k] = [Unknown(f"inputs.{k}")]
                    walk(callee, sub, event, with_vals, via + [f"{name}:{job_id}"], action, depth + 1)
                continue
            runs_on = workflow_jobs.runs_on_items(job)
            if not runs_on:
                continue
            mat = matrix_values(job.get("strategy"))
            resolve = make_resolver(event, mat if mat is not None else None, inputs, action,
                                    skipped & dependencies(job))
            try:
                vals = flatten_label_values(runs_on, resolve)
            except Exception as e:  # noqa: BLE001
                findings.append(dict(wf=name, job=job_id, event=event, via=via, kind="parse-error", detail=f"runs-on: {e}"))
                continue
            for v in cap(vals):
                findings.append(dict(wf=name, job=job_id, event=event, via=via, kind=classify(v),
                                     label=v.src if isinstance(v, Unknown) else v,
                                     if_unknown=any(x is None for x in ifv)))

    for name, doc in docs.items():
        trig = triggers(doc)
        for event in sorted(trig & OUTSIDER):
            on = doc.get("on", doc.get(True))
            event_config = on.get(event) if isinstance(on, dict) else None
            actions = event_config.get("types") if isinstance(event_config, dict) else None
            for action in actions if isinstance(actions, list) and actions else [None]:
                walk(name, doc, event, None, [], action)
    return findings, docs
