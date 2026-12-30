#!/usr/bin/env python3
"""A write to a git ref through the API (POST/PATCH git/refs, refs/golden/*) must have its result used.

12-06 ("HALP NIGHTLY", Leo): the golden compile ref write returned HTTP 504, the caller discarded it, the ref silently
stayed behind and the oldest unpublished landing grew to 241 minutes. Detector: in scripts Python, a bare
expression statement calling a gh/api helper on a git/refs path; in workflows and shell, a git/refs line that
swallows its failure (`|| true`, `|| :`, `|| echo`).

The same scan refuses a list from git piped into `grep -q` in a file that sets pipefail (2026-12-25). grep leaves at
its first match, the writer's SIGPIPE fails the pipeline, and the match reads as none: with 56,370 branches on the
remote, `web-overlay.sh follow` refused every pull request whose branch was not near the end of the list. Read to the
end instead (`grep -c`, an awk with an END, or a here-string).
"""
from __future__ import annotations

import ast
import re
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
# Helpers that answer True/False instead of raising; the others in scripts (gh, api, call) raise on an HTTP error.
HELPERS = {"gh_call"}
SWALLOW = re.compile(r"\|\|\s*(true|:|echo\b)")

GIT_LIST = (r"\bgit\b[^|;&\n]*?\s(?:(?:diff|status|log|show)\s[^|;&\n]*?--(?:name-only|name-status|porcelain)"
            r"|ls-files|ls-tree|ls-remote|rev-list)\b[^|;&\n]*")
LISTED_IN = re.compile(r"\b(\w+)=\"?\$\(\s*" + GIT_LIST)
LEAVES_EARLY = r"\|\s*(?:awk\s[^|]*\|\s*)?grep\s+(?:-[a-zA-Z]+\s+)*(?:-[a-zA-Z]*q|--quiet)"
# file -> (hits, why the list is always short, or the step has no pipefail). Shrinks only.
SHORT_LISTS = {
    ".github/workflows/ci-guards.yml": (1, "names among four given paths"),
    ".github/workflows/cmux-next-pr-autofix.yml": (1, "the status of the files one repair touched"),
    ".github/workflows/pr-format-autofix.yml": (1, "the status of the files one format patch touched"),
    ".github/workflows/ci-web.yml": (1, "that step sets no pipefail"),
    "scripts/cmux-next/base-autofix-ffi-pin.sh": (1, "one file's name"),
    "scripts/measure/pane-overflow-fade.sh": (2, "the tracked edits of a checkout that must have none"),
}


def _mentions_refs(node: ast.AST) -> bool:
    for n in ast.walk(node):
        if isinstance(n, ast.Constant) and isinstance(n.value, str) and "git/refs" in n.value:
            return True
    return False


def discarded_python(src: str) -> list[int]:
    out = []
    for node in ast.walk(ast.parse(src)):
        if isinstance(node, ast.Expr) and isinstance(node.value, ast.Call):
            f = node.value.func
            name = f.id if isinstance(f, ast.Name) else f.attr if isinstance(f, ast.Attribute) else ""
            if name in HELPERS and _mentions_refs(node.value):
                out.append(node.lineno)
    return out


def swallowed_shell(text: str) -> list[int]:
    return [i for i, line in enumerate(text.splitlines(), 1)
            if "git/refs" in line and "gh api" in line and "DELETE" not in line and SWALLOW.search(line)]


def early_readers(text: str) -> list[str]:
    if "pipefail" not in text:
        return []
    text = "\n".join(line for line in text.replace("\\\n", " ").splitlines() if not line.lstrip().startswith("#"))
    names = "|".join(sorted(set(LISTED_IN.findall(text)))) or "(?!)"
    pattern = rf"(?:{GIT_LIST}|\b(?:printf|echo)\s[^|;&\n]*\"\$\{{?(?:{names})\}}?\"\s*){LEAVES_EARLY}"
    return [m.group(0) for m in re.finditer(pattern, text)]


# (file, words of its condition, the line it looks for, on when the line is there). The stub commands
# print that line first and 20,000 others after it.
CONDITIONS = (
    (".github/workflows/pr-router.yml", "HEAD^1 HEAD |", ".github/workflows/a.yml", False),
    (".github/workflows/chat-open-perf-report.yml", "webviews/bench/(chat-open", "webviews/src/agent-session/a.ts", True),
    (".github/workflows/cmux-next-ios-verify-auto.yml", "issues/$PR/comments?per_page=100", "the mark", False),
    ("scripts/cmux-next/web-overlay.sh", 'ls-remote --heads "$remote"', "abc123\trefs/heads/mine", False),
    ("scripts/measure/blocking-checks.sh", "assertBlockingAllowed'", "0 T _assertBlockingAllowed", True),
    ("scripts/measure/blocking-checks.sh", "_pthread_main_np'", " U _pthread_main_np", True),
)


class RefWritesCheckedTest(unittest.TestCase):
    def test_detector_catches_a_discarded_write(self):
        self.assertEqual(discarded_python('gh_call(f"repos/{r}/git/refs", "-f", "sha=1")\n'), [1])
        self.assertEqual(discarded_python('ok = gh_call(f"repos/{r}/git/refs", "-f", "sha=1")\n'), [])
        self.assertEqual(swallowed_shell('gh api "repos/$R/git/refs" -f sha=1 || true\n'), [1])
        self.assertEqual(swallowed_shell('gh api "repos/$R/git/refs" -f sha=1\n'), [])

    def test_no_ref_write_in_the_tree_discards_its_result(self):
        bad = []
        for path in sorted((ROOT / "scripts").rglob("*.py")):
            src = path.read_text(errors="replace")
            if "git/refs" in src:
                bad += [f"{path.relative_to(ROOT)}:{n}" for n in discarded_python(src)]
        for path in sorted([*(ROOT / ".github/workflows").glob("*.yml"), *(ROOT / "scripts").rglob("*.sh")]):
            bad += [f"{path.relative_to(ROOT)}:{n}" for n in swallowed_shell(path.read_text(errors="replace"))]
        self.assertEqual(bad, [], "a git/refs write whose failure is dropped: check the result, re-read the ref")

    def test_a_match_at_the_start_of_a_long_list_is_seen(self):
        for path, word, match, on in CONDITIONS:
            lines = [line.strip() for line in (ROOT / path).read_text().splitlines()
                     if word in line and line.strip().startswith("if ") and "; then" in line]
            with self.subTest(path=path, word=word), tempfile.TemporaryDirectory() as tmp:
                self.assertEqual(len(lines), 1, lines)
                others = [f"{i:040x} an/other/line/{i}" for i in range(20000)]
                for listed, want in (([match, *others], on), (others[:50], not on)):
                    (Path(tmp) / "list").write_text("\n".join(listed) + "\n")
                    run = subprocess.run(["bash", "-c", f"""set -uo pipefail
git() {{ cat list; }}; gh() {{ cat list; }}; nm() {{ cat list; }}
files="$(cat list)" mark="the mark" head=abc123 fork="" repo=r remote=o candidate=c OUT=. ctoken=t REPO=r PR=1
{lines[0].split("; then")[0]}; then echo on; else echo off; fi"""], cwd=tmp, capture_output=True, text=True, timeout=60)
                    self.assertEqual(run.stdout, "on\n" if want else "off\n", run.stderr)

    def test_no_long_list_is_piped_into_a_grep_that_leaves_early(self):
        bad = 'set -o pipefail\nf="$(git diff --name-only a b)"\nif printf \'%s\\n\' "$f" | grep -qE x; then\n'
        self.assertEqual(len(early_readers(bad)), 1)
        self.assertEqual(len(early_readers("set -o pipefail\ngit ls-files | grep -q x\n")), 1)
        self.assertEqual(early_readers("set -e\ngit ls-files | grep -q x\n"), [])
        self.assertEqual(early_readers("set -o pipefail\ngit ls-files | grep -c x\n"), [])
        found = {}
        for path in sorted([*(ROOT / ".github/workflows").glob("*.yml"), *(ROOT / "scripts").rglob("*.sh")]):
            hits = early_readers(path.read_text(errors="replace"))
            if hits:
                found[str(path.relative_to(ROOT))] = hits
        wrong = {p: found.get(p, []) for p in {*found, *SHORT_LISTS}
                 if len(found.get(p, [])) != SHORT_LISTS.get(p, (0, ""))[0]}
        self.assertEqual(wrong, {}, "read the list to its end (grep -c, awk with an END, a here-string)")


if __name__ == "__main__":
    unittest.main()
