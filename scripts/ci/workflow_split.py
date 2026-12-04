#!/usr/bin/env python3
"""Keep the big workflows under GitHub's workflow file limit by moving their steps into composite actions.

GitHub refuses a workflow file over 512,000 bytes before any job starts (tests/test_ci_workflow_file_size.py).
cmux-next.yml and nightly.yml each reached ~480,000 bytes, and every addition was squeezed in by trimming. This
tool keeps every job and everything GitHub reads at the job level (its key, `name` (the check name), `needs`,
`if`, `runs-on`, `env`, `outputs`, `concurrency`, `strategy`, `timeout-minutes`) in the workflow file and moves
step bodies, verbatim, into local composite actions under `.github/actions/<workflow>/<job>-<n>/action.yml`.
A reusable workflow (`workflow_call`) is not used: GitHub names a called workflow's checks "<caller> / <callee>",
which would rename every check that rulesets, tools and people watch.

Each moved step leaves a stub step in the job with its own `name` (so the jobs API lists the same step names) and
the keys that must be read in the job, not in the action: `if`, `continue-on-error`, `timeout-minutes` (a
composite step has no timeout, and a status function there reads the composite's status, not the job's), and a
copy of its `id` (so `steps.<id>.outcome` and the outputs other steps read stay where they were; the action
declares those outputs). A step-level YAML anchor stays on the stub, so every `- *alias` of the step runs the same
action.

  - name: Build the thing
    id: build
    if: always() && steps.x.outcome == 'success'
    timeout-minutes: 30
    uses: ./.github/actions/cmux-next/fast-tier-4
    with:
      needs: ${{ toJSON(needs) }}

A step moves only when its composite runs it the same way it runs in the job:
- the workspace holds the workflow's own commit with `.github/` when the step starts, because GitHub reads a local
  action from the workspace: after a root checkout of github.sha (directly, or the mirror-checkout and its
  `actions/checkout` fallback, or a retry gated on the first checkout's outcome), and after no step that checks out
  another ref or a sparse tree without `.github`, or moves the tree (git checkout/reset/merge/..., rm -rf of the
  workspace) in its `run:` or in the repository scripts that run calls;
- its body reads no `job` or `github.action*` context, no status function, and no whole `secrets` or `steps`
  object; no step reads its outputs as one object; and a YAML anchor or alias in its body (other than a whole-step
  anchor) pins it.

Inside an action the contexts a composite lacks are passed in as JSON and read back with their types (`needs` ->
`fromJSON(inputs.needs)`, the same for `vars`, `inputs`, `matrix`, `strategy`, `steps`), and each secret as its
own input (`secrets.X` -> `inputs.secret_X`). A `run:` step with no `shell:` gets the shell it ran with in the job
(`bash -e {0}`, or the job's `defaults.run`), marked with SHELL_MARK so `inline` drops it again.

`inline` puts every moved step back: the result is the workflow as it was before the split, byte for byte, and
`split` refuses to write a split that does not round-trip. Tools and tests that read a workflow's steps read
`inline_text(path)` or `load_inlined(path)` instead of the file.

  workflow_split.py split [WORKFLOW...]   # (re)pack: inline, then move every movable step out again
  workflow_split.py inline WORKFLOW       # print the whole workflow
  workflow_split.py explain WORKFLOW      # why each step that stays in the workflow stays there
  workflow_split.py check                 # each split workflow is what `split` writes, and fits SPLIT_LIMIT
"""
from __future__ import annotations

import argparse
import re
import sys
from dataclasses import dataclass, field
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]

# Workflow -> the directory its steps move to. Both files sat a few hundred bytes under GitHub's limit.
SPLITS = {
    ".github/workflows/cmux-next.yml": ".github/actions/cmux-next",
    ".github/workflows/nightly.yml": ".github/actions/nightly",
}
# Each split workflow and each action stays under this many bytes.
SPLIT_LIMIT = 200_000
# A step smaller than this stays in the workflow: its stub would save little.
MIN_STEP_BYTES = 400

SHELL_MARK = "# workflow-split: the shell this step ran with in the job"
HOIST_MARK = "# workflow-split: in the workflow's step:"
HEADER_MARK = "# workflow-split:"
HOISTED = ("if", "continue-on-error", "timeout-minutes")
PASSED = ("needs", "vars", "inputs", "matrix", "strategy", "steps")
STATUS_FUNCTIONS = {"success", "failure", "always", "cancelled"}
CHECKOUT_USES = re.compile(r"^(actions/checkout@|\./\.github/actions/mirror-checkout$)")
SCRIPT_CALL = re.compile(r"(?:^|[\s;&|(\"'])((?:\.\./)*(?:\./)?scripts/[\w./-]+\.(?:sh|py|bash|mjs))\b")

_TOKEN = re.compile(r"\s*(?:(?P<string>'(?:[^']|'')*'|\"[^\"]*\")"
                    r"|(?P<number>-?(?:0[xX][0-9a-fA-F]+|(?:[0-9]+\.?[0-9]*|\.[0-9]+)(?:[eE][+-]?[0-9]+)?))"
                    r"|(?P<name>[A-Za-z_][A-Za-z0-9_-]*)|(?P<op>&&|\|\||==|!=|<=|>=|[.\[\](),!<>*])|(?P<bad>\S))")


class Refuse(Exception):
    """This step cannot run inside a composite action the way it runs in its job."""


def _yaml():
    import yaml  # noqa: PLC0415 - inline is plain text and needs no YAML library
    return yaml, getattr(yaml, "CSafeLoader", yaml.SafeLoader)


# ---------------------------------------------------------------------------------------------------------------
# Expressions


def expression_spans(text: str) -> list[tuple[int, int]]:
    """(start, end) of each `${{ ... }}` body in TEXT; `}}` inside a string literal stays in its expression."""
    spans, start = [], text.find("${{")
    while start != -1:
        i, quote = start + 3, ""
        while i < len(text):
            c = text[i]
            if quote and c == quote:
                quote = ""
            elif not quote and c in "'\"":
                quote = c
            elif not quote and text.startswith("}}", i):
                break
            i += 1
        if i >= len(text):
            raise Refuse(f"unterminated expression {text[start:start + 60]!r}")
        spans.append((start + 3, i))
        start = text.find("${{", i + 2)
    return spans


def tokens(expr: str) -> list[tuple[str, str, int, int]]:
    out, pos = [], 0
    while pos < len(expr):
        m = _TOKEN.match(expr, pos)
        if not m or m.end() == pos:
            break
        if m.group("bad"):
            raise Refuse(f"unreadable expression {expr.strip()[:80]!r}")
        kind = m.lastgroup
        value = m.group(kind)
        out.append((kind, value, m.end() - len(value), m.end()))
        pos = m.end()
    return out


@dataclass
class Reads:
    contexts: set[str] = field(default_factory=set)
    secrets: set[str] = field(default_factory=set)
    outputs: set[tuple[str, str]] = field(default_factory=set)
    whole_outputs: set[str] = field(default_factory=set)
    status: bool = False
    refuse: str = ""


def _prop(toks, i):
    """The `.name` (or `['name']`) after token I: (name, index of its last token) or None."""
    if i + 2 < len(toks) and toks[i + 1][1] == "." and toks[i + 2][0] == "name":
        return toks[i + 2][1], i + 2
    if i + 3 < len(toks) and toks[i + 1][1] == "[" and toks[i + 2][0] == "string" and toks[i + 3][1] == "]":
        return toks[i + 2][1][1:-1].replace("''", "'"), i + 3
    return None


def read_expression(expr: str, reads: Reads) -> list[tuple[int, int, str, str]]:
    """Note what EXPR reads; return (start, end, root, name) of each context read a composite cannot make."""
    toks = tokens(expr)
    roots = []
    for i, (kind, value, start, end) in enumerate(toks):
        if kind != "name":
            continue
        if i and toks[i - 1][1] == ".":
            continue
        if i + 1 < len(toks) and toks[i + 1][1] == "(":
            if value.lower() in STATUS_FUNCTIONS:
                reads.status = True
            continue
        low = value.lower()
        if low in PASSED + ("secrets", "job", "github") and value != low:
            reads.refuse = reads.refuse or f"context {value!r} not in lower case"
            continue
        prop = _prop(toks, i)
        if low == "job":
            reads.refuse = reads.refuse or "reads the job context"
        elif low == "github":
            if prop and prop[0].lower().startswith("action"):
                reads.refuse = reads.refuse or f"reads github.{prop[0]}"
        elif low == "secrets":
            if not prop or toks[i + 1][1] != ".":
                reads.refuse = reads.refuse or "reads secrets as a whole or by index"
            else:
                reads.secrets.add(prop[0])
                roots.append((start, toks[prop[1]][3], "secrets", prop[0]))
        elif low == "steps":
            if not prop:
                reads.refuse = reads.refuse or "reads the whole steps context"
                continue
            roots.append((start, end, "steps", prop[0]))
            sub = _prop(toks, prop[1])
            if sub and sub[0] == "outputs":
                out = _prop(toks, sub[1])
                if out:
                    reads.outputs.add((prop[0], out[0]))
                else:
                    reads.whole_outputs.add(prop[0])
        elif low in PASSED:
            reads.contexts.add(low)
            roots.append((start, end, low, ""))
    return roots


def read_text(text: str, reads: Reads) -> None:
    for s, e in expression_spans(text):
        read_expression(text[s:e], reads)


# ---------------------------------------------------------------------------------------------------------------
# The workflow's steps, with their text


def indent_of(line: str) -> int:
    return len(line) - len(line.lstrip(" "))


@dataclass
class Key:
    name: str
    start: int  # line offsets within the step's lines
    end: int


@dataclass
class Step:
    job: str
    index: int
    start: int
    end: int            # one past its last content line (trailing blank and comment lines excluded)
    dash: int
    data: dict
    lines: list[str]    # the workflow's lines[start:end]
    keys: list[Key] = field(default_factory=list)
    marks: list[tuple[int, str, bool]] = field(default_factory=list)  # (line offset, anchor or alias, is alias)
    alias: str = ""     # `- *alias`: the whole step is an alias
    anchor: str = ""    # `- &anchor`: the whole step is anchored
    why: str = ""
    ready: bool = False

    @property
    def name(self) -> str:
        d = self.data
        if d.get("name") is not None:
            return str(d["name"])
        if "uses" in d:
            return f"Run {d['uses']}"
        return "Run " + str(d.get("run", "")).strip().split("\n", 1)[0]

    def key(self, name: str) -> Key | None:
        return next((k for k in self.keys if k.name == name), None)

    def hoisted(self) -> list[tuple[int, int]]:
        """Line ranges of the keys the stub keeps."""
        return [(k.start, k.end) for k in self.keys if k.name in HOISTED and k.start > 0]

    def inner_marks(self) -> tuple[set[str], set[str]]:
        """Anchors and aliases in the part of the step that moves (not the whole-step anchor, not kept keys)."""
        kept = self.hoisted()
        anchors, aliases = set(), set()
        for off, name, is_alias in self.marks:
            if off == 0 and name in (self.anchor, self.alias):
                continue
            if any(a <= off < b for a, b in kept):
                continue
            (aliases if is_alias else anchors).add(name)
        return anchors, aliases


@dataclass
class Job:
    key: str
    data: dict
    steps: list[Step]
    reads: Reads


def step_keys(lines: list[str], dash: int) -> list[Key]:
    """The step's top-level keys and their line spans (a span ends at the next key or comment at key indent)."""
    keys: list[Key] = []
    ki = dash + 2

    def close(n: int) -> None:
        if keys and keys[-1].end == -1:
            keys[-1].end = n

    for n, line in enumerate(lines):
        if n == 0:
            m = re.match(r"^ *- +(?:&[\w-]+ +)?([\w-]+):(?:\s|$)", line)
        elif line.strip() and indent_of(line) <= ki:
            close(n)
            m = re.match(rf"^ {{{ki}}}([\w-]+):(?:\s|$)", line)
        else:
            continue
        if m:
            keys.append(Key(m.group(1), n, -1))
    close(len(lines))
    # a span keeps no trailing blank lines
    for k in keys:
        while k.end - 1 > k.start and not lines[k.end - 1].strip():
            k.end -= 1
    return keys


def parse(text: str) -> list[Job]:
    yaml, loader = _yaml()
    lines = text.split("\n")
    root = yaml.compose(text, Loader=loader)
    data = yaml.load(text, Loader=loader)
    jobs_node = next(v for k, v in root.value if k.value == "jobs")
    marks = []
    for e in yaml.parse(text, Loader=loader):
        anchor = getattr(e, "anchor", None)
        if anchor:
            marks.append((e.start_mark.line, anchor, type(e).__name__ == "AliasEvent"))
    jobs = []
    items = jobs_node.value
    for jn, (key_node, job_node) in enumerate(items):
        key = key_node.value
        job_data = data["jobs"][key]
        job_start = key_node.start_mark.line
        job_end = items[jn + 1][0].start_mark.line if jn + 1 < len(items) else len(lines)
        job_text = "\n".join(lines[job_start:job_end])
        reads = Reads()
        try:
            read_text(job_text, reads)
        except Refuse:
            pass
        # a bare `if:` reads with no ${{ }}: read step outputs by pattern too
        for m in re.finditer(r"steps\s*\.\s*([\w-]+)\s*\.\s*outputs\s*\.\s*([\w-]+)", job_text):
            reads.outputs.add((m.group(1), m.group(2)))
        for m in re.finditer(r"steps\s*\.\s*([\w-]+)\s*\.\s*outputs\b(?!\s*\.)", job_text):
            reads.whole_outputs.add(m.group(1))
        steps_node = None
        if job_node.tag.endswith(":map"):
            steps_node = next((v for k, v in job_node.value if k.value == "steps"), None)
        steps: list[Step] = []
        if steps_node is not None and steps_node.tag.endswith(":seq") and steps_node.value:
            s0 = steps_node.start_mark.line
            dash = indent_of(lines[s0])
            n = s0
            starts = []
            while n < job_end:
                line = lines[n]
                if line.strip() and not line.lstrip().startswith("#") and indent_of(line) < dash:
                    break
                if re.match(rf"^ {{{dash}}}- ", line):
                    starts.append(n)
                n += 1
            seq_end = n
            if len(starts) != len(job_data["steps"]):
                raise SystemExit(f"{key}: {len(starts)} step lines for {len(job_data['steps'])} steps")
            for i, s in enumerate(starts):
                end = starts[i + 1] if i + 1 < len(starts) else seq_end
                while end - 1 > s and (not lines[end - 1].strip() or (
                        lines[end - 1].lstrip().startswith("#") and indent_of(lines[end - 1]) <= dash + 2)):
                    end -= 1
                st = Step(key, i, s, end, dash, job_data["steps"][i], lines[s:end])
                if m := re.match(r"^ *- +\*([\w-]+)\s*(#.*)?$", lines[s]):
                    st.alias = m.group(1)
                if m := re.match(r"^ *- +&([\w-]+)(?:\s|$)", lines[s]):
                    st.anchor = m.group(1)
                st.keys = step_keys(st.lines, dash)
                st.marks = [(line - s, name, is_alias) for line, name, is_alias in marks if s <= line < end]
                steps.append(st)
        jobs.append(Job(key, job_data, steps, reads))
    return jobs


# ---------------------------------------------------------------------------------------------------------------
# Which steps move


GIT_CALL = re.compile(r"(?<![\w./-])git((?:[ \t]+(?:-c[ \t]+\S+|--[\w-]+(?:=\S+)?|-C[ \t]+\S+))*)[ \t]+([\w-]+)([^\n;|&)]*)")
PY_GIT_CALL = re.compile(r"[\"']git[\"']\s*,\s*((?:[\"'][^\"']*[\"']\s*,\s*)*?)[\"']"
                         r"(merge|pull|rebase|am|cherry-pick|apply|switch|sparse-checkout|read-tree|stash|checkout|reset|restore)[\"']")
# git commands that move a checked-out tree's tracked files to another commit or apply a change to them
MOVES = {"merge", "pull", "rebase", "am", "cherry-pick", "apply", "switch", "sparse-checkout", "read-tree", "stash"}
RM_WORKSPACE = re.compile(r"\brm\s+-[a-zA-Z]*[rR][a-zA-Z]*\s+(?:[^\n;|&]*\s)?(?:\"?\$\{?GITHUB_WORKSPACE\}?(?:/\*|/\.github[^\s\"]*)?\"?"
                          r"|(?:\./)?\.github(?:/actions)?/?|\.|\*)(?=[\s;|&)]|$)"
                          r"|\bfind\s+\"?\$\{?GITHUB_WORKSPACE\}?\"?\s[^\n]*-delete", re.MULTILINE)
WORKSPACE_DIR = re.compile(r"^(?:\"?\$\{?GITHUB_WORKSPACE\}?\"?|\.|\"\.\")$")


def _git_moves(text: str) -> str:
    """The first command in TEXT that may change the workspace's tracked files (or delete it), or ''."""
    for m in GIT_CALL.finditer(text):
        opts, sub, rest = m.group(1), m.group(2), m.group(3)
        c = re.search(r"-C[ \t]+(\S+)", opts)
        if c and not WORKSPACE_DIR.match(c.group(1)):
            continue  # another repository (a submodule, a scratch clone)
        if sub in MOVES or (sub == "worktree" and False):
            return m.group(0)
        if sub in ("checkout", "restore"):
            if " -- " in rest + " " or rest.rstrip().endswith(" --"):
                paths = (rest + " ").split(" -- ", 1)[1].split()
                if any(p.strip("\"'") in (".", "./", ".github", ".github/", ".github/actions") or
                       p.strip("\"'").startswith((".github/actions/", ":/", "*")) for p in paths):
                    return m.group(0)
                continue
            return m.group(0)
        if sub == "reset" and re.search(r"--hard|--merge|--keep", rest):
            target = [a for a in rest.split() if not a.startswith("-")]
            if target and target[0].strip("\"'") not in ("HEAD", "@"):
                return m.group(0)
    m = RM_WORKSPACE.search(text) or PY_GIT_CALL.search(text)
    return m.group(0) if m else ""


def _scripts(text: str) -> list[Path]:
    out = []
    for m in SCRIPT_CALL.finditer(text):
        p = ROOT / re.sub(r"^(?:\.\./)+|^\./", "", m.group(1))
        if p.is_file():
            out.append(p)
    return out


def _uncommented(text: str) -> str:
    return "\n".join(l for l in text.split("\n") if not l.lstrip().startswith("#"))


def tree_move(run: str) -> str:
    """What in RUN, or in a repository script it calls (two levels deep), may change the workspace's tracked files."""
    seen: set[Path] = set()
    frontier = [("run", _uncommented(run))]
    for _depth in range(3):
        nxt = []
        for where, text in frontier:
            hit = _git_moves(text)
            if hit:
                return f"{where}: {hit.strip()[:80]}"
            for p in _scripts(text):
                if p not in seen:
                    seen.add(p)
                    nxt.append((str(p.relative_to(ROOT)), _uncommented(p.read_text(errors="replace"))))
        frontier = nxt
    return ""


def checkout_kind(d: dict) -> str:
    """'root': a checkout of the workflow's commit into the workspace, .github included; 'other': another checkout
    into the workspace; '': no checkout into the workspace."""
    uses = str(d.get("uses", ""))
    if not CHECKOUT_USES.match(uses):
        return ""
    w = d.get("with") or {}
    path = str(w.get("path", ".") or ".").strip()
    if path not in (".", "./", "${{ github.workspace }}"):
        return ""
    ref = str(w.get("ref", "") or "").strip()
    if ref not in ("", "${{ github.sha }}"):
        return "other"
    sparse = str(w.get("sparse-checkout", "") or w.get("sparse", "") or "").strip()
    if sparse and not any(re.fullmatch(r"/?\.github(?:/actions)?/?", p.strip()) for p in sparse.split("\n")):
        return "other"
    return "root"


def mark_ready(job: Job) -> None:
    """Set each step's `ready`: the workspace holds the workflow's commit with .github when it starts."""
    state, checkout_ids = "", set()
    for st in job.steps:
        st.ready = state == "ready"
        d = st.data
        kind = checkout_kind(d)
        if kind == "root":
            cond = d.get("if")
            if cond in (None, True, "true"):
                state = "ready"
            elif any(re.search(rf"\bsteps\.{re.escape(i)}\b", str(cond)) for i in checkout_ids):
                state = "ready"  # the fallback or retry of a checkout before it
            else:
                state = "maybe"
            if d.get("id") is not None:
                checkout_ids.add(str(d["id"]))
        elif kind == "other":
            state = "lost"
        elif "run" in d and tree_move(str(d["run"])):
            state = "lost"


def inner_lines(st: Step) -> list[str]:
    """The step's lines as they go into the action: each key the stub keeps a placeholder."""
    lines = list(st.lines)
    ki = " " * (st.dash + 2)
    for a, b in sorted(st.hoisted(), reverse=True):
        lines[a:b] = [f"{ki}{HOIST_MARK} {st.lines[a].strip().split(':', 1)[0]}"]
    return lines


def analyse(job: Job) -> None:
    for st in job.steps:
        d = st.data
        sid = str(d["id"]) if d.get("id") is not None else ""
        first = st.lines[0] if st.lines else ""
        name = st.key("name")
        why = ""
        if st.alias:
            why = "an alias: it runs what its anchored step runs"
        elif not st.ready:
            why = "the workspace may not hold this commit's .github when it starts"
        elif checkout_kind(d) or str(d.get("uses", "")).startswith("./.github/actions/mirror-checkout"):
            why = "a checkout"
        elif re.match(r"^ *- +(?:&[\w-]+ +)?(?:if|continue-on-error|timeout-minutes)\s*:", first):
            why = "its first key is one the stub keeps"
        elif st.anchor and not (name and (name.start == 0 or (name.start == 1 and re.match(r"^ *- +&[\w-]+\s*$", first)))
                                and name.end - name.start == 1):
            why = "an anchored step without a one-line name first"
        elif sum(len(l) + 1 for l in st.lines) < MIN_STEP_BYTES:
            why = "small"
        else:
            inner = inner_lines(st)
            reads = Reads()
            try:
                read_text("\n".join(inner), reads)
            except Refuse as exc:
                reads.refuse = str(exc)
            if reads.refuse:
                why = reads.refuse
            elif reads.status:
                why = "a status function in its body"
            elif sid and sid in job.reads.whole_outputs:
                why = "its outputs are read as one object"
            elif sid and d.get("continue-on-error") not in (None, False) and any(i == sid for i, _ in job.reads.outputs):
                why = "continue-on-error with outputs read elsewhere"
            elif any(re.search(r":\s*(?:&[\w-]+\s+)?[|>][-+]?[1-9]|:\s*(?:&[\w-]+\s+)?[|>][1-9]", l) for l in inner):
                why = "explicit block indentation"
            elif any(l.strip() and indent_of(l) < st.dash - 4 for l in inner):
                why = "a line left of its step"
            elif "run" in d and (st.key("run") is None or st.key("run").start == 0) and "shell" not in d:
                why = "no place for its shell"
        st.why = why


def link_anchors(jobs: list[Job]) -> None:
    """Whole-step anchors stay on the stub, so each `- *alias` site must be ready too. Any other anchor or alias in
    a step's moving part pins it in the workflow."""
    sites: dict[str, list[Step]] = {}
    for job in jobs:
        for st in job.steps:
            if st.alias:
                sites.setdefault(st.alias, []).append(st)
    for job in jobs:
        for st in job.steps:
            if st.why:
                continue
            anchors, aliases = st.inner_marks()
            if anchors or aliases:
                st.why = "holds a YAML anchor or alias of its own: " + ", ".join(sorted(anchors | aliases))
            elif st.anchor:
                late = [s.job for s in sites.get(st.anchor, []) if not s.ready]
                if late:
                    st.why = f"an alias of it runs in {late[0]} where the workspace may not hold .github"


# ---------------------------------------------------------------------------------------------------------------
# Split


def rewrite(text: str) -> tuple[str, Reads]:
    """TEXT with each context read a composite cannot make turned into the input that carries it."""
    reads = Reads()
    edits = []
    for s, e in expression_spans(text):
        for a, b, root, name in read_expression(text[s:e], reads):
            if root == "secrets":
                edits.append((s + a, s + b, f"inputs.secret_{name}"))
            else:
                reads.contexts.add(root)
                edits.append((s + a, s + b, f"fromJSON(inputs.{root})"))
    for a, b, new in sorted(edits, reverse=True):
        text = text[:a] + new + text[b:]
    return text, reads


def shift(lines: list[str], delta: int) -> list[str]:
    if delta > 0:
        return [l[min(delta, indent_of(l)):] for l in lines]
    if delta < 0:
        return [(" " * -delta + l) if l.strip() else l for l in lines]
    return list(lines)


def add_shell(body: list[str], st: Step, defaults: dict) -> list[str]:
    """Give a run step the shell (and working directory) it ran with in the job, before its `run:` key."""
    d = st.data
    if "run" not in d:
        return body
    add = []
    if "shell" not in d:
        add.append(f"shell: {defaults.get('shell') or 'bash -e {0}'} {SHELL_MARK}")
    if "working-directory" not in d and defaults.get("working-directory"):
        add.append(f"working-directory: {defaults['working-directory']} {SHELL_MARK}")
    if not add:
        return body
    at = next((i for i, l in enumerate(body) if i and re.match(r"^ {6}run:(?:\s|$)", l)), None)
    if at is None:
        raise Refuse("no place for its shell")
    return body[:at] + ["      " + a for a in add] + body[at:]


def quote(name: str) -> str:
    return '"' + name.replace("\\", "\\\\").replace('"', '\\"') + '"'


def stub(st: Step, action: str, inputs: list[tuple[str, str]]) -> list[str]:
    """The step left in the job: its name (and whole-step anchor), id, kept keys and the action."""
    ki = " " * (st.dash + 2)
    name = st.key("name")
    out: list[str] = []
    if name and name.start == 0 and name.end == 1:
        out.append(st.lines[0])
    elif name and name.start == 1 and name.end == 2 and st.anchor:
        out += st.lines[0:2]
    else:
        out.append(" " * st.dash + "- name: " + quote(st.name))
    if st.data.get("id") is not None:
        out.append(f"{ki}id: {st.data['id']}")
    for a, b in st.hoisted():
        out += st.lines[a:b]
    out.append(f"{ki}uses: ./{action}")
    if inputs:
        out.append(f"{ki}with:")
        out += [f"{ki}  {k}: {v}" for k, v in inputs]
    return out


def outputs_read(jobs: list[Job], st: Step) -> list[str]:
    """The outputs of ST's id that its job (and every job that aliases it) reads."""
    sid = str(st.data["id"]) if st.data.get("id") is not None else ""
    if not sid:
        return []
    readers = [j for j in jobs if j.key == st.job or (st.anchor and any(s.alias == st.anchor for s in j.steps))]
    return sorted({o for j in readers for i, o in j.reads.outputs if i == sid})


def split(workflow: str, root: Path = ROOT, write: bool = True) -> dict[str, str]:
    """Inline WORKFLOW, then move every movable step out. Returns {path: text} for the workflow and its actions."""
    action_dir = SPLITS[workflow]
    text = inline_text(root / workflow, root)
    if HEADER_MARK in text:
        raise SystemExit(f"{workflow}: still holds {HEADER_MARK!r} after inline")
    jobs = plan(text)
    lines = text.split("\n")
    files: dict[str, str] = {}
    edits: list[tuple[int, int, list[str]]] = []
    wf = Path(workflow).stem
    for job in jobs:
        defaults = {**((job.data.get("defaults") or {}).get("run") or {})}
        n = 0
        for st in job.steps:
            if st.why:
                continue
            try:
                new, reads = rewrite("\n".join(inner_lines(st)))
                body = add_shell(shift(new.split("\n"), st.dash - 4), st, defaults)
            except Refuse as exc:
                st.why = str(exc)
                continue
            n += 1
            action = f"{action_dir}/{job.key}-{n}"
            inputs = [(c, f"${{{{ toJSON({c}) }}}}") for c in PASSED if c in reads.contexts]
            inputs += [(f"secret_{s}", f"${{{{ secrets.{s} }}}}") for s in sorted(reads.secrets)]
            outputs = outputs_read(jobs, st)
            head = [
                f"{HEADER_MARK} step {st.index + 1} of job `{job.key}` in {workflow}, moved here by",
                "# scripts/ci/workflow_split.py to keep that file under GitHub's workflow file size limit. It runs as it ran",
                "# in the job; its name, id, if, continue-on-error and timeout-minutes stay on the job's step. Edit it here;",
                f"# read the whole job with `python3 scripts/ci/workflow_split.py inline {workflow}`.",
                f"name: {quote(wf + ' / ' + job.key + ': ' + st.name)}",
                f"description: {quote('Step ' + str(st.index + 1) + ' of job ' + job.key + ' in ' + workflow + '.')}",
            ]
            if inputs:
                head.append("inputs:")
                for k, _ in inputs:
                    what = f"secrets.{k[7:]}" if k.startswith("secret_") else f"the job's {k} context as JSON"
                    head += [f"  {k}:", f"    description: {what}", "    required: false"]
            if outputs:
                head.append("outputs:")
                for o in outputs:
                    head += [f"  {o}:", f"    description: steps.{st.data['id']}.outputs.{o}",
                             f"    value: ${{{{ steps.{st.data['id']}.outputs.{o} }}}}"]
            head += ["runs:", "  using: composite", "  steps:"]
            files[f"{action}/action.yml"] = "\n".join(head + body) + "\n"
            edits.append((st.start, st.end, stub(st, action, inputs)))
    for a, b, new in sorted(edits, reverse=True):
        lines[a:b] = new
    files[workflow] = "\n".join(lines)
    back = _inline(files[workflow], files.get)
    if back != text:
        import difflib  # noqa: PLC0415
        diff = "".join(list(difflib.unified_diff(text.splitlines(True), back.splitlines(True), n=2))[:120])
        raise SystemExit(f"{workflow}: split does not round-trip:\n{diff}")
    if write:
        d = root / action_dir
        for old in sorted(d.glob("*/action.yml")) if d.is_dir() else []:
            if str(old.relative_to(root)) not in files:
                old.unlink()
                old.parent.rmdir()
        for path, body in files.items():
            p = root / path
            p.parent.mkdir(parents=True, exist_ok=True)
            p.write_text(body)
    return files


def plan(text: str) -> list[Job]:
    jobs = parse(text)
    for job in jobs:
        mark_ready(job)
        analyse(job)
    link_anchors(jobs)
    return jobs


# ---------------------------------------------------------------------------------------------------------------
# Inline: what tools and tests read

_STUB_USES = re.compile(r"^( +)uses: \./(\.github/actions/([\w.-]+)/[\w.-]+)\s*$")


def _inline(text: str, read) -> str:
    dirs = {Path(d).name for d in SPLITS.values()}
    lines = text.split("\n")
    out: list[str] = []
    n = 0
    while n < len(lines):
        line = lines[n]
        m = _STUB_USES.match(line)
        body = read(f"{m.group(2)}/action.yml") if m and m.group(3) in dirs else None
        if body is None or HEADER_MARK not in body.split("\n", 1)[0]:
            out.append(line)
            n += 1
            continue
        ki = len(m.group(1))
        dash = ki - 2
        s = len(out) - 1
        while s >= 0 and not re.match(rf"^ {{{dash}}}- ", out[s]):
            s -= 1
        stub_lines = out[s:]
        del out[s:]
        n += 1
        while n < len(lines) and lines[n].strip() and indent_of(lines[n]) > ki:
            n += 1  # its with: block
        spans: dict[str, list[str]] = {}
        cur = None
        for sl in stub_lines[1:]:
            km = re.match(rf"^ {{{ki}}}([\w-]+):", sl)
            if km:
                cur = km.group(1) if km.group(1) in HOISTED else None
                if cur:
                    spans[cur] = [sl]
            elif cur:
                spans[cur].append(sl)
        steps = body.split("\n  steps:\n", 1)[1].rstrip("\n").split("\n")
        steps = shift([l for l in steps if not l.endswith(" " + SHELL_MARK)], 4 - dash)
        restored = []
        for sl in steps:
            hm = re.match(rf"^ {{{ki}}}{re.escape(HOIST_MARK)} ([\w-]+)$", sl)
            restored += spans[hm.group(1)] if hm else [sl]
        seg = "\n".join(restored)
        for c in PASSED:
            seg = seg.replace(f"fromJSON(inputs.{c})", c)
        seg = re.sub(r"\binputs\.secret_([A-Za-z0-9_-]+)", r"secrets.\1", seg)
        out += seg.split("\n")
    return "\n".join(out)


def inline_text(path: str | Path, root: Path = ROOT) -> str:
    """The workflow at PATH with every step moved into a composite action put back where it was."""
    path = Path(path)
    if not path.is_absolute():
        path = root / path
    text = path.read_text()

    def read(rel: str) -> str | None:
        p = root / rel
        return p.read_text() if p.is_file() else None

    return _inline(text, read)


def load_inlined(path: str | Path, root: Path = ROOT):
    yaml, loader = _yaml()
    return yaml.load(inline_text(path, root), Loader=loader)


def action_files(workflow: str, root: Path = ROOT) -> list[Path]:
    d = root / SPLITS[workflow]
    return sorted(d.glob("*/action.yml")) if d.is_dir() else []


def check(root: Path = ROOT) -> list[str]:
    problems = []
    for workflow in SPLITS:
        packed = split(workflow, root, write=False)
        on_disk = {str(p.relative_to(root)) for p in action_files(workflow, root)}
        for extra in sorted(on_disk - set(packed)):
            problems.append(f"{extra}: no step of {workflow} uses it")
        for path, body in packed.items():
            p = root / path
            if not p.is_file() or p.read_text() != body:
                problems.append(f"{path}: not what `python3 scripts/ci/workflow_split.py split {workflow}` writes")
            elif len(body.encode()) > SPLIT_LIMIT:
                problems.append(f"{path}: {len(body.encode()):,} bytes, over {SPLIT_LIMIT:,}")
    return problems


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    sub = ap.add_subparsers(dest="cmd", required=True)
    s = sub.add_parser("split")
    s.add_argument("workflows", nargs="*", default=list(SPLITS))
    for name in ("inline", "explain"):
        sub.add_parser(name).add_argument("workflow")
    sub.add_parser("check")
    args = ap.parse_args(argv)
    if args.cmd == "split":
        for wf in args.workflows:
            files = split(wf)
            print(f"{wf}: {len(files[wf].encode()):,} bytes, {len(files) - 1} actions")
        return 0
    if args.cmd == "inline":
        sys.stdout.write(inline_text(args.workflow))
        return 0
    if args.cmd == "explain":
        for job in plan(inline_text(args.workflow)):
            for st in job.steps:
                if st.why:
                    print(f"{sum(len(l) + 1 for l in st.lines):6d} {job.key}[{st.index}] {st.name[:50]!r}: {st.why}")
        return 0
    problems = check()
    print("\n".join(problems) or "ok")
    return 1 if problems else 0


if __name__ == "__main__":
    sys.exit(main())
