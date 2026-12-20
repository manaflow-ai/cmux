#!/usr/bin/env python3
"""Every `${{ }}` a guard reads is found by one tokenizer (scripts/ci/gh_expressions.py), never by a regex.

A string literal in an expression may hold `}}`: `format('{{{0}}}', x)` writes JSON braces. A regex such as
`\\$\\{\\{(.*?)\\}\\}` or `\\$\\{\\{[^}]*\\}\\}` ends the expression at the first `}}` (or `}`), so what follows
the cut reads as plain text: a matrix read, a secret or `github.token` after it is missed and the guard passes
(Codex review of #41768, F1: `${{ format('{{{0}}}', matrix[inputs.axis]) }}` got a signing job past the keychain
guard's fail-closed matrix check). gh_expressions skips single-quoted literals (`''` is an escaped quote) and
ends an expression at the first `}}` outside one; an expression that never ends raises Unterminated, so a guard
fails closed.

Rows: the tokenizer itself (the four shapes and a plain literal), each guard script that scanned with a regex
(github_token_polling, runs_on_values, runner_routing_table, run_ci_guards), and a detector: no Python file under
scripts/ or tests/ holds a regex that scans `${{ ... }}` with a generic body (`.*`, `.+`, `[^}]`). ALLOWED names
the few that only pin an exact shape, each with why a cut cannot pass it; an entry that no longer matches fails.
"""

from __future__ import annotations

import ast
import importlib
import re
import sys
import tempfile
import unittest
from functools import cache
from pathlib import Path
from unittest import mock

TESTS = Path(__file__).resolve().parent
ROOT = TESTS.parent
sys.path.insert(0, str(ROOT / "scripts" / "ci"))
sys.path.insert(0, str(TESTS))

BRACES = "${{ format('{{{0}}}', matrix[inputs.axis]) }}"
LITERAL_FIRST = "${{ '}}' && matrix[inputs.axis] }}"
ESCAPED_QUOTE = "${{ format('it''s }} {0}', matrix[inputs.axis]) }}"
UNTERMINATED = ("${{ matrix[inputs.axis]", "${{ format('}}', matrix[inputs.axis])", "a ${{ 'b' }} ${{ c")

# A regex source that scans `${{ ... }}`: the escaped opener, a body, the escaped closer.
SCAN = re.compile(r"\\\$\\\{\\\{(.*?)\\\}\\\}", re.DOTALL)
OPEN, CLOSE = r"\$\{\{", r"\}\}"
# A body that can stop at a `}}` inside a string literal (or at any `}`): any-char runs and `[^}]` classes.
GENERIC = re.compile(r"\.\*|\.\+|\[\^\\?\}")

# (file relative to the repository, the start of the regex source): why it is safe. Each pins one exact shape, so
# text a cut would misread does not match it and the check goes red instead of passing. This file's own sources (the
# entries here) are not scanned.
ALLOWED: dict[tuple[str, str], str] = {
    ("tests/test_ci_change_areas.py", r'^\s+bun-version:\s*"?(\$\{\{[^}]*\}\}|[^"\s#]*)"?'):
        "reads one setup-bun pin to compare with devEngines: a cut leaves `${{`, which is neither "
        "`${{ steps.X.outputs.version }}` nor the pin, so the test goes red",
}


def _allowed(path: str, source: str) -> str | None:
    return next((key for key in ALLOWED if key[0] == path and source.startswith(key[1])), None)


def _scan_tree(tree: ast.AST, guards: bool) -> tuple[list[tuple[int, str]], list[int]]:
    """Single-pass AST scan returning both scanning regexes and expression substitutions."""
    docstrings: set[int] = set()
    regex_hits: list[tuple[int, int, str]] = []
    compiled: set[str] = set()
    call_hits: list[tuple[int, str, ast.AST | None, list[ast.expr] | None]] = []

    for node in ast.walk(tree):
        node_type = type(node)
        if node_type is ast.Constant:
            val = node.value
            if isinstance(val, str) and OPEN in val and any(GENERIC.search(body) for body in SCAN.findall(val)):
                regex_hits.append((id(node), node.lineno, val))
        elif node_type in (ast.Module, ast.ClassDef, ast.FunctionDef, ast.AsyncFunctionDef):
            body = node.body
            if body and type(body[0]) is ast.Expr and type(body[0].value) is ast.Constant:
                docstrings.add(id(body[0].value))
        elif node_type is ast.Assign:
            val = node.value
            if (type(val) is ast.Call and type(val.func) is ast.Attribute
                    and val.func.attr == "compile" and val.args and _holds_open(val.args[0])):
                compiled.update(target.id for target in node.targets if type(target) is ast.Name)
        elif node_type is ast.Call and type(node.func) is ast.Attribute:
            name = node.func.attr
            if name in _SUB_CALLS:
                call_hits.append((node.lineno, "sub", node.func.value, node.args))
            elif (guards and name == "replace" and node.args
                  and type(node.args[0]) is ast.Constant
                  and isinstance(node.args[0].value, str) and "${{" in node.args[0].value):
                call_hits.append((node.lineno, "replace", None, None))

    scans = [(lineno, val) for node_id, lineno, val in regex_hits if node_id not in docstrings]
    lines: list[int] = []
    for lineno, kind, owner, args in call_hits:
        if kind == "replace":
            lines.append(lineno)
        elif type(owner) is ast.Name:
            if owner.id == "re" and args and _holds_open(args[0]):
                lines.append(lineno)
            elif owner.id in compiled:
                lines.append(lineno)
    return scans, lines


def _scanning_regexes_in(tree: ast.AST) -> list[tuple[int, str]]:
    return _scan_tree(tree, guards=False)[0]


def _scanning_regexes() -> tuple[tuple[str, int, str], ...]:
    return _repository_findings()[0]

class Tokenizer(unittest.TestCase):
    def setUp(self) -> None:
        self.gh = importlib.import_module("gh_expressions")

    def test_a_brace_string_does_not_end_the_expression(self) -> None:
        self.assertEqual(self.gh.EXPRESSION.findall(BRACES), [BRACES[3:-2]])

    def test_a_closing_brace_literal_before_a_read(self) -> None:
        self.assertEqual(self.gh.EXPRESSION.findall(LITERAL_FIRST), [LITERAL_FIRST[3:-2]])

    def test_an_escaped_quote_stays_inside_the_literal(self) -> None:
        self.assertEqual(self.gh.EXPRESSION.findall(ESCAPED_QUOTE), [ESCAPED_QUOTE[3:-2]])

    def test_an_unterminated_expression_fails_closed(self) -> None:
        for text in UNTERMINATED:
            with self.subTest(text=text):
                with self.assertRaises(self.gh.Unterminated):
                    self.gh.EXPRESSION.findall(text)
                with self.assertRaises(self.gh.Unterminated):
                    self.gh.EXPRESSION.sub("x", text)

    def test_plain_text_and_several_expressions(self) -> None:
        self.assertEqual(self.gh.EXPRESSION.findall("macos-26"), [])
        self.assertEqual(self.gh.EXPRESSION.sub(lambda m: m.group(1).strip().upper(), "a-${{ b }}-${{ '}}' }}"),
                         "a-B-'}}'")
        self.assertEqual(self.gh.EXPRESSION.split("a${{ b }}c"), ["a", " b ", "c"])
        self.assertEqual(self.gh.STRIPPED.fullmatch(" ${{ x }} "), None)
        self.assertEqual(self.gh.STRIPPED.fullmatch("${{ x || '}}' }}").group(1), "x || '}}'")
        self.assertIsNone(self.gh.EXPRESSION.fullmatch("${{ a }}-${{ b }}"))


class GuardScripts(unittest.TestCase):
    """Each guard script that scanned `${{ }}` with a regex reads the whole expression now."""

    def test_token_polling_sees_github_token_after_a_brace_literal(self) -> None:
        polling = importlib.import_module("github_token_polling")
        for token in ("${{ format('{0}}}', github.token) }}", "${{ '}' && github.token }}",
                      "${{ format('{{{0}}}', secrets.GITHUB_TOKEN) }}"):
            with self.subTest(token=token):
                self.assertTrue(polling.calls_with_own_token({"env": {"GH_TOKEN": token}}, {}, {}))
        self.assertFalse(polling.calls_with_own_token({"env": {"GH_TOKEN": "${{ secrets.OTHER }}"}}, {}, {}))

    def test_runs_on_values_reads_the_whole_expression(self) -> None:
        values = importlib.import_module("runs_on_values")
        text = "${{ format('{{{0}}}', vars.ONE_HOST) }}"
        self.assertEqual(values.runs_on_expressions(text), [text[3:-2]])

    def test_runner_routing_table_reads_the_whole_expression(self) -> None:
        table = importlib.import_module("runner_routing_table")
        self.assertEqual(table.EXPRESSION.findall(BRACES), [BRACES[3:-2]])

    def test_run_ci_guards_reads_the_whole_expression(self) -> None:
        guards = importlib.import_module("run_ci_guards")
        self.assertEqual(guards.EXPRESSION.findall("${{ github.sha || '}}' }}"), ["github.sha || '}}'"])


    def test_fork_routing_names_a_line_whose_expression_does_not_end(self) -> None:
        routing = importlib.import_module("fork_runner_routing")
        line = "    runs-on: ${{ format('{0}}}', matrix.pr_runner) }}"
        self.assertIsNotNone(routing.fork_pull_request_gate_error(line))
        self.assertIsNotNone(routing.fork_pull_request_gate_error("    runs-on: ${{ matrix.pr_runner ||"))


class NoRegexScans(unittest.TestCase):
    def test_no_regex_scans_an_expression(self) -> None:
        named = [f"{path}:{line}: {source}" for path, line, source in _scanning_regexes()
                 if _allowed(path, source) is None]
        self.assertEqual(named, [], "scan `${{ }}` with gh_expressions (EXPRESSION, STRIPPED), not a regex")

    def test_every_allowed_entry_still_matches(self) -> None:
        found = {_allowed(path, source) for path, _, source in _scanning_regexes()}
        self.assertEqual(sorted(set(ALLOWED) - found), [])

    def test_the_detector_names_the_old_scans(self) -> None:
        # Built from parts so this file holds no scanning regex itself.
        for body in ("(.*?)", r"\s*(.*?)\s*", "[^}]*", r"\s*([^}]+?)\s*", ".*?"):
            source = OPEN + body + CLOSE
            with self.subTest(source=source):
                self.assertTrue(any(GENERIC.search(body) for body in SCAN.findall(source)))
        for source in (r"\$\{\{ vars\.[^\n]*$", r"\$\{\{ inputs\.([A-Za-z0-9_]+) == 'true' \}\}"):
            with self.subTest(source=source):
                self.assertFalse(any(GENERIC.search(body) for body in SCAN.findall(source)))


_SUB_CALLS = {"sub", "subn"}


def _holds_open(node: ast.AST) -> bool:
    return any(isinstance(n, ast.Constant) and isinstance(n.value, str) and OPEN in n.value for n in ast.walk(node))


def _substitutions_in(source: str, guards: bool) -> list[int]:
    """Lines that rewrite `${{ ... }}` text by regex (`re.sub` with a `${{` pattern, or `.sub` on a name compiled
    from one), or, in a guard script (`guards`), by `str.replace` of a `${{` string. Either one rewrites text inside
    another expression's string literal too (cmux#41768 follow-up F1)."""
    return _substitutions_in_tree(ast.parse(source), guards)


def _substitutions_in_tree(tree: ast.AST, guards: bool) -> list[int]:
    return _scan_tree(tree, guards=guards)[1]


_EXPR_ESCAPES = (
    b"\\x24", b"\\u0024", b"\\U00000024", b"\\044", b"\\44",
    b"\\x7b", b"\\x7B", b"\\u007b", b"\\u007B", b"\\U0000007b", b"\\U0000007B", b"\\173", b"\\N{",
)


def _may_hold_expression_pattern(raw: bytes, guards: bool) -> bool:
    r"""Sound byte prefilter before ast.parse: returns True whenever raw Python source can possibly
    evaluate a string constant containing OPEN (r"\$\{\{") or, when guards is True, a .replace()
    call whose argument contains "${{" (including split string literal concatenation and escapes)."""
    if b"\\$" in raw and b"\\{" in raw:
        return True
    if guards and b"replace" in raw and (
        b"${{" in raw
        or (b"$" in raw and b"{{" in raw)
        or b"${\"" in raw
        or b"${'" in raw
        or b"\"$\"" in raw
        or b"'$'" in raw
    ):
        return True
    if b"\\" in raw and any(esc in raw for esc in _EXPR_ESCAPES):
        return True
    return False


def _scan_repository(root: Path, own_file: Path) -> tuple[tuple[tuple[str, int, str], ...], tuple[str, ...]]:
    """Prefilter raw bytes before ast.parse; both detectors consume the same per-file AST."""
    scans = []
    substitutions = []
    own_file = own_file.resolve()
    try:
        own_stat = own_file.stat()
        own_id = (own_stat.st_dev, own_stat.st_ino)
    except OSError:
        own_id = None
    for base in ("scripts", "tests"):
        base_dir = root / base
        if not base_dir.is_dir():
            continue
        for path in sorted(base_dir.rglob("*.py")):
            if own_id is not None:
                try:
                    st = path.stat()
                    if (st.st_dev, st.st_ino) == own_id:
                        continue
                except OSError:
                    continue
            elif path.resolve() == own_file:
                continue
            try:
                raw = path.read_bytes()
            except OSError:
                continue
            guards = base == "scripts" or path.name == "workflow_jobs.py"
            if not _may_hold_expression_pattern(raw, guards):
                continue
            try:
                tree = ast.parse(raw.decode("utf-8"))
            except (SyntaxError, UnicodeDecodeError):
                continue
            relative = str(path.relative_to(root))
            file_scans, file_subs = _scan_tree(tree, guards=guards)
            scans.extend((relative, line, source) for line, source in file_scans)
            substitutions.extend(f"{relative}:{line}" for line in file_subs)
    return tuple(scans), tuple(substitutions)


@cache
def _repository_findings() -> tuple[tuple[tuple[str, int, str], ...], tuple[str, ...]]:
    # The repository is read-only during these assertions; mutation fixtures call the pure helpers directly.
    return _scan_repository(ROOT, Path(__file__))


def _regex_substitutions() -> list[str]:
    return list(_repository_findings()[1])


class SharedRepositoryScan(unittest.TestCase):
    def test_one_parse_per_source_preserves_both_detectors(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "scripts").mkdir()
            (root / "tests").mkdir()
            old = OPEN + "(.*?)" + CLOSE
            fixture = "import re\npattern = " + repr(old) + "\nre.sub(" + repr(old) + ", 'x', text)\n"
            replace = "text.replace('$" + "{{ runner.temp }}', 'tmp')\n"
            script = root / "scripts" / "example.py"
            script.write_text(fixture + replace, encoding="utf-8")
            ordinary = root / "tests" / "example.py"
            ordinary.write_text(replace, encoding="utf-8")
            workflow = root / "tests" / "workflow_jobs.py"
            workflow.write_text(replace, encoding="utf-8")
            own = root / "tests" / "self.py"
            own.write_text(fixture, encoding="utf-8")
            malformed = root / "tests" / "invalid.py"
            malformed.write_text("def :\n# " + OPEN + CLOSE + "\n", encoding="utf-8")
            unrelated = root / "tests" / "unrelated.py"
            unrelated.write_text("x = 1 + 2\n", encoding="utf-8")
            escaped = root / "scripts" / "escaped.py"
            escaped.write_text("text.replace('\\x24{{', 'tmp')\n", encoding="utf-8")
            split_concat = root / "scripts" / "split_concat.py"
            split_concat.write_text("text.replace('${' '{', 'tmp')\n", encoding="utf-8")
            with mock.patch.object(ast, "parse", wraps=ast.parse) as parse:
                scans, substitutions = _scan_repository(root, own)
            # Skips own, ordinary (guards=False and no OPEN), and unrelated; parses script, workflow,
            # malformed-with-OPEN, escaped, and split_concat once each.
            self.assertEqual(parse.call_count, 5)
            self.assertEqual(scans, (("scripts/example.py", 2, old), ("scripts/example.py", 3, old)))
            self.assertEqual(substitutions, ("scripts/escaped.py:1", "scripts/example.py:3",
                                             "scripts/example.py:4", "scripts/split_concat.py:1",
                                             "tests/workflow_jobs.py:1"))

    def test_prefilter_matches_unfiltered_scan_on_synthetic_and_repo_files(self) -> None:
        """Differential equivalence: prefiltered scan produces the exact same findings as parsing every file."""
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "scripts").mkdir()
            (root / "tests").mkdir()
            old = OPEN + "(.*?)" + CLOSE
            samples = {
                "scripts/plain.py": "x = 1\n",
                "scripts/shell_var.py": "s = '${HOME}'.replace('a', 'b')\n",
                "scripts/regex_hit.py": "import re\np = " + repr(old) + "\nre.sub(" + repr(old) + ", 'x', s)\n",
                "scripts/replace_hit.py": "s.replace('$' '{{', 'x')\n",
                "scripts/replace_3way.py": "s.replace('$' '{' '{', 'x')\n",
                "scripts/escaped_hit.py": "s.replace('\\u0024{{', 'x')\n",
                "tests/test_only_replace.py": "s.replace('$' + '{{', 'x')\n",
                "tests/test_regex_hit.py": "p = " + repr(old) + "\n",
                "tests/workflow_jobs.py": "s.replace('$' '{{', 'x')\n",
            }
            for rel, body in samples.items():
                (root / rel).write_text(body, encoding="utf-8")
            fast_scans, fast_subs = _scan_repository(root, root / "tests/self.py")
            # Reference unfiltered scan (always ast.parse every file).
            with mock.patch(__name__ + "._may_hold_expression_pattern", return_value=True):
                ref_scans, ref_subs = _scan_repository(root, root / "tests/self.py")
            self.assertEqual(fast_scans, ref_scans)
            self.assertEqual(fast_subs, ref_subs)

    def test_both_assertions_share_the_immutable_snapshot(self) -> None:
        fresh = cache(lambda: _scan_repository(ROOT, Path(__file__)))
        with mock.patch(__name__ + "._repository_findings", fresh), \
                mock.patch(__name__ + "._scan_repository", return_value=((), ())) as scan:
            self.assertEqual(_scanning_regexes(), ())
            self.assertEqual(_scanning_regexes(), ())
            self.assertEqual(_regex_substitutions(), [])
        scan.assert_called_once_with(ROOT, Path(__file__))

class NoTextSubstitutions(unittest.TestCase):
    """cmux#41768 follow-up F1: expand_matrix replaced `${{ matrix.KEY }}` with re.sub, so a copy of it inside
    another expression's string literal was rewritten too; a value with `' }}` then ended that expression early and
    hid a computed matrix read. Replace whole expressions through gh_expressions (EXPRESSION.sub), never by text."""

    def test_no_regex_rewrites_an_expression(self) -> None:
        self.assertEqual(_regex_substitutions(), [],
                         "rewrite `${{ }}` with gh_expressions.EXPRESSION.sub on whole spans, not re.sub or str.replace")

    def test_the_detector_names_the_old_rewrite(self) -> None:
        # Built from parts so this file holds no rewrite itself.
        old = ("import re\nexpanded = re.sub(r'" + OPEN + r"\s*matrix\s*\.\s*' + re.escape(key) + r'\s*"
               + CLOSE + "', value, expanded)\n")
        self.assertEqual(_substitutions_in(old, guards=False), [2])
        compiled = "import re\nWHOLE = re.compile(r'" + OPEN + r"\s*inputs\.x\s*" + CLOSE + "')\nWHOLE.sub('v', text)\n"
        self.assertEqual(_substitutions_in(compiled, guards=False), [3])
        replaced = "text.replace('$" + "{{ runner.temp }}', 'tmp')\n"
        self.assertEqual(_substitutions_in(replaced, guards=True), [1])
        self.assertEqual(_substitutions_in(replaced, guards=False), [])
        self.assertEqual(_substitutions_in("import re\nre.sub(r'x', 'y', text)\n", guards=True), [])


if __name__ == "__main__":
    unittest.main(verbosity=2)
