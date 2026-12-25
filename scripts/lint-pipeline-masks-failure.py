#!/usr/bin/env python3
"""pipeline-masks-failure: a shell pipeline or `|| true` that turns a failure into a green.

Leo, 2026-12-04: "fix every single class of problem". Leo, 2026-12-15: "accelerate our
checks to fail fast and loud".

cmux#84498: the hourly ui-proof stale sweep crashed for a week; its step ran
`python3 ... | tee -a "$GITHUB_STEP_SUMMARY"` under GitHub's default `bash -e {0}`, which
has no pipefail, so the step exited with tee's 0.

What it flags (handbook: cmuxterm-hq docs/handbook/pipeline-hides-failure.md):

  pipe       A pipeline (`a | b`) where a's failure is lost: a workflow `run:` step whose
             effective shell has no pipefail (no `shell:` on the step, the job's or the
             workflow's `defaults.run.shell`, so GitHub runs `bash -e {0}`) and no
             `set -o pipefail` before the line; or a bash/sh script with no
             `set -o pipefail` before the line. `shell: bash` is
             `bash --noprofile --norc -eo pipefail {0}`, so it counts as protected.
  or-true    `cmd || true` / `cmd || :` where cmd is real work, not cleanup or a probe
             (rm, kill, umount, mkdir, command -v, ...).

Not flagged: a pipe whose left side cannot fail (echo, printf, a here-string `cat <<`),
a line that reads PIPESTATUS, and any line carrying `# ok-to-fail: <reason>` (on the line
or the line above). Quoted text, comments and here-document bodies are skipped.

Ratchet: `--base REV` compares each changed file's findings with the same file at REV and
fails only on findings whose line text is new. The existing backlog never fails a change.

Usage:
  check-pipeline-masks-failure.py --base REV           # PR gate: new findings only
  check-pipeline-masks-failure.py --all [PATH...]      # report every finding (exit 0)
  check-pipeline-masks-failure.py --strict PATH...     # every finding fails
"""

from __future__ import annotations

import argparse
import collections
import hashlib
import os
import re
import subprocess
import sys
from dataclasses import dataclass

LINT = "pipeline-masks-failure"
ANNOTATION = re.compile(r"#\s*ok-to-fail\s*:\s*\S")
PIPEFAIL_SET = re.compile(r"\bset\s+(?:[-+][A-Za-z]+\s+)*-[A-Za-z]*o\s*pipefail\b|\bshopt\s+-s?o\s+pipefail\b")
PIPEFAIL_UNSET = re.compile(r"\bset\s+\+o\s+pipefail\b")
# Left sides of a pipe that cannot fail in a way anyone needs to see.
SAFE_PRODUCERS = {"echo", "printf", "yes", "true", ":", "seq", "date", "pwd", "env", "printenv", "basename", "dirname"}
# `x || true` is judged real work when x builds, tests, publishes, judges or writes: a test runner, a build
# tool, a script of the repo's own, or a write to GitHub, git or a bucket. Cleanup and probes (rm, kill,
# simctl shutdown, gh api GETs, cp of a log) are not flagged; an unknown command is not flagged either.
REAL_WORK = {
    "python", "python3", "node", "bun", "npm", "npx", "pnpm", "yarn", "deno", "cargo", "rustc", "swift", "swiftc",
    "xcodebuild", "make", "cmake", "ninja", "go", "zig", "pytest", "bash", "sh", "zsh", "uv", "pip", "pip3",
    "codesign", "notarytool", "stapler", "productsign", "pkgbuild", "xcodegen", "tuist", "wrangler", "terraform",
    "ansible-playbook", "docker-compose", "nextest", "cargo-nextest", "ruby", "perl", "java", "gradle", "mvn",
}
REAL_SUBCOMMANDS = {
    # git's writes and network calls (one string, split: a test elsewhere reads a git-and-push literal pair as a push).
    "git": set("push commit merge rebase cherry-pick am apply tag".split()),
    "gh": {"pr", "release", "workflow", "issue"},
    "aws": {"s3", "s3api"},
    "docker": {"build", "push", "buildx"},
    "xcrun": {"notarytool", "stapler", "xcodebuild", "swift"},
    "rclone": {"copy", "sync", "copyto", "moveto"},
}


def real_work(seg: str, first: str) -> bool:
    if first in REAL_WORK:
        return True
    if first in REAL_SUBCOMMANDS:
        sub = _subcommand(seg, first)
        if first == "gh" and sub == "api":
            return bool(re.search(r"\s(-X|--method)\s*(POST|PUT|PATCH|DELETE)|\s-[fF]\s|--field|--input", seg))
        if first == "gh" and sub == "pr" and re.search(r"\bgh\s+pr\s+(view|list|checks|diff|status)\b", seg):
            return False
        if first == "gh" and sub == "release" and re.search(r"\bgh\s+release\s+(view|list|download)\b", seg):
            return False
        return sub in REAL_SUBCOMMANDS[first]
    # the repo's own scripts: ./x.sh, scripts/x, tools/x
    return bool(re.match(r"^(\./|\$\{?GITHUB_WORKSPACE\}?/|\.\./)?(scripts|tools|ci|bin)/\S+", first)) or first.startswith("./")


# A pipe's left side whose failure someone needs to see: real work (above), a network or remote call, a git
# command that talks to a remote or writes, or a compound command (`{ ...; } | tee`, `done | sort`), whose body
# usually is real work. Local reads and filters (sed, awk, grep, ps, df, git config, git log) are not: their
# failure leaves an empty value the next line already handles.
NETWORK = {"curl", "wget", "ssh", "scp", "rsync", "aws", "gsutil", "gcloud", "kubectl", "nc", "tar", "unzip", "gunzip",
           "zstd", "xz", "gzip", "base64", "openssl", "hdiutil", "xcrun", "security", "gpg"}
GIT_NETWORK_OR_WRITE = {"ls-remote", "fetch", "push", "pull", "clone", "archive", "commit", "merge", "rebase", "am",
                        "apply", "cherry-pick", "bundle", "submodule", "lfs", "gc", "repack", "fast-import", "worktree"}
COMPOUND_CLOSERS = {"}", "done", "esac", "fi", ")"}


def masking_producer(seg: str, first: str) -> bool:
    if real_work(seg, first) or first in NETWORK or first in COMPOUND_CLOSERS:
        return True
    if first == "gh":
        return True  # every gh call can fail on auth, quota or the network
    if first == "git":
        return _subcommand(seg, first) in GIT_NETWORK_OR_WRITE
    return False


PREFIX_WORDS = {"sudo", "env", "command", "builtin", "exec", "time", "nice", "nohup", "timeout", "gtimeout", "then",
                "do", "else", "!", "{", "(", "if", "while", "until", "elif"}


@dataclass(frozen=True)
class Finding:
    path: str
    line: int
    kind: str
    text: str

    def render(self) -> str:
        what = {
            "pipe": "pipeline without pipefail: its left side's failure is lost",
            "or-true": "`|| true` on real work hides its failure",
        }[self.kind]
        return f"{self.path}:{self.line}: {LINT}[{self.kind}]: {what}: {self.text.strip()[:160]}"


# ---------------------------------------------------------------- shell scanning

def blank_shell(text: str) -> list[str]:
    """Return the script's lines with quoted text, comments and heredoc bodies blanked.

    Newlines are kept, so line numbers stay true. Single-quoted text becomes `''`,
    double-quoted text `""` (its `$( ... )` is blanked too: a pipe inside one is rare and
    usually a filter on a value). Heredoc bodies become empty lines.
    """
    out: list[str] = []
    lines = text.split("\n")
    i = 0
    quote: str | None = None
    pending_heredocs: list[tuple[str, bool]] = []
    while i < len(lines):
        line = lines[i]
        buf = []
        j = 0
        n = len(line)
        while j < n:
            c = line[j]
            if quote:
                if quote == "'" and c == "'":
                    quote = None
                    buf.append("'")
                elif quote == '"' and c == "\\" and j + 1 < n:
                    j += 1
                elif quote == '"' and c == '"':
                    quote = None
                    buf.append('"')
                j += 1
                continue
            if c == "\\" and j + 1 < n:
                buf.append("__")
                j += 2
                continue
            if c in "'\"":
                quote = c
                buf.append(c)
                j += 1
                continue
            if c == "#" and (j == 0 or line[j - 1] in " \t;|&("):
                break
            if c == "<" and line.startswith("<<", j) and not line.startswith("<<<", j):
                m = re.match(r"<<(-?)\s*(['\"]?)([A-Za-z_][A-Za-z0-9_]*)\2", line[j:])
                if m:
                    pending_heredocs.append((m.group(3), m.group(1) == "-"))
                    buf.append("<<HEREDOC")
                    j += len(m.group(0))
                    continue
            buf.append(c)
            j += 1
        out.append("".join(buf))
        i += 1
        if pending_heredocs and quote is None:
            for tag, strip_tabs in pending_heredocs:
                while i < len(lines):
                    body = lines[i]
                    i += 1
                    out.append("")
                    if (body.lstrip("\t") if strip_tabs else body) == tag or body.strip() == tag:
                        break
            pending_heredocs = []
    return out


SEPARATORS = re.compile(r"\|\||&&|;|\$\(|`|(?<![$\w])\((?!\()|(?:^|\s)\{\s|\bthen\b|\bdo\b|\belse\b|\|")


def _segments_before(code: str, idx: int) -> str:
    """The simple command that ends at idx (the pipe's left side)."""
    left = code[:idx]
    last = None
    for m in SEPARATORS.finditer(left):
        last = m
    seg = left[last.end():] if last else left
    return seg.strip()


def _first_word(seg: str) -> str:
    words = seg.split()
    k = 0
    while k < len(words):
        w = words[k]
        prev = words[k - 1] if k else ""
        if (w in PREFIX_WORDS or re.match(r"^[A-Za-z_][A-Za-z0-9_]*=", w) or re.match(r"^[0-9]*[<>]", w)
                or (prev in {"timeout", "gtimeout"} and re.match(r"^-?[0-9]", w))
                or (prev in {"sudo", "env", "nice", "timeout", "gtimeout"} and w.startswith("-"))):
            k += 1
            continue
        break
    return words[k] if k < len(words) else ""


def _subcommand(seg: str, first: str) -> str:
    parts = seg.split()
    if first not in parts:
        return ""
    rest = parts[parts.index(first) + 1:]
    k = 0
    while k < len(rest):
        if rest[k] in {"-C", "-c", "--git-dir", "--work-tree", "-R", "--repo"}:
            k += 2
            continue
        if rest[k].startswith("-"):
            k += 1
            continue
        return rest[k]
    return ""


def _pipe_positions(code: str) -> list[int]:
    pos = []
    depth_brackets = 0
    i = 0
    while i < len(code):
        if code.startswith("[[", i):
            depth_brackets += 1
            i += 2
            continue
        if code.startswith("]]", i) and depth_brackets:
            depth_brackets -= 1
            i += 2
            continue
        c = code[i]
        if c == "|":
            if code.startswith("||", i):
                i += 2
                continue
            if i > 0 and code[i - 1] == ">":  # >| clobber
                i += 1
                continue
            if not depth_brackets:
                pos.append(i)
        i += 1
    return pos


CASE_ARM = re.compile(r"(^|\bin\b|;;&?|;&)(\s*\(?)([^;()]*\|[^;()]*)\)")
CONTINUES = re.compile(r"(\\|\|\||&&|\|)\s*$")
STARTS_CONTINUED = re.compile(r"^\s*(\|\||&&|\|)")
FILTERS = {"cat", "grep", "egrep", "fgrep", "head", "tail", "jq", "sed", "awk", "sort", "uniq", "tr", "cut", "base64", "wc", "xargs",
           "tee", "column", "fold", "paste", "nl", "rev"}


def logical_lines(code_lines: list[str]) -> list[tuple[int, int]]:
    """(first, last) physical line indexes of each logical line: `\\`, a trailing `|`/`&&`/`||`
    or a leading one joins lines."""
    out = []
    k = 0
    n = len(code_lines)
    while k < n:
        first = k
        while k + 1 < n and (CONTINUES.search(code_lines[k]) or STARTS_CONTINUED.match(code_lines[k + 1])):
            k += 1
        out.append((first, k))
        k += 1
    return out


def scan_shell(text: str, path: str, *, pipefail_from_start: bool, first_line: int = 1) -> list[Finding]:
    raw = text.split("\n")
    code_lines = blank_shell(text)
    findings: list[Finding] = []
    pipefail = pipefail_from_start
    in_case = 0
    for first, last in logical_lines(code_lines):
        code = " ".join(c.rstrip().rstrip("\\") for c in code_lines[first:last + 1])
        original = " ".join(r.strip().rstrip("\\").strip() for r in raw[first:last + 1])
        lineno = first_line + first
        line_pipefail = False
        if PIPEFAIL_UNSET.search(code):
            pipefail = False
        if re.search(r"\(\s*set\s+-[a-z]*o\s*pipefail", code):
            line_pipefail = True  # `( set -o pipefail; a | b )`: this subshell only
        elif PIPEFAIL_SET.search(code):
            pipefail = True
        if re.search(r"\bcase\b.*\bin\b", code):
            in_case += 1
        if in_case:
            code = CASE_ARM.sub(lambda m: m.group(1) + m.group(2) + m.group(3).replace("|", " ") + ")", code)
        if re.search(r"(^|[;\s])esac\b", code):
            in_case = max(0, in_case - 1)
        notes = raw[first:last + 1] + ([raw[first - 1]] if first > 0 else [])
        if any(ANNOTATION.search(r) for r in notes):
            continue
        if "PIPESTATUS" in " ".join(raw[first:last + 2]):
            continue
        if not (pipefail or line_pipefail):
            for p in _pipe_positions(code):
                left = _segments_before(code, p)
                word = _first_word(left)
                if not word or word in SAFE_PRODUCERS or "<<HEREDOC" in left or left.startswith("<<<"):
                    continue
                if not masking_producer(left, word):
                    continue
                findings.append(Finding(path, lineno, "pipe", original))
                break
        for m in re.finditer(r"\|\|\s*(true|:)(?=\s*($|[;)}&|]|\bfi\b|\bdone\b))", code):
            left = code[:m.start()]
            last_sep = None
            for sm in re.finditer(r"&&|;|\$\(|`|(?<![$\w])\((?!\()|(?:^|\s)\{\s|\bthen\b|\bdo\b|\belse\b", left):
                last_sep = sm
            seg = (left[last_sep.end():] if last_sep else left).strip()
            # `a || b || true`: judge a.
            seg = seg.split("||")[0]
            segs = [x.strip() for x in seg.split("|")]
            first_cmd = _first_word(segs[0]) if segs else ""
            if not first_cmd:
                continue
            if real_work(segs[0], first_cmd):
                findings.append(Finding(path, lineno, "or-true", original))
                break
    return findings


# ---------------------------------------------------------------- workflows

def _indent(line: str) -> int:
    return len(line) - len(line.lstrip(" "))


def _shell_has_pipefail(shell: str | None) -> bool | None:
    """None: not bash-like (pwsh, python, ...) so not judged."""
    if shell is None:
        return False  # GitHub default on Linux/macOS: bash -e {0}
    s = shell.strip().strip("'\"")
    if s == "bash":
        return True
    if "pipefail" in s:
        return True
    if s in {"sh"} or s.startswith("bash") or s.startswith("sh ") or s.startswith("/bin/bash") or s.startswith("/bin/sh"):
        return False
    return None


def _block_scalar(lines: list[str], start: int, key_indent: int) -> tuple[list[str], int, int]:
    """Lines of a `key: |` block starting after line `start`; returns (body, first_lineno_idx, end_idx)."""
    body = []
    i = start + 1
    block_indent = None
    while i < len(lines):
        ln = lines[i]
        if ln.strip() == "":
            body.append("")
            i += 1
            continue
        ind = _indent(ln)
        if ind <= key_indent:
            break
        if block_indent is None:
            block_indent = ind
        body.append(ln[block_indent:] if ind >= block_indent else ln.lstrip())
        i += 1
    while body and body[-1] == "":
        body.pop()
    return body, start + 1, i


def scan_workflow(text: str, path: str) -> list[Finding]:
    lines = text.split("\n")
    findings: list[Finding] = []
    workflow_shell: str | None = None
    job_shell: dict[int, str | None] = {}
    composite = bool(re.search(r"^\s*using:\s*['\"]?composite", text, re.M))

    # Pass 1: defaults.run.shell at any level; remember by the indent of the `defaults:` key's parent block.
    defaults_at: list[tuple[int, int, str]] = []  # (line idx, indent of defaults key, shell)
    for i, ln in enumerate(lines):
        if re.match(r"^\s*defaults:\s*$", ln):
            ind = _indent(ln)
            j = i + 1
            while j < len(lines) and (lines[j].strip() == "" or _indent(lines[j]) > ind):
                m = re.match(r"^\s*shell:\s*(.+?)\s*$", lines[j])
                if m:
                    defaults_at.append((i, ind, m.group(1)))
                j += 1
    for _, ind, sh in defaults_at:
        if ind == 0:
            workflow_shell = sh

    # Pass 2: jobs and steps.
    current_job_indent = None
    current_job_shell = workflow_shell
    jobs_indent = None
    i = 0
    while i < len(lines):
        ln = lines[i]
        if re.match(r"^jobs:\s*$", ln):
            jobs_indent = 0
        elif jobs_indent is not None and re.match(r"^  [A-Za-z0-9_.-]+:\s*$", ln):
            current_job_indent = 2
            current_job_shell = workflow_shell
            # the job's own defaults
            for li, ind, sh in defaults_at:
                if ind == 4 and li > i:
                    nxt = next((k for k in range(i + 1, len(lines)) if re.match(r"^  [A-Za-z0-9_.-]+:\s*$", lines[k])), len(lines))
                    if li < nxt:
                        current_job_shell = sh
        m = re.match(r"^(\s*)(-\s+)?run:\s*(?:&[A-Za-z0-9_-]+\s*)?(.*)$", ln)
        if m:
            key_indent = len(m.group(1)) + (len(m.group(2)) if m.group(2) else 0)
            step_indent = len(m.group(1))
            value = m.group(3).strip()
            # step's own shell: scan the step's keys (same indent as `run:` key) both ways.
            step_shell = None
            k = i - 1
            while k >= 0:
                lk = lines[k]
                if lk.strip() == "" or _indent(lk) > key_indent:
                    k -= 1
                    continue
                sm = re.match(r"^\s*(-\s+)?shell:\s*(.+?)\s*$", lk)
                if sm and (_indent(lk) == key_indent or (sm.group(1) and _indent(lk) == step_indent)):
                    step_shell = sm.group(2)
                if _indent(lk) < key_indent or re.match(r"^\s*-\s", lk):
                    break
                k -= 1
            if value.startswith("|") or value.startswith(">"):
                body, first_idx, end = _block_scalar(lines, i, key_indent)
            else:
                body, first_idx, end = [value.strip("'\"") if value[:1] in "'\"" and value[-1:] == value[:1] else value], i, i + 1
            k = end
            while k < len(lines):
                lk = lines[k]
                if lk.strip() == "":
                    k += 1
                    continue
                if _indent(lk) != key_indent or re.match(r"^\s*-\s", lk):
                    break
                sm = re.match(r"^\s*shell:\s*(.+?)\s*$", lk)
                if sm:
                    step_shell = sm.group(1)
                k += 1
            effective = step_shell if step_shell is not None else current_job_shell
            protected = _shell_has_pipefail(effective)
            if protected is not None and "${{" not in (effective or ""):
                for f in scan_shell("\n".join(body), path, pipefail_from_start=protected, first_line=first_idx + 1):
                    findings.append(f)
            i = end
            continue
        i += 1
    return findings


# ---------------------------------------------------------------- files

def is_workflow(path: str) -> bool:
    p = path.replace("\\", "/")
    return (p.startswith(".github/workflows/") and p.endswith((".yml", ".yaml"))) or \
        (p.startswith(".github/actions/") and p.endswith(("/action.yml", "/action.yaml")))


def is_shell(path: str, text: str) -> bool:
    if path.endswith((".sh", ".bash")):
        return True
    head = "\n".join(text.split("\n", 4)[:4])
    if re.search(r"exec\"?\s+python", head):
        return False  # an sh/python polyglot: the body is Python
    first = text.split("\n", 1)[0]
    return first.startswith("#!") and re.search(r"\b(bash|sh|zsh)\b", first) is not None and "python" not in first


def scan_text(path: str, text: str) -> list[Finding]:
    if is_pinned_copy(path, text.encode()):
        return []
    if is_workflow(path):
        return scan_workflow(text, path)
    if is_shell(path, text):
        if text.split("\n", 1)[0].startswith("#!") and "zsh" in text.split("\n", 1)[0]:
            # zsh: same rule (setopt pipefail).
            pf = bool(re.search(r"setopt\s+pipe_?fail", text, re.I))
            return [] if pf else scan_shell(text, path, pipefail_from_start=False)
        return scan_shell(text, path, pipefail_from_start=False)
    return []


# A served copy of the installer, named by its own sha256: one changed byte and no pinned install command runs it, so
# a finding there has no fix. The script it is a copy of is judged where it is written.
PINNED_COPY = re.compile(r"web/public/tui/install-static/([0-9a-f]{64})\.sh")


def is_pinned_copy(path: str, data: bytes) -> bool:
    named = PINNED_COPY.fullmatch(path.replace("\\", "/"))
    return named is not None and hashlib.sha256(data).hexdigest() == named.group(1)


def in_scope(path: str) -> bool:
    p = path.replace("\\", "/")
    if "/node_modules/" in p or p.startswith(("vendor/", "ghostty/", "third_party/")) or "/vendor/" in p:
        return False
    if "/fixtures/" in p or "/testdata/" in p:
        return False
    return is_workflow(p) or p.endswith((".sh", ".bash")) or "." not in os.path.basename(p)


# git reads the caller's GIT_DIR and GIT_INDEX_FILE over the cwd (a hook's repo); keep only its config choices.
KEEP = ("GIT_CONFIG_GLOBAL", "GIT_CONFIG_SYSTEM", "GIT_CONFIG_NOSYSTEM")


def git_env(**extra: str) -> dict[str, str]:
    env = {k: v for k, v in os.environ.items() if not k.startswith("GIT_") or k in KEEP}
    env.update(extra)
    return env


def git(*args: str, check: bool = True) -> str:
    return subprocess.run(["git", *args], check=check, capture_output=True, text=True, env=git_env(),
                          timeout=300).stdout


class Unread(Exception):
    """The file is at REV but its blob is not in this clone (a partial clone); never lazily fetched."""


def file_at(rev: str, path: str) -> str | None:
    """PATH's text at REV, or None when REV has no such file. Reads the blob by id with lazy fetch off, so a
    blobless clone never walks its promisor packs for it; a missing blob raises Unread."""
    listed = git("ls-tree", rev, "--", path, check=False).split()
    if len(listed) < 3 or listed[1] != "blob":
        return None
    r = subprocess.run(["git", "cat-file", "blob", listed[2]], capture_output=True,
                       env=git_env(GIT_NO_LAZY_FETCH="1"), timeout=120)
    if r.returncode != 0:
        raise Unread(path)
    return r.stdout.decode("utf-8", errors="replace")


def read_worktree(path: str) -> str | None:
    try:
        with open(path, encoding="utf-8") as fh:
            return fh.read()
    except (OSError, UnicodeDecodeError):
        return None


def key(f: Finding) -> tuple[str, str]:
    return (f.kind, " ".join(f.text.split()))


def new_findings(base: str, paths: list[str]) -> list[Finding]:
    out: list[Finding] = []
    for path in paths:
        if not in_scope(path):
            continue
        head_text = read_worktree(path)
        if head_text is None:
            continue
        head = scan_text(path, head_text)
        if not head:
            continue
        try:
            base_text = file_at(base, path)
        except Unread:
            print(f"{LINT}: {path} at {base} is not in this clone; not compared (fetch the base to check it)",
                  file=sys.stderr)
            continue
        before = collections.Counter(key(f) for f in scan_text(path, base_text)) if base_text is not None else collections.Counter()
        for f in head:
            k = key(f)
            if before[k] > 0:
                before[k] -= 1
                continue
            out.append(f)
    return out


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--base", help="compare with this revision; fail only on new findings")
    ap.add_argument("--all", action="store_true", help="report every finding in PATHS (or the repo) and exit 0")
    ap.add_argument("--strict", action="store_true", help="every finding in PATHS fails")
    ap.add_argument("--count", action="store_true", help="with --all: print only counts by kind")
    ap.add_argument("--rev", help="with --all: read the whole tree at REV from git objects (a sparse checkout counts too)")
    ap.add_argument("paths", nargs="*")
    a = ap.parse_args(argv)

    if a.base:
        changed = git("diff", "--name-only", "--diff-filter=AMR", a.base, "HEAD").split() if not a.paths else a.paths
        found = new_findings(a.base, changed)
        for f in found:
            print(f.render())
        if found:
            print(f"\n{LINT}: {len(found)} new finding(s). Add `set -o pipefail` (or `shell: bash` on the step or the "
                  f"job's defaults), or end a pipe on the command whose exit you mean. Keep an intentional "
                  f"`|| true` with `# ok-to-fail: <reason>`. Handbook: cmuxterm-hq docs/handbook/pipeline-hides-failure.md",
                  file=sys.stderr)
            return 1
        print(f"{LINT}: no new unprotected pipeline or unannotated `|| true` in {len(changed)} changed file(s)")
        return 0

    total: list[Finding] = []
    if a.rev:
        names = [p for p in git("ls-tree", "-r", "--name-only", a.rev).split("\n") if p and in_scope(p)]
        if a.paths:
            names = [p for p in names if any(p == q or p.startswith(q.rstrip("/") + "/") for q in a.paths)]
        # A partial clone lacks some blobs: never fetch them one by one, count them as unread instead.
        proc = subprocess.run(["git", "cat-file", "--batch"], input="".join(f"{a.rev}:{p}\n" for p in names).encode(),
                              capture_output=True, env=git_env(GIT_NO_LAZY_FETCH="1"), timeout=600)
        buf, pos, unread = proc.stdout, 0, 0
        for p in names:
            header_end = buf.find(b"\n", pos)
            if header_end < 0:
                unread += 1
                continue
            header = buf[pos:header_end].split()
            pos = header_end + 1
            if len(header) < 3 or header[1] != b"blob":
                unread += 1
                continue
            size = int(header[2])
            blob = buf[pos:pos + size]
            pos += size + 1
            try:
                total.extend(scan_text(p, blob.decode("utf-8")))
            except UnicodeDecodeError:
                pass
        if unread:
            print(f"{LINT}: {unread} file(s) at {a.rev} were not in this clone and were not read", file=sys.stderr)
        paths = []
    else:
        paths = a.paths or git("ls-files").split("\n")
    for path in paths:
        if not path or not in_scope(path) or not os.path.isfile(path):
            continue
        text = read_worktree(path)
        if text is None:
            continue
        total.extend(scan_text(path, text))
    if a.count:
        c = collections.Counter(f.kind for f in total)
        files = collections.Counter((f.kind, f.path) for f in total)
        print(f"pipe={c['pipe']} or-true={c['or-true']} files={len({f.path for f in total})}")
        return 0
    for f in total:
        print(f.render())
    return 1 if (a.strict and total) else 0


if __name__ == "__main__":
    sys.exit(main())
