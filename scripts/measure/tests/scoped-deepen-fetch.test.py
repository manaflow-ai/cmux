#!/usr/bin/env python3
"""Every `git fetch --deepen`/`--unshallow` under scripts/ and .github/ names what it deepens (cmuxterm-hq handbook,
unscoped-deepen-fetches-every-branch).

A shallow fetch given a remote and no refspec takes the remote's configured refspec, `+refs/heads/*`: on
manaflow-ai/cmux that is about 50,000 branches, each deepened. nightly-app-ffi-tip-pin.sh ran
`git fetch --deepen=200 "$remote"` to find the last FFI change, and that one line took 40-52 minutes of each 61-67
minute golden compile (2026-12-06); the compile itself is about 6 minutes. Name the commit or branch whose history
you need (`git fetch --deepen=200 origin "$sha"`).

So every tracked .sh, .py, .yml and .yaml under scripts/ and .github/ that runs a fetch with a literal --deepen or
--unshallow passes at least two positional arguments after `fetch`: the remote and a ref or commit. A fetch that
means to take every branch (a benchmark of exactly that) says so on its line or the one above:
`deepen-scope: every-branch (REASON)`.

Static: it reads the files, runs nothing. Run: python3 scripts/measure/tests/scoped-deepen-fetch.test.py [--root DIR]
"""

import argparse
import ast
import re
import subprocess
import sys
from pathlib import Path

THIS = "scripts/measure/tests/scoped-deepen-fetch.test.py"
SHALLOW = re.compile(r"--(?:deepen\b|unshallow\b)")
OPT_OUT = "deepen-scope: every-branch"
# git options that take the next word as their value, before or after `fetch`.
VALUED = {"-C", "-c", "--git-dir", "--work-tree", "--depth", "--deepen", "--filter", "--negotiation-tip",
          "--shallow-since", "--shallow-exclude", "--upload-pack", "-j", "--jobs", "--server-option", "-o",
          "--refmap", "--recurse-submodules-default", "--submodule-prefix"}
# A shell word that ends the fetch command.
ENDS = {";", "&&", "||", "|", "&", ")", "then", "do", "}"}


def tracked(root):
    out = subprocess.run(["git", "-C", root, "ls-files", "--", "scripts", ".github"], capture_output=True, text=True,
                         check=True).stdout.split()
    return [p for p in out if p.endswith((".sh", ".py", ".yml", ".yaml", ".bash")) and p != THIS]


def logical_lines(text):
    """Shell continuation lines joined, numbered by their first line."""
    lines, start, buf = [], None, ""
    for n, line in enumerate(text.splitlines(), 1):
        start = start or n
        if line.endswith("\\"):
            buf += line[:-1] + " "
            continue
        lines.append((start, buf + line))
        start, buf = None, ""
    if buf:
        lines.append((start, buf))
    return lines


def words(line):
    """Shell words of LINE: quotes, ${...}, $(...) and backquotes kept inside one word; ; && || | & ) as their own."""
    out, cur, i, n = [], "", 0, len(line)
    while i < n:
        c = line[i]
        if c in " \t":
            if cur:
                out.append(cur)
                cur = ""
            i += 1
        elif c == "#" and not cur:
            break
        elif c in "'\"`":
            j = i + 1
            while j < n and line[j] != c:
                j += 2 if (line[j] == "\\" and c != "'") else 1
            cur += line[i:j + 1]
            i = j + 1
        elif c == "$" and i + 1 < n and line[i + 1] in "({":
            close = ")" if line[i + 1] == "(" else "}"
            depth, j = 0, i + 1
            while j < n:
                if line[j] == line[i + 1]:
                    depth += 1
                elif line[j] == close:
                    depth -= 1
                    if depth == 0:
                        break
                j += 1
            cur += line[i:j + 1]
            i = j + 1
        elif c in ";|&)":
            if cur:
                out.append(cur)
                cur = ""
            op = line[i:i + 2] if line[i:i + 2] in ("&&", "||") else c
            out.append(op)
            i += len(op)
        else:
            cur += c
            i += 1
    if cur:
        out.append(cur)
    return out


def shell_fetches(line):
    """(scoped, text) for each `git ... fetch ...` command in LINE that names --deepen or --unshallow."""
    w = words(line)
    found = []
    for i, word in enumerate(w):
        if word.strip("\"'") != "fetch" or i == 0:
            continue
        # `git` (or a git path, or a wrapper ending in git) within the words before, past its options.
        j = i - 1
        while j >= 0 and (w[j].startswith("-") or (j > 0 and w[j - 1] in VALUED)):
            j -= 1
        if j < 0 or not re.search(r"(?:^|/)git[\"']?$|\$\{?git\b|\bgit\}?[\"']?$", w[j]):
            continue
        args = []
        for word in w[i + 1:]:
            if word in ENDS or re.match(r"^\d*[<>]", word):
                break
            args.append(word)
        if not any(SHALLOW.search(a) for a in args):
            continue
        positional, skip = 0, False
        for a in args:
            if skip:
                skip = False
            elif a.startswith("-"):
                skip = a in VALUED
            elif re.fullmatch(r"\$\{\w+\[@\]\+\"\$\{\w+\[@\]\}\"\}|\$\{\w+\[@\]\}", a.strip('"')) and positional == 0:
                pass  # an options array before the remote, e.g. ${filter[@]+"${filter[@]}"}
            else:
                positional += 1
        found.append((positional >= 2, " ".join(w[i - 1:i + 1 + len(args)])))
    return found


def is_option(node):
    if isinstance(node, ast.Constant) and isinstance(node.value, str):
        return node.value.startswith("-")
    if isinstance(node, ast.JoinedStr) and node.values and isinstance(node.values[0], ast.Constant):
        return str(node.values[0].value).startswith("-")
    return isinstance(node, ast.Starred)


def names_shallow(node):
    if isinstance(node, ast.Constant) and isinstance(node.value, str):
        return bool(SHALLOW.match(node.value))
    if isinstance(node, ast.JoinedStr) and node.values and isinstance(node.values[0], ast.Constant):
        return bool(SHALLOW.match(str(node.values[0].value)))
    if isinstance(node, ast.Starred):
        return any(names_shallow(x) for x in ast.walk(node.value) if x is not node.value)
    return False


def python_fetches(text):
    """(line, scoped) for each call that passes "fetch" (or is a *fetch* function) with --deepen or --unshallow."""
    try:
        tree = ast.parse(text)
    except SyntaxError:
        return []
    found = []
    for call in ast.walk(tree):
        if not isinstance(call, ast.Call):
            continue
        args = list(call.args)
        if not any(names_shallow(a) for a in args):
            continue
        fn = call.func.attr if isinstance(call.func, ast.Attribute) else getattr(call.func, "id", "")
        at = next((k for k, a in enumerate(args) if isinstance(a, ast.Constant) and a.value == "fetch"), None)
        if at is None and "fetch" not in fn:
            continue
        rest = args[at + 1:] if at is not None else args
        positional = sum(1 for a in rest if not is_option(a))
        found.append((call.lineno, positional >= 2))
    return found


def findings(root):
    bad = []
    for rel in tracked(root):
        try:
            text = Path(root, rel).read_text(errors="replace")
        except OSError:
            continue
        if not SHALLOW.search(text):
            continue
        raw = text.splitlines()

        def opted_out(n):
            return any(OPT_OUT in raw[k] for k in range(max(0, n - 2), min(len(raw), n)))

        if rel.endswith(".py"):
            for n, scoped in python_fetches(text):
                if not scoped and not opted_out(n):
                    bad.append(f"{rel}:{n}: a --deepen/--unshallow fetch that names no ref or commit (it deepens "
                               "every branch of the remote)")
            continue
        for n, line in logical_lines(text):
            for scoped, cmd in shell_fetches(line):
                if not scoped and not opted_out(n):
                    bad.append(f"{rel}:{n}: `{cmd}` names no ref or commit (it deepens every branch of the remote)")
    return bad


def self_test():
    """The golden compile's line fails; the same fetch naming its commit passes."""
    unscoped = [
        'git fetch --no-recurse-submodules --quiet --deepen=200 "$remote" 2>/dev/null || break',
        "git -C \"$root\" fetch --no-recurse-submodules --quiet --no-tags --unshallow \"$remote\" || true",
        '[[ x ]] && git fetch -q --no-recurse-submodules --unshallow origin 2>/dev/null',
        "git fetch --deepen=50",
    ]
    scoped = [
        'git fetch --no-recurse-submodules --quiet --no-tags --deepen=200 "$remote" "$(git rev-parse "$rev")" || break',
        'git fetch --no-tags --deepen="$depth" origin "+refs/pull/1/head:refs/remotes/pr/head"',
        'git ${m[@]+"${m[@]}"} fetch --no-tags ${filter[@]+"${filter[@]}"} --deepen="$s" "$remote" "${refspecs[@]}"',
        'timeout -k 5 120 git fetch -q --no-tags --deepen=300 origin "$(git rev-parse HEAD)" 2>/dev/null || true',
        'echo "run git fetch --unshallow to fix"',
    ]
    for line in unscoped:
        got = shell_fetches(line)
        assert got and not got[0][0], (line, got)
    for line in scoped:
        assert all(ok for ok, _ in shell_fetches(line)), (line, shell_fetches(line))
    py_bad = 'git("fetch", "--no-tags", "--filter=blob:none", "--unshallow", "origin", check=False)\n'
    py_ok = ('git("fetch", "--no-tags", "--unshallow", "origin", sha)\n'
             'git.fetch("--filter=tree:0", f"--deepen={N}", git.remote, head_sha, onto)\n'
             'git("fetch", "-q", *(["--unshallow"] if s else []), "origin", sha)\n')
    assert [ok for _, ok in python_fetches(py_bad)] == [False], python_fetches(py_bad)
    assert [ok for _, ok in python_fetches(py_ok)] == [True, True, True], python_fetches(py_ok)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--root", default=str(Path(__file__).resolve().parents[3]))
    root = ap.parse_args().root
    self_test()
    bad = findings(root)
    for b in bad:
        print(f"FAIL {b}")
    print(f"{'FAIL' if bad else 'ok'}: {len(bad)} finding(s) in {root}")
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main())
