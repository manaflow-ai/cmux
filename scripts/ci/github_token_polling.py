#!/usr/bin/env python3
"""Find workflow steps that poll the GitHub API with the workflow's own GITHUB_TOKEN.

Every workflow in the repository shares one GITHUB_TOKEN budget an hour. A step
that sleeps in a loop and calls the API on each pass (a waiter, a coalescer)
spends that budget for as long as it waits; on 2026-10-25 and 2026-10-26 such
loops helped run it out, and nightly promotion, CLA and publish steps failed
with "API rate limit exceeded for installation".

A step polls when one loop in its script both sleeps and calls the API, the
script's own functions the loop calls counted (transitively), and the token
those calls use is github.token. Each language is read by its own rules:

- shell (a `run:` step): quotes, comments and heredoc bodies are not code;
  `for`/`while`/`until` end at their matching `done`, functions at their
  matching `}`. Each loop's and function's commands are read by the shared
  reader, tests/shell_invocations.py (may_run_nested): through wrappers
  (`env`, `timeout`, `command`, `nice` ...), a path (`/usr/bin/gh`), a shell's
  -c text, eval and substitutions. Content it cannot read (a script at a path
  held in a variable, a sourced file, eval of a variable) may call the API and
  may sleep: what it cannot classify is refused, never allowed. A helper counts
  only when it is run as a command.
  A heredoc fed to python or node is read as that language.
- Python (`shell: python`, or a heredoc fed to python): parsed with `ast`.
- JavaScript (actions/github-script, or a heredoc fed to node or bun): strings
  and comments are blanked, loops and functions end at their matching brace,
  and a helper counts only when it is called (`name(`, not `.name(`).

Token: gh prefers GH_TOKEN, so a non-empty GH_TOKEN the step sees (the step's
env first, then the job's, then the workflow's) decides for gh; an unset or
empty one falls back to GITHUB_TOKEN. A script that names $GITHUB_TOKEN itself
(curl, urllib) is judged by GITHUB_TOKEN too. Either counts when it carries
`github.token` or `secrets.GITHUB_TOKEN`. A github-script step counts unless
its `github-token:` is something else.

API calls: `gh <verb>`, and curl to api.github.com or to a variable that holds
the API URL: GITHUB_API_URL, an env value (step, job or workflow) that carries
`github.api_url` or api.github.com, or a shell assignment of either.

Scripts in the repository: a loop that runs a script file (`scripts/x.sh`,
`./scripts/x.sh`, `bash|sh|python3|node|bun scripts/x`) takes on the script's
API calls and sleeps, and that script's own scripts' in turn. A script the step
runs anywhere is also read for its own polling loops, judged by the step's
token. A script run through a variable (`$SCRIPT`) is not followed.

Not caught: Python `requests` or `http.client`, an argv built as `["gh"] + args`, JavaScript
class methods, a loop inside a shell's -c text or an eval (its commands are read, its loop is not),
and script paths held in variables. No workflow polls through these
today; a reviewer catches a new one.
"""

from __future__ import annotations

import ast
from collections import deque
from functools import lru_cache
import re
import sys
from pathlib import Path
from typing import Iterable, Iterator

import yaml

# The one shell reader the CI guards share (quoting, wrappers, shells' -c text, eval, substitutions).
sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "tests"))
from shell_invocations import may_run_nested  # noqa: E402
sys.path.insert(0, str(Path(__file__).resolve().parent))
import gh_expressions  # noqa: E402  (finds each ${{ }}: a regex cuts at a }} in a string)

_OWN_TOKEN_REFERENCE = re.compile(r"\b(github\.token|secrets\.GITHUB_TOKEN)\b", re.IGNORECASE)


class _OwnToken:
    """`github.token` or `secrets.GITHUB_TOKEN` (any case, as GitHub reads contexts) inside some `${{ }}` of a value.
    gh_expressions finds each expression: `[^}]*` stopped at a `}` in a string literal
    (`${{ format('{0}}}', github.token) }}`), so the token after it was missed. A `${{` that never ends counts as
    the token, so a step is judged rather than passed."""

    def search(self, text: str) -> bool:
        if "${{" not in text:
            return False
        try:
            found = gh_expressions.contents(text)
        except gh_expressions.Unterminated:
            return True
        return any(_OWN_TOKEN_REFERENCE.search(expression) for expression in found)


OWN_TOKEN = _OwnToken()
SHELL_API = re.compile(r"^(gh)$")
GH_VERBS = {"api", "run", "pr", "issue", "release", "workflow", "label", "search", "cache"}
API_TEXT = re.compile(r"api\.github\.com")
API_URL_VALUE = re.compile(r"github\.api_url|api\.github\.com|\$\{?GITHUB_API_URL\b")
# Workflows sometimes check out the main-branch copy of a helper under a
# tooling directory before running it. Keep following that helper for token
# accounting while resolving it against the repository root.
SCRIPT_PATH = re.compile(r"^(?:\./)?(?:\.tick-tooling/)?((?:scripts|\.github)/[\w./-]+\.(?:sh|bash|py|js|mjs|cjs|ts))$")
INTERPRETERS = {"bash", "sh", "python", "python3", "node", "bun", "ruby", "source", "."}
SEPARATORS = {";", "&&", "||", "|", "(", "$(", "{", "then", "else", "elif", "do", "!", "`", "&", "if", "while",
              "until", "time"}
_API_HELPERS = ("gh_json", "gh_api", "gh_run", "gh_items")
_NAMES_GITHUB_TOKEN_RE = re.compile(r"\$\{?GITHUB_TOKEN\b|environ(?:\.get\(|\[)\s*['\"]GITHUB_TOKEN")
_HEREDOC_OP_RE = re.compile(r"<<(-?)\s*(['\"]?)([A-Za-z_][\w]*)\2")
_ASSIGN_WORD_RE = re.compile(r"[A-Za-z_]\w*=.*")
_FUNC_NAME_RE = re.compile(r"[A-Za-z_][\w-]*")
_API_URL_ASSIGN_RE = re.compile(r"(?m)(?:^|[\s;(])(?:local\s+|export\s+|readonly\s+)?([A-Za-z_]\w*)=(\S+)")
_HEREDOC_PROG_RE = re.compile(r"(?m)^[^\n#]*\b(python3?|node|bun)\b[^\n]*<<(-?)\s*(['\"]?)([A-Za-z_]\w*)\3[^\n]*\n")


# ------------------------------------------------------------------ token

def scope_value(name: str, step: dict, job: dict, workflow: dict) -> str | None:
    """The innermost value of an env name the step sees (step, then job, then workflow), or None."""
    for scope in (step.get("env") or {}, job.get("env") or {}, workflow.get("env") or {}):
        if name in scope:
            return str(scope[name] if scope[name] is not None else "")
    return None


_YAML_LOADER = getattr(yaml, "CSafeLoader", yaml.SafeLoader)
_ORIG_YAML_SAFE_LOAD = yaml.safe_load


def load_yaml(text: str) -> dict:
    """Parse workflow YAML via libyaml CSafeLoader when available (falling back to yaml.safe_load if patched)."""
    if yaml.safe_load is not _ORIG_YAML_SAFE_LOAD:
        return yaml.safe_load(text) or {}
    return yaml.load(text, Loader=_YAML_LOADER) or {}


def env_can_use_own_token(step: dict, job: dict, workflow: dict) -> bool:
    """Fast check independent of script text: False implies calls_with_own_token() is False for every script."""
    gh_token = scope_value("GH_TOKEN", step, job, workflow)
    github_token = scope_value("GITHUB_TOKEN", step, job, workflow) or ""
    gh_uses = gh_token if gh_token and gh_token.strip() else github_token
    return OWN_TOKEN.search(gh_uses) or OWN_TOKEN.search(github_token)


def calls_with_own_token(step: dict, job: dict, workflow: dict, script: str = "") -> bool:
    """Whether the step's API calls can use github.token (see the module docstring)."""
    gh_token = scope_value("GH_TOKEN", step, job, workflow)
    github_token = scope_value("GITHUB_TOKEN", step, job, workflow) or ""
    gh_uses = gh_token if gh_token and gh_token.strip() else github_token
    if OWN_TOKEN.search(gh_uses):
        return True
    names_it = _NAMES_GITHUB_TOKEN_RE.search(script)
    return bool(names_it and OWN_TOKEN.search(github_token))


# ------------------------------------------------------------------ shell

def shell_words(text: str) -> list[tuple[str, int]]:
    """The shell's words and operators with their offsets: quoted text joins its word but is not a
    keyword, comments and heredoc bodies are dropped, and `$(` opens a nested command."""
    # Repeated consumers (script paths, API/sleep checks, loop parsing) often
    # lex the identical text. Keep the cached tokens immutable and preserve
    # this public function's fresh-list contract.
    return list(_cached_shell_words(text))


@lru_cache(maxsize=4096)
def _cached_shell_words(text: str) -> tuple[tuple[str, int], ...]:
    return tuple(_shell_words(text, 0, substitution=False)[0])


def _shell_words(text: str, i: int, *, substitution: bool) -> tuple[list[tuple[str, int]], int]:
    """Read from i until the matching substitution close or end of input, keeping absolute offsets."""
    words: list[tuple[str, int]] = []
    n = len(text)
    depth = 0
    current, start, quoted = "", -1, False
    pending_heredocs: list[tuple[str, bool, int]] = []

    def flush() -> None:
        nonlocal current, start, quoted
        if start >= 0:
            words.append(("\0" + current if quoted else current, start))
        current, start, quoted = "", -1, False

    while i < n:
        c = text[i]
        if c == "\n":
            flush()
            words.append((";", i))
            i += 1
            for delimiter, strip, index in pending_heredocs:
                end = text.find("\n", i)
                body: list[str] = []
                while True:
                    line_end = n if end < 0 else end
                    line = text[i:line_end]
                    i = line_end + 1
                    if (line.lstrip("\t") if strip else line) == delimiter or line_end >= n:
                        break
                    body.append(line)
                    end = text.find("\n", i)
                word, offset = words[index]
                words[index] = (word + "\0" + "\n".join(body), offset)
            pending_heredocs = []
            continue
        if c in " \t":
            flush()
            i += 1
            continue
        if c == "#" and start < 0:
            while i < n and text[i] != "\n":
                i += 1
            continue
        if c == "\\" and i + 1 < n:
            if start < 0:
                start = i
            current += text[i + 1] if text[i + 1] != "\n" else ""
            i += 2
            continue
        if c == "'":
            end = text.find("'", i + 1)
            end = n if end < 0 else end
            if start < 0:
                start = i
            current, quoted, i = current + text[i + 1:end], True, end + 1
            continue
        if c == '"':
            j = literal = i + 1
            pieces = []
            while j < n and text[j] != '"':
                if text[j] == "\\":
                    j += 2
                elif text[j] == "$" and j + 1 < n and text[j + 1] == "(":
                    pieces.append(text[literal:j])
                    nested, close = _shell_words(text, j + 2, substitution=True)
                    words.extend(nested)
                    words.append((";", close))
                    j = literal = close + 1
                else:
                    j += 1
            pieces.append(text[literal:j])
            if start < 0:
                start = i
            current, quoted, i = current + "".join(pieces), True, j + 1
            continue
        if c == "<":
            if text.startswith("<<<", i):
                # Consume the entire here-string operator so its last two characters cannot open a heredoc.
                flush()
                words.append(("<<<", i))
                i += 3
                continue
            if text.startswith("<<", i):
                flush()
                m = _HEREDOC_OP_RE.match(text, i)
                if m:
                    pending_heredocs.append((m.group(3), m.group(1) == "-", len(words)))
                    words.append(("<<" + m.group(3), i))
                    i = m.end()
                    continue
        if c in "$&|;()`{}":
            matched_op = False
            for op in ("$(", "&&", "||", ";;", ";", "|", "(", ")", "`", "&", "{", "}"):
                if text.startswith(op, i) and (op not in "{}" or start < 0 and (i + 1 >= n or text[i + 1] in " \t\n;")):
                    flush()
                    if substitution:
                        if op == ")" and depth == 0:
                            return words, i
                        if op in ("$(", "("):
                            depth += 1
                        elif op == ")":
                            depth -= 1
                    words.append((op, i))
                    i += len(op)
                    matched_op = True
                    break
            if matched_op:
                continue
        if start < 0:
            start = i
        current += c
        i += 1
    flush()
    return words, n


def command_positions(words: list[tuple[str, int]]) -> list[bool]:
    """Whether each word starts a command."""
    out, expect = [], True
    for word, _ in words:
        out.append(expect and not word.startswith("\0"))
        expect = word in SEPARATORS or (expect and "=" in word and _ASSIGN_WORD_RE.fullmatch(word) is not None)
    return out


def shell_blocks(words: list[tuple[str, int]], text: str = "") -> tuple[list[tuple[list[str], str]],
                                                                       dict[str, tuple[list[str], str]]]:
    """(each loop's words and source text, each function's words and source text) from a shell word list. The
    words feed heredoc_effects; the text is what tests/shell_invocations.py reads for the commands."""
    starts = command_positions(words)
    plain = [w.lstrip("\0") if not w.startswith("\0") else w for w, _ in words]
    offsets = [offset for _, offset in words]

    def span(begin: int, end: int) -> str:
        last = end - 1
        stop = offsets[last] + len(plain[last]) if 0 <= last < len(plain) and end <= len(plain) else len(text)
        return text[offsets[begin]:stop] if text else ""

    loops: list[tuple[list[str], str]] = []
    functions: dict[str, tuple[list[str], str]] = {}
    for index, word in enumerate(plain):
        if starts[index] and word in ("for", "while", "until"):
            depth, end, closed = 0, len(plain), False
            for j in range(index + 1, len(plain)):
                if starts[j] and plain[j] == "do":
                    depth += 1
                elif starts[j] and plain[j] == "done":
                    depth -= 1
                    if depth <= 0:
                        end, closed = j + 1, True
                        break
            loops.append((plain[index:end], span(index, end) if closed else text[offsets[index]:]))
        name = None
        if starts[index] and word == "function" and index + 1 < len(plain):
            name = plain[index + 1].removesuffix("()")
        elif starts[index] and index + 2 < len(plain) and plain[index + 1] == "(" and plain[index + 2] == ")":
            name = word
        elif starts[index] and word.endswith("()") and len(word) > 2:
            name = word[:-2]
        if name and _FUNC_NAME_RE.fullmatch(name):
            j = index + 1
            while j < len(plain) and plain[j] != "{":
                j += 1
            depth, end, closed = 0, len(plain), False
            for k in range(j, len(plain)):
                if plain[k] == "{":
                    depth += 1
                elif plain[k] == "}":
                    depth -= 1
                    if depth == 0:
                        end, closed = k + 1, True
                        break
            body = (span(j, end) if closed else text[offsets[j]:]) if j < len(plain) else ""
            functions[name] = (plain[j:end], body)
    return loops, functions


def _runs(text: str) -> list[list[str]]:
    """Every command the shell TEXT may run, program first (tests/shell_invocations.py may_run_nested): through
    wrappers (`env`, `timeout`, `command`, `nice`, `sudo` ...), a path (`/usr/bin/gh`), a shell's -c text, eval and
    substitutions. [] stands for content the reader cannot read, which may run anything."""
    return [list(words) for words in _cached_runs(text)]


@lru_cache(maxsize=4096)
def _cached_runs(text: str) -> tuple[tuple[str, ...], ...]:
    # API, sleep, helper and script-path queries parse the same source. Cache
    # commands only: callers still decide with their own environment and URL names.
    return tuple(tuple(words) for words in may_run_nested(text))


def _program(word: str) -> str:
    return word.rsplit("/", 1)[-1]


def shell_calls(text: str, names: Iterable[str]) -> set[str]:
    """The NAMES (the script's own functions) the text runs as a command."""
    wanted = set(names)
    return {words[0] for words in _cached_runs(text) if words and words[0] in wanted}


def shell_sleeps(text: str) -> bool:
    """Whether the shell TEXT may sleep: a `sleep` command, or content the reader cannot read (fail closed)."""
    return any(not words or _program(words[0]) == "sleep" for words in _cached_runs(text))


@lru_cache(maxsize=512)
def _cached_api_url_pattern(alternatives: tuple[str, ...]) -> re.Pattern[str]:
    return re.compile(r"api\.github\.com|\$\{?(?:" + "|".join(map(re.escape, alternatives)) + r")\b")


_DEFAULT_API_URL_PATTERN = _cached_api_url_pattern(("GITHUB_API_URL",))


def api_url_pattern(names: Iterable[str]) -> re.Pattern[str]:
    """Text naming the API: api.github.com, or $NAME / ${NAME} for a variable holding its URL."""
    if not names:
        return _DEFAULT_API_URL_PATTERN
    alternatives = tuple(sorted({"GITHUB_API_URL", *names}))
    return _cached_api_url_pattern(alternatives)


def api_url_names(script: str, scopes: Iterable[dict] = ()) -> set[str]:
    """Variables that hold the API URL: env values (any scope given) and shell assignments in the script."""
    names = {"GITHUB_API_URL"}
    for scope in scopes:
        for name, value in (scope or {}).items():
            if API_URL_VALUE.search(str(value or "")):
                names.add(str(name))
    if not script or "=" not in script:
        return names
    assigns = _API_URL_ASSIGN_RE.findall(script)
    if not assigns:
        return names
    changed = True
    while changed:
        changed = False
        url = api_url_pattern(names)
        for var_name, rhs in assigns:
            if var_name not in names and (API_URL_VALUE.search(rhs) or url.search(rhs)):
                names.add(var_name)
                changed = True
    return names


def shell_api(text: str, api_url: re.Pattern[str] = API_TEXT) -> bool:
    """Whether the shell TEXT may call the API: `gh <verb>` (an option before the verb, or a verb only known at
    run time, counts), curl with an argument naming the API URL, or content the reader cannot read."""
    for words in _cached_runs(text):
        if not words:
            return True
        name = _program(words[0])
        if name == "gh" and len(words) > 1 and (words[1] in GH_VERBS or words[1].startswith("-") or "$" in words[1]):
            return True
        if name == "curl" and any(api_url.search(word) for word in words[1:]):
            return True
    return False


def heredoc_effects(block: list[str]) -> tuple[bool, bool]:
    """Whether a Python, node or bun heredoc fed by a command in the block calls the API, and whether one sleeps."""
    if not any(w.startswith("<<") and "\0" in w for w in block):
        return False, False
    starts = command_positions([(w, 0) for w in block])
    calls = sleeps = False
    command = ""
    for word, start in zip(block, starts):
        if start:
            command = word.lstrip("\0")
        if not (word.startswith("<<") and "\0" in word):
            continue
        body = word.split("\0", 1)[1]
        name = command.rsplit("/", 1)[-1]
        if name.startswith("python"):
            c, z, _ = python_effects(body)
        elif name in ("node", "bun"):
            code = js_code(body)
            c, z = bool(JS_API.search(code)), bool(JS_SLEEP.search(code))
        else:
            continue
        calls, sleeps = calls or c, sleeps or z
    return calls, sleeps


def script_paths(text: str) -> list[str]:
    """Repository script files the shell TEXT may run: as the program, or as an interpreter's first operand."""
    found = []
    for words in _cached_runs(text):
        if not words:
            continue
        candidates = [words[0]]
        if _program(words[0]) in INTERPRETERS:
            candidates = [w for w in words[1:4] if not w.startswith("-")][:1]
        # A script that runs the command its operands name (`bash scripts/create-dmg-kit.sh run bash X.sh`): X.sh too.
        for i, word in enumerate(words[1:], 1):
            if _program(word) in INTERPRETERS - {"source", "."}:
                candidates += [w for w in words[i + 1:i + 4] if not w.startswith("-")][:1]
        for candidate in candidates:
            match = SCRIPT_PATH.match(candidate)
            if match and match.group(1) not in found:
                found.append(match.group(1))
    return found


_NON_SHELL_SCRIPT_EXTS = (".py", ".js", ".mjs", ".cjs", ".ts")


class Scripts:
    """Reads repository scripts once and says whether each (with the scripts it runs) calls the API or sleeps."""

    def __init__(self, root: Path | None) -> None:
        self.root = root
        self.cache: dict[tuple[str, frozenset[str]], tuple[bool, bool, list[str], str]] = {}
        self._shell_base: dict[str, tuple[str, set[str], bool, bool, list[str]]] = {}
        self._closure_cache: dict[tuple[str, ...], tuple[str, ...]] = {}

    def read(self, path: str, names: Iterable[str] = ()) -> tuple[bool, bool, list[str], str]:
        """(calls the API, sleeps, scripts it runs, text) for one file, without following those scripts.

        `names` are the variables the caller's environment sets to the API URL (api_url_names)."""
        if path.endswith(_NON_SHELL_SCRIPT_EXTS):
            names_key: frozenset[str] = frozenset()
        else:
            names_key = frozenset(n for n in names if n != "GITHUB_API_URL")
        key = (path, names_key)
        if key in self.cache:
            return self.cache[key]
        if not path.endswith(_NON_SHELL_SCRIPT_EXTS) and path in self._shell_base:
            text, base_names, here_calls, sleeps, runs = self._shell_base[path]
            url = api_url_pattern(base_names | names_key if names_key else base_names)
            calls = shell_api(text, url) or here_calls
            self.cache[key] = (calls, sleeps, runs, text)
            return self.cache[key]
        file = self.root / path if self.root else None
        if not file or not file.is_file():
            self.cache[key] = (False, False, [], "")
            return self.cache[key]
        text = file.read_text(encoding="utf-8", errors="replace")
        if path.endswith(".py"):
            calls, sleeps, runs = python_effects(text)
        elif path.endswith((".js", ".mjs", ".cjs", ".ts")):
            code = js_code(text)
            calls, sleeps, runs = bool(JS_API.search(code)), bool(JS_SLEEP.search(code)), []
        else:
            base_names = api_url_names(text)
            if "<<" in text:
                words = [w.lstrip("\0") if not w.startswith("\0") else w for w, _ in shell_words(text)]
                here_calls, here_sleeps = heredoc_effects(words)
            else:
                here_calls = here_sleeps = False
            url = api_url_pattern(base_names | names_key if names_key else base_names)
            calls = shell_api(text, url) or here_calls
            sleeps, runs = shell_sleeps(text) or here_sleeps, script_paths(text)
            self._shell_base[path] = (text, base_names, here_calls, sleeps, runs)
        self.cache[key] = (calls, sleeps, runs, text)
        return self.cache[key]

    def effects(self, paths: Iterable[str], names: Iterable[str] = ()) -> tuple[bool, bool]:
        """Whether running these scripts calls the API, and whether it sleeps, scripts they run included."""
        todo = list(paths)
        if not todo:
            return False, False
        calls = sleeps = False
        seen: set[str] = set()
        while todo:
            path = todo.pop()
            if path in seen:
                continue
            seen.add(path)
            c, z, runs, _ = self.read(path, names)
            calls, sleeps = calls or c, sleeps or z
            todo.extend(runs)
        return calls, sleeps

    def closure(self, paths: Iterable[str]) -> list[str]:
        """These scripts and every repository script they run, in the order first seen."""
        key = tuple(paths)
        if not key:
            return []
        cached = self._closure_cache.get(key)
        if cached is not None:
            return list(cached)
        seen: list[str] = []
        seen_set: set[str] = set()
        todo = deque(key)
        while todo:
            path = todo.popleft()
            if path in seen_set:
                continue
            seen_set.add(path)
            seen.append(path)
            todo.extend(self.read(path)[2])
        self._closure_cache[key] = tuple(seen)
        return seen


_SKIP_AST_TYPES = frozenset({
    int, str, type(None), bool, bytes, float, complex,
    ast.Load, ast.Store, ast.Del, ast.Name, ast.Constant,
    ast.Pass, ast.Break, ast.Continue, ast.Global, ast.Nonlocal, ast.alias,
    ast.Import, ast.ImportFrom,
    ast.Add, ast.Sub, ast.Mult, ast.Div, ast.Mod, ast.Pow, ast.LShift, ast.RShift,
    ast.BitOr, ast.BitXor, ast.BitAnd, ast.FloorDiv, ast.MatMult,
    ast.And, ast.Or, ast.Invert, ast.Not, ast.UAdd, ast.USub,
    ast.Eq, ast.NotEq, ast.Lt, ast.LtE, ast.Gt, ast.GtE, ast.Is, ast.IsNot, ast.In, ast.NotIn,
})


@lru_cache(maxsize=2048)
def _python_analysis(text: str) -> tuple[bool, bool, tuple[str, ...], bool]:
    """Single-pass AST scan: (calls_api, sleeps, scripts_run, alias_calls_api)."""
    try:
        tree = ast.parse(text)
    except SyntaxError:
        return False, False, (), False
    calls = sleeps = alias_api = False
    runs: list[str] = []
    skip = _SKIP_AST_TYPES
    _Call = ast.Call
    _List = ast.List
    _Constant = ast.Constant
    _FunctionDef = ast.FunctionDef
    _AsyncFunctionDef = ast.AsyncFunctionDef
    _Lambda = ast.Lambda
    _Assign = ast.Assign
    _AST = ast.AST
    queue: list[ast.AST] = [tree]
    idx = 0
    while idx < len(queue):
        node = queue[idx]
        idx += 1
        t = type(node)
        if t is _Call:
            if not calls and python_call_is_api(node):
                calls = True
            if not sleeps and dotted(node.func).split(".")[-1] == "sleep":
                sleeps = True
            for arg in node.args:
                if type(arg) is _List:
                    for element in arg.elts[:3]:
                        if type(element) is _Constant and type(element.value) is str:
                            match = SCRIPT_PATH.match(element.value)
                            if match:
                                runs.append(match.group(1))
        elif not alias_api:
            if t is _FunctionDef or t is _AsyncFunctionDef or t is _Lambda:
                args = node.args
                for default in args.defaults:
                    target = dotted(default)
                    if target and (python_http_call(target) or target.split(".")[-1] in _API_HELPERS):
                        alias_api = True
                        break
                if not alias_api:
                    for default in args.kw_defaults:
                        if default is not None:
                            target = dotted(default)
                            if target and (python_http_call(target) or target.split(".")[-1] in _API_HELPERS):
                                alias_api = True
                                break
            elif t is _Assign:
                target = dotted(node.value)
                if target and (python_http_call(target) or target.split(".")[-1] in _API_HELPERS):
                    if any(dotted(tgt).split(".")[-1] for tgt in node.targets):
                        alias_api = True
        for value in node.__dict__.values():
            vt = type(value)
            if vt in skip:
                continue
            if vt is list:
                for item in value:
                    if type(item) not in skip and isinstance(item, _AST):
                        queue.append(item)
            elif isinstance(value, _AST):
                queue.append(value)
    return calls, sleeps, tuple(runs), alias_api


def python_effects(text: str) -> tuple[bool, bool, list[str]]:
    """(calls the API, sleeps, scripts it runs) anywhere in a Python file."""
    calls, sleeps, runs, _ = _python_analysis(text)
    return calls, sleeps, list(runs)


def heredoc_programs(text: str) -> Iterator[tuple[str, str]]:
    """(language, body) of each heredoc fed to python, node or bun."""
    if "<<" not in text:
        return
    for match in _HEREDOC_PROG_RE.finditer(text):
        language = "python" if match.group(1).startswith("python") else "js"
        delimiter, strip = match.group(4), match.group(2) == "-"
        body = []
        for line in text[match.end():].split("\n"):
            if (line.lstrip("\t") if strip else line).strip() == delimiter:
                break
            body.append(line)
        yield language, "\n".join(body)


def shell_polls(text: str, env_scopes: Iterable[dict] = (), scripts: Scripts | None = None) -> str | None:
    words = shell_words(text)
    loops, functions = shell_blocks(words, text)
    if loops:
        env_scopes = list(env_scopes)
        names = api_url_names(text, env_scopes)
        url = api_url_pattern(names)
        scripts = scripts or Scripts(None)
        env_names = api_url_names("", env_scopes)
        for loop in loops:
            seen, todo, calls_api, sleeps = set(), [loop], False, False
            while todo:
                block, body = todo.pop()
                calls_api = calls_api or shell_api(body, url)
                sleeps = sleeps or shell_sleeps(body)
                script_calls, script_sleeps = scripts.effects(script_paths(body), env_names)
                here_calls, here_sleeps = heredoc_effects(block)
                calls_api = calls_api or script_calls or here_calls
                sleeps = sleeps or script_sleeps or here_sleeps
                for name in shell_calls(body, functions) - seen:
                    seen.add(name)
                    todo.append(functions[name])
            if calls_api and sleeps:
                return " ".join(loop[0][:6])
    for language, body in heredoc_programs(text):
        found = python_polls(body) if language == "python" else js_polls(body)
        if found:
            return found
    return None


# ------------------------------------------------------------------ Python

def dotted(node: ast.AST) -> str:
    if isinstance(node, ast.Name):
        return node.id
    if isinstance(node, ast.Attribute):
        return f"{dotted(node.value)}.{node.attr}"
    return ""


def python_http_call(name: str) -> bool:
    """Whether a dotted callable name makes an HTTP call: urlopen, or deadline_http.request or .stream (a
    download read as it comes), the transport scripts/ci calls instead of urlopen
    (tests/test_ci_no_bare_urlopen.py)."""
    if name.endswith("urlopen"):
        return True
    return any(name == f"deadline_http.{call}" or name.endswith(f".deadline_http.{call}")
               for call in ("request", "stream"))


def python_call_is_api(call: ast.Call) -> bool:
    name = dotted(call.func)
    if python_http_call(name) or name.split(".")[-1] in ("gh_json", "gh_api", "gh_run", "gh_items"):
        return True
    for arg in call.args:
        if isinstance(arg, ast.List) and len(arg.elts) >= 2 and isinstance(arg.elts[0], ast.Constant) \
                and arg.elts[0].value == "gh":
            verb = arg.elts[1]
            # ["gh", "api", ...] names its verb; ["gh", *args] (a wrapper) may run any of them.
            if not isinstance(verb, ast.Constant) or verb.value in GH_VERBS:
                return True
        if isinstance(arg, ast.Constant) and isinstance(arg.value, str) and API_TEXT.search(arg.value):
            return True
    return False


def python_aliases(tree: ast.AST) -> dict[str, set[str]]:
    """Names bound to another callable: a parameter's default (`opener=urllib.request.urlopen`,
    `api=http_api`) or an assignment (`fetch = urlopen`), name -> the dotted targets."""
    aliases: dict[str, set[str]] = {}
    for node in ast.walk(tree):
        if isinstance(node, (ast.FunctionDef, ast.AsyncFunctionDef, ast.Lambda)):
            args = node.args
            positional = args.posonlyargs + args.args
            for arg, default in zip(positional[len(positional) - len(args.defaults):], args.defaults):
                if dotted(default):
                    aliases.setdefault(arg.arg, set()).add(dotted(default))
            for arg, default in zip(args.kwonlyargs, args.kw_defaults):
                if default is not None and dotted(default):
                    aliases.setdefault(arg.arg, set()).add(dotted(default))
        elif isinstance(node, ast.Assign) and dotted(node.value):
            for target in node.targets:
                name = dotted(target).split(".")[-1]
                if name:
                    aliases.setdefault(name, set()).add(dotted(node.value))
    return aliases


@lru_cache(maxsize=2048)
def python_polls(text: str) -> str | None:
    """The first line of a loop that sleeps and calls the API, following the file's own functions:
    module functions called by name, methods called as an attribute (`self.jobs()`, `api.jobs()`),
    and callables bound to a name by a parameter default or an assignment."""
    if "sleep" not in text or ("for" not in text and "while" not in text):
        return None
    calls, has_sleep, _, alias_api = _python_analysis(text)
    if not has_sleep or not (calls or alias_api):
        return None
    try:
        tree = ast.parse(text)
    except SyntaxError:
        return None
    defs = (ast.FunctionDef, ast.AsyncFunctionDef)
    functions = {node.name: node for node in tree.body if isinstance(node, defs)}
    methods: dict[str, list[ast.AST]] = {}
    aliases: dict[str, set[str]] = {}
    loops: list[ast.AST] = []
    skip = _SKIP_AST_TYPES
    _AST = ast.AST
    queue: list[ast.AST] = [tree]
    idx = 0
    while idx < len(queue):
        node = queue[idx]
        idx += 1
        t = type(node)
        if t is ast.ClassDef:
            for child in node.body:
                if isinstance(child, defs):
                    methods.setdefault(child.name, []).append(child)
        if t is ast.FunctionDef or t is ast.AsyncFunctionDef or t is ast.Lambda:
            args = node.args
            positional = args.posonlyargs + args.args
            for arg, default in zip(positional[len(positional) - len(args.defaults):], args.defaults):
                target = dotted(default)
                if target:
                    aliases.setdefault(arg.arg, set()).add(target)
            for arg, default in zip(args.kwonlyargs, args.kw_defaults):
                if default is not None:
                    target = dotted(default)
                    if target:
                        aliases.setdefault(arg.arg, set()).add(target)
        elif t is ast.Assign:
            target = dotted(node.value)
            if target:
                for tgt in node.targets:
                    name = dotted(tgt).split(".")[-1]
                    if name:
                        aliases.setdefault(name, set()).add(target)
        if t is ast.For or t is ast.While or t is ast.AsyncFor:
            loops.append(node)
        for value in node.__dict__.values():
            vt = type(value)
            if vt in skip:
                continue
            if vt is list:
                for item in value:
                    if type(item) not in skip and isinstance(item, _AST):
                        queue.append(item)
            elif isinstance(value, _AST):
                queue.append(value)

    if not loops:
        return None

    def resolve(call: ast.Call) -> tuple[bool, list[ast.AST]]:
        """Whether the call reaches the API through an alias, and the file's functions it may run."""
        name = dotted(call.func)
        last = name.split(".")[-1]
        api, bodies = False, []
        if isinstance(call.func, ast.Name) and name in functions:
            bodies.append(functions[name])
        if isinstance(call.func, ast.Attribute):
            bodies += methods.get(last, [])
        for target in aliases.get(last, ()):
            short = target.split(".")[-1]
            api = api or python_http_call(target) or short in _API_HELPERS
            if short in functions:
                bodies.append(functions[short])
            bodies += methods.get(short, [])
        return api, bodies

    body_calls_cache: dict[int, list[ast.Call]] = {}

    def body_calls(root: ast.AST) -> list[ast.Call]:
        key = id(root)
        cached = body_calls_cache.get(key)
        if cached is not None:
            return cached
        found: list[ast.Call] = []
        q: list[ast.AST] = [root]
        pos = 0
        _Call = ast.Call
        while pos < len(q):
            cur = q[pos]
            pos += 1
            if type(cur) is _Call:
                found.append(cur)
            for value in cur.__dict__.values():
                vt = type(value)
                if vt in skip:
                    continue
                if vt is list:
                    for item in value:
                        if type(item) not in skip and isinstance(item, _AST):
                            q.append(item)
                elif isinstance(value, _AST):
                    q.append(value)
        body_calls_cache[key] = found
        return found

    for node in loops:
        seen: set[int] = set()
        todo, calls_api, sleeps = [node], False, False
        while todo:
            for call in body_calls(todo.pop()):
                name = dotted(call.func)
                sleeps = sleeps or name.split(".")[-1] == "sleep"
                via_alias, bodies = resolve(call)
                calls_api = calls_api or via_alias or python_call_is_api(call)
                for body in bodies:
                    if id(body) not in seen:
                        seen.add(id(body))
                        todo.append(body)
        if calls_api and sleeps:
            return ast.get_source_segment(text, node).splitlines()[0].strip()
    return None


# ------------------------------------------------------------------ JavaScript

@lru_cache(maxsize=1024)
def js_code(text: str) -> str:
    """The text with strings, template text and comments blanked (offsets kept); `${...}` stays code."""
    out, i, n = list(text), 0, len(text)
    while i < n:
        c = text[i]
        if text.startswith("//", i):
            while i < n and text[i] != "\n":
                out[i] = " "
                i += 1
            continue
        if text.startswith("/*", i):
            end = text.find("*/", i + 2)
            end = n if end < 0 else end + 2
            for k in range(i, end):
                out[k] = " " if text[k] != "\n" else "\n"
            i = end
            continue
        if c in "'\"`":
            j = i + 1
            while j < n and text[j] != c:
                if text[j] == "\\":
                    j += 2
                    continue
                if c == "`" and text.startswith("${", j):
                    depth, j = 1, j + 2
                    while j < n and depth:
                        depth += {"{": 1, "}": -1}.get(text[j], 0)
                        j += 1
                    continue
                if text[j] != "\n":
                    out[j] = " "
                j += 1
            i = j + 1
            continue
        i += 1
    return "".join(out)


def js_block(code: str, at: int) -> str:
    """From `at` to the brace that closes the first `{` after it (a one-statement body to its `;`)."""
    paren, j = 0, at
    while j < len(code):
        if code[j] == "(":
            paren += 1
        elif code[j] == ")":
            paren -= 1
            if paren == 0:
                break
        j += 1
    k = j + 1
    while k < len(code) and code[k] in " \t\n":
        k += 1
    if k < len(code) and code[k] == "{":
        depth = 0
        for m in range(k, len(code)):
            depth += {"{": 1, "}": -1}.get(code[m], 0)
            if depth == 0:
                return code[at:m + 1]
    end = code.find(";", k)
    return code[at:len(code) if end < 0 else end + 1]


JS_LOOP = re.compile(r"(?<![\w$.])(for|while)\s*\(")
JS_FUNCTION = re.compile(r"(?<![\w$.])(?:async\s+)?function\s*\*?\s*([A-Za-z_$][\w$]*)\s*\("
                         r"|(?<![\w$.])(?:const|let|var)\s+([A-Za-z_$][\w$]*)\s*=\s*(?:async\s*)?(?:\([^)]*\)|[A-Za-z_$][\w$]*)\s*=>")
JS_API = re.compile(r"(?<![\w$])github\.(rest|graphql|request|paginate)\b")
JS_SLEEP = re.compile(r"(?<![\w$.])(setTimeout|sleep)\s*\(")


def js_functions(code: str) -> dict[str, str]:
    found = {}
    for match in JS_FUNCTION.finditer(code):
        name = match.group(1) or match.group(2)
        start = match.start()
        if match.group(1):
            found[name] = js_block(code, code.index("(", match.end() - 1))
        else:
            arrow = code.index("=>", start) + 2
            k = arrow
            while k < len(code) and code[k] in " \t\n":
                k += 1
            if k < len(code) and code[k] == "{":
                depth = 0
                for m in range(k, len(code)):
                    depth += {"{": 1, "}": -1}.get(code[m], 0)
                    if depth == 0:
                        found[name] = code[start:m + 1]
                        break
            else:
                end = code.find("\n", k)
                found[name] = code[start:len(code) if end < 0 else end]
    return found


@lru_cache(maxsize=2048)
def js_polls(text: str) -> str | None:
    if "github." not in text or ("setTimeout" not in text and "sleep" not in text):
        return None
    if "for" not in text and "while" not in text:
        return None
    code = js_code(text)
    if not (JS_LOOP.search(code) and JS_API.search(code) and JS_SLEEP.search(code)):
        return None
    functions = js_functions(code)
    fn_pats = {name: re.compile(rf"(?<![\w$.]){re.escape(name)}\s*\(") for name in functions}
    for match in JS_LOOP.finditer(code):
        loop = js_block(code, code.index("(", match.start()))
        seen, todo, calls_api, sleeps = set(), [loop], False, False
        while todo:
            block = todo.pop()
            calls_api = calls_api or bool(JS_API.search(block))
            sleeps = sleeps or bool(JS_SLEEP.search(block))
            for name, pat in fn_pats.items():
                if name not in seen and name in block and pat.search(block):
                    seen.add(name)
                    todo.append(functions[name])
        if calls_api and sleeps:
            return text[match.start():].splitlines()[0].strip()
    return None


# ------------------------------------------------------------------ workflows

def step_polls(step: dict, job: dict, workflow: dict, scripts: Scripts | None = None) -> str | None:
    """The first line of the step's polling loop on github.token, else None."""
    scripts = scripts or Scripts(None)
    with_ = step.get("with") or {}
    if str(step.get("uses", "")).startswith("actions/github-script"):
        token = with_.get("github-token")
        if token is not None and not OWN_TOKEN.search(str(token)):
            return None
        return js_polls(str(with_.get("script", "")))
    script = str(step.get("run", "") or "")
    if not script:
        return None
    if not env_can_use_own_token(step, job, workflow):
        return None
    shell = str(step.get("shell") or (job.get("defaults") or {}).get("run", {}).get("shell") or "")
    runs = [] if shell.startswith("python") else scripts.closure(script_paths(script))
    every_text = script + "".join(scripts.read(path)[3] for path in runs)
    if not calls_with_own_token(step, job, workflow, every_text):
        return None
    if shell.startswith("python"):
        return python_polls(script)
    scopes = (step.get("env") or {}, job.get("env") or {}, workflow.get("env") or {})
    found = shell_polls(script, scopes, scripts)
    if found:
        return found
    for path in runs:
        text = scripts.read(path)[3]
        if path.endswith(".py"):
            found = python_polls(text)
        elif path.endswith((".js", ".mjs", ".cjs", ".ts")):
            found = js_polls(text)
        else:
            found = shell_polls(text, scopes, scripts)
        if found:
            return f"{path}: {found}"
    return None


def _workflow_may_poll_own_token(text: str) -> bool:
    """Sound raw-text prefilter before YAML parsing in polling_steps()."""
    lower = text.lower()
    if "github.token" in lower or "github_token" in lower or "github-script" in lower:
        return True
    # An unterminated ${{ in an env value counts as OWN_TOKEN (fail closed); also catch YAML escapes.
    if "${{" in text and text.count("${{") != text.count("}}"):
        return True
    if "\\x" in text or "\\u" in text or "\\U" in text:
        return True
    return False


def polling_steps(workflows: Path) -> dict[str, str]:
    found = {}
    scripts = Scripts(workflows.parent.parent)
    for path in sorted(workflows.glob("*.y*ml")):
        text = path.read_text(encoding="utf-8")
        if not _workflow_may_poll_own_token(text):
            continue
        workflow = load_yaml(text)
        for job in (workflow.get("jobs") or {}).values():
            for index, step in enumerate(job.get("steps") or []):
                line = step_polls(step, job, workflow, scripts)
                if line:
                    found[f"{path.name}: {step.get('name') or f'step {index + 1}'}"] = line
    return found
