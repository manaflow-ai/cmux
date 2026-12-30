#!/usr/bin/env python3
"""Fleet rule lints: three rulebook rules, checked over every tracked file.

  keychain  The fleet sudo password (keychain service manaflow-fleet-sudo) is read only by the fleet's own
            sudo tool, which lives outside this repository: nothing here reads or names that item. Every
            keychain read in a script, workflow or tool counts, whatever service it names (a variable or
            config can hold the fleet one), so each reader is listed with the item it reads. Swift sources are
            the app's own keychain items (SecItemCopyMatching on its own services) and are not counted; the
            fleet item may still not be read or named anywhere (test_fleet_sudo_item_read_only_...).
  pkill     No pkill, killall, or kill fed by a name lookup (`kill $(pgrep ...)`, `pgrep ... | xargs kill`): "Kill only processes you started ... track your own PIDs or process group and
            signal those. Never `pkill`/`killall`, or `kill` PIDs found by name or pattern": a pattern also
            matches another run's app, test or build on a shared machine.
  big-red   Nothing depends on the personal Linux workstation of that name: it is not infrastructure. Prose
            (*.md, docs/) is exempt, so a doc may say "never there"; workflows, scripts, tools, install paths
            and code are not (a test fixture using the name as sample data is listed with that reason).

tests/fleet-rule-allowlist.json lists, per rule, the files allowed to match, each with the exact number of
matches (occurrences, not lines) and a reason. The test fails when a file not on the list matches, when a file has more matches
than its entry allows (a new violation), when it has fewer (lower the count, so the list only shrinks), and
when an entry is stale or has no reason. Entries whose reason starts with "debt:" are known violations to fix.

In CI, FLEET_RULE_BASE (or the guard runner's CMUX_GUARDS_BASE_SHA) names the base commit: an entry added or
raised since that commit's allowlist fails unless its reason starts with "safe:", so debt never grows and a PR
cannot allowlist its own new violation as debt. A genuinely safe new use (a kill of a process group the script
started itself, say) is added with its "safe:" entry in the same PR, where the reviewer sees the allowlist diff
beside the code it covers.
"""

from __future__ import annotations

import ast
import functools
import json
import os
import re
import shutil
import subprocess
import unittest
from pathlib import Path

import sys
sys.path.insert(0, str(Path(__file__).resolve().parent))

ROOT = Path(__file__).resolve().parents[1]


def load_allowlist(path: Path):
    """tests/allowlist_json.py's load (it refuses a key given twice). Imported here, not when this module loads:
    other tooling imports this module for its constants, through sparse checkouts and trigger lists that do not
    name allowlist_json.py."""
    import allowlist_json

    return allowlist_json.load(path)


ALLOWLIST = Path(__file__).resolve().parent / "fleet-rule-allowlist.json"
SELF = {"tests/test_ci_fleet_rule_lints.py", "tests/fleet-rule-allowlist.json"}

KEYCHAIN_SERVICE = "manaflow-fleet-sudo"
KEYCHAIN_READ = re.compile(r"find-generic-password|SecItemCopyMatching|keyring\.get_password|get_generic_password")
# A kill whose PIDs a lookup supplies on the same command: `kill $(pgrep ...)`, `pgrep ... | xargs kill`.
PKILL_LOOKUP = re.compile(r"(?<![\w-])kill\b[^\n;|&]*\$\(\s*(?:pgrep|pidof)\b"
                          r"|(?<![\w-])(?:pgrep|pidof)\b[^\n;]*\|\s*xargs\b[^\n;|]*\bkill\b")
# `pkill [-SIG] -P PID` signals only the children of a PID the script holds: the
# rule's own advice (HOW["pkill"]), so it is not a kill by name.
PKILL_PARENT_ONLY = r"(?!(?:\s+-(?:[A-Z]+|\d+))*\s+-P\b)"
_PKILL_DIRECT = re.compile(r"(?<![\w-])(?:pkill(?![\w-])" + PKILL_PARENT_ONLY + r"|killall(?![\w-]))")
PKILL = re.compile(_PKILL_DIRECT.pattern + r"|" + PKILL_LOOKUP.pattern)
# big-red, big_red, BIG_RED, bigred, Big Red; not prose like "a big red build".
BIG_RED = re.compile(r"(?<![A-Za-z0-9])(?:(?i:big[-_]?red)|Big Red|BIG RED)(?![A-Za-z0-9])")


def tracked_files() -> list[str]:
    out = subprocess.run(["git", "-C", str(ROOT), "ls-files", "-z"], capture_output=True, check=True).stdout
    return [p for p in out.decode().split("\0") if p]


# Every rule needs one of these words in the file, so fixed-string git greps narrow the tracked files to the
# few that can match before any regex runs (a regex grep over this repository takes seconds, a full read minutes).
KEYCHAIN_CANDIDATE_WORDS = (
    "find-generic-password",
    "SecItemCopyMatching",
    "keyring.get_password",
    "get_generic_password",
    KEYCHAIN_SERVICE,
)
PKILL_CANDIDATE_WORDS = ("pkill", "killall", "pgrep", "pidof", "ps -a", "ps -A", "ps -e", "ps aux")
CANDIDATE_WORDS = (*PKILL_CANDIDATE_WORDS, "find-generic-password", "SecItemCopyMatching", "keyring",
                   "get_generic_password", "manaflow-fleet-sudo")
CANDIDATE_WORDS_ANY_CASE = ("big-red", "big_red", "bigred", "big red")


@functools.lru_cache(maxsize=1)
def _real_rg() -> str | None:
    """Return path to a working ripgrep binary (skipping non-ripgrep shims), or None."""
    rg = shutil.which("rg")
    if not rg:
        return None
    try:
        p = subprocess.run([rg, "--version"], capture_output=True, text=True, timeout=5)
    except (OSError, subprocess.TimeoutExpired):
        return None
    return rg if p.returncode == 0 and "ripgrep" in p.stdout.lower() else None


def _run_parallel_greps(specs: list[tuple[str, list[str]]]) -> dict[str, set[str]]:
    procs = [(key, subprocess.Popen(argv, stdout=subprocess.PIPE, stderr=subprocess.PIPE)) for key, argv in specs]
    results: dict[str, set[str]] = {key: set() for key, _ in specs}
    for key, proc in procs:
        out, err = proc.communicate()
        if proc.returncode not in (0, 1):
            raise RuntimeError(err.decode(errors="replace"))
        for rel in out.decode().split("\0"):
            if rel:
                if rel.startswith("./"):
                    rel = rel[2:]
                results[key].add(rel)
    return results


# Untracked cache/bytecode directories and atomic temp files written concurrently by sibling Python checks
# running in parallel in the same checkout (e.g. `cmux-doctor.py` writing `__pycache__/*.pyc.<pid>` and
# renaming it mid-walk, which otherwise makes `rg --no-ignore` exit 2 with ENOENT).
_RG_EXCLUDED_GLOBS = (
    "!.git",
    "!__pycache__",
    "!**/__pycache__/**",
    "!*.pyc",
    "!*.pyc.*",
    "!*.pyo",
    "!*.pyo.*",
    "!.pytest_cache",
    "!**/.pytest_cache/**",
    "!.mypy_cache",
    "!**/.mypy_cache/**",
    "!.ruff_cache",
    "!**/.ruff_cache/**",
)


def _rg_argv(
    rg: str,
    words: tuple[str, ...],
    *,
    submodules: tuple[str, ...] | list[str] = (),
    ignore_case: bool = False,
    skip_prose: bool = False,
) -> list[str]:
    argv = [rg, "--no-config", "--files-with-matches", "-0", "-F", "--no-ignore", "--hidden"]
    for glob in _RG_EXCLUDED_GLOBS:
        argv += ["--glob", glob]
    for sub in submodules:
        argv += ["--glob", f"!{sub}", "--glob", f"!{sub}/**"]
    if ignore_case:
        argv.append("-i")
    if skip_prose:
        for suffix in PROSE_SUFFIXES:
            argv += ["--glob", f"!*{suffix}"]
    for word in words:
        argv += ["-e", word]
    argv.append(".")
    return argv


@functools.lru_cache(maxsize=1)
def rule_candidates() -> dict[str, tuple[str, ...]]:
    """Per-rule candidate files, narrowed by parallel fixed-string scans.

    Uses ripgrep when installed (falling back to multi-threaded parallel git grep), skips prose extensions for
    the case-insensitive non-prose rule, and runs --cached git greps only when left_out() is non-empty (sparse
    checkouts). On a full CI checkout, left_out() is empty so the redundant --cached blob scans are skipped.
    """
    sparse = left_out()
    prose_git_excludes = ["--", ".", *(f":!*{suffix}" for suffix in PROSE_SUFFIXES)]
    threads = str(min(16, max(4, os.cpu_count() or 8)))
    any_case_rule = CANDIDATE_WORDS_ANY_CASE[0]
    rule_word_specs = (
        ("keychain", KEYCHAIN_CANDIDATE_WORDS, False, False),
        ("pkill", PKILL_CANDIDATE_WORDS, False, False),
        (any_case_rule, CANDIDATE_WORDS_ANY_CASE, True, True),
    )

    found: dict[str, set[str]] = {"keychain": set(), "pkill": set(), any_case_rule: set()}
    rg = _real_rg()
    rg_ok = False
    if rg:
        # Read tracked regular paths and gitlink/submodule roots (mode 160000) in one ls-files call so rg never
        # recurses into submodules (matching git grep) and untracked/gitlink paths are never returned.
        stage_proc = subprocess.run(["git", "-C", str(ROOT), "ls-files", "-s", "-z"], capture_output=True)
        if stage_proc.returncode != 0:
            raise RuntimeError(stage_proc.stderr.decode(errors="replace"))
        tracked_set: set[str] = set()
        submodules: list[str] = []
        for entry in stage_proc.stdout.decode().split("\0"):
            if not entry:
                continue
            meta, sep, rel = entry.partition("\t")
            if not sep or not rel:
                continue
            if meta.startswith("160000 "):
                submodules.append(rel)
            elif meta.startswith("100"):
                tracked_set.add(rel)
        rg_specs = [
            (name, _rg_argv(rg, words, submodules=submodules, ignore_case=ignore_case, skip_prose=skip_prose))
            for name, words, ignore_case, skip_prose in rule_word_specs
        ]
        rg_procs = [(name, subprocess.Popen(argv, cwd=str(ROOT), stdout=subprocess.PIPE, stderr=subprocess.PIPE))
                    for name, argv in rg_specs]
        rg_ok = True
        for name, proc in rg_procs:
            out, _err = proc.communicate()
            if proc.returncode not in (0, 1):
                # Fall back to git grep on transient rg walk errors (e.g. concurrent untracked temp file ENOENT).
                rg_ok = False
                continue
            if not rg_ok:
                continue
            for rel in out.decode().split("\0"):
                if rel:
                    if rel.startswith("./"):
                        rel = rel[2:]
                    if rel in tracked_set:
                        found[name].add(rel)
        if not rg_ok:
            for rels in found.values():
                rels.clear()
    if not rg_ok:
        wt_specs: list[tuple[str, list[str]]] = []
        for name, words, ignore_case, skip_prose in rule_word_specs:
            argv = ["git", "-C", str(ROOT), "grep", f"--threads={threads}", "-I", "-l", "-z", "-F"]
            if ignore_case:
                argv.append("-i")
            for word in words:
                argv += ["-e", word]
            if skip_prose:
                argv += prose_git_excludes
            wt_specs.append((name, argv))
        for name, rels in _run_parallel_greps(wt_specs).items():
            found[name].update(rels)

    # --cached only when sparse checkout leaves tracked files out of the worktree (#60339).
    if sparse:
        cached_specs: list[tuple[str, list[str]]] = []
        for name, words, ignore_case, skip_prose in rule_word_specs:
            argv = ["git", "-C", str(ROOT), "grep", f"--threads={threads}", "-I", "-l", "-z", "--cached", "-F"]
            if ignore_case:
                argv.append("-i")
            for word in words:
                argv += ["-e", word]
            if skip_prose:
                argv += prose_git_excludes
            cached_specs.append((name, argv))
        for name, rels in _run_parallel_greps(cached_specs).items():
            found[name].update(rels)

    return {name: tuple(sorted(rels)) for name, rels in found.items()}


@functools.lru_cache(maxsize=1)
def candidate_files() -> tuple[str, ...]:
    union: set[str] = set()
    for rels in rule_candidates().values():
        union.update(rels)
    return tuple(sorted(union))


@functools.cache
def left_out() -> frozenset[str]:
    """Tracked files a sparse checkout leaves out of the worktree (git's skip-worktree bit, `S` in ls-files -t).
    Their matches cannot be counted here, so their entries are not called stale: #60339 dropped twenty
    cmux-next-ios/verify entries from a sparse lane checkout and the base went red on the next full checkout."""
    p = subprocess.run(["git", "-C", str(ROOT), "ls-files", "-t", "-z"], capture_output=True)
    return frozenset(e[2:] for e in p.stdout.decode(errors="replace").split("\0") if e.startswith("S "))


def read_text(rel: str) -> str | None:
    path = ROOT / rel
    if not path.exists() and not path.is_symlink():
        # A sparse checkout (a lane worktree leaves cmux-next-ios/verify/ out) still tracks the file, and CI's full
        # checkout reads it: read the index copy, so a local run agrees with CI. #60339 removed 20 allowlist rows
        # under cmux-next-ios/verify/ as stale from such a checkout, and the feat-cmux-next push went red on them.
        p = subprocess.run(["git", "-C", str(ROOT), "ls-files", "-s", "--", rel], capture_output=True, text=True)
        if not p.stdout.startswith("100"):  # a regular file, not a symlink (120000) or a submodule (160000)
            return None
        p = subprocess.run(["git", "-C", str(ROOT), "show", f":{rel}"], capture_output=True)
        try:
            return p.stdout.decode() if p.returncode == 0 else None
        except UnicodeDecodeError:
            return None
    if path.is_symlink() or not path.is_file():
        return None
    try:
        return path.read_text()
    except (UnicodeDecodeError, OSError):
        return None


PROSE_SUFFIXES = (".md", ".mdx", ".txt", ".rst", ".adoc")


def prose(rel: str) -> bool:
    """Prose by extension only: a script or code file under docs/ is still checked."""
    return rel.endswith(PROSE_SUFFIXES)


# No file in this repository may read the fleet sudo item, and none outside prose may name it. Fixed here,
# not in the allowlist, so no PR can add a reader by editing a count.
FLEET_SUDO_READERS: set[str] = set()
FLEET_SUDO_NAMERS: set[str] = set()


def keychain_lines(text: str) -> int:
    """Secret reads and unknown forms; exact literal service-attributes argv reads no password."""
    matches = list(KEYCHAIN_READ.finditer(text))
    if not matches:
        return 0
    try:
        tree = ast.parse(text)
    except (SyntaxError, ValueError):
        return len(matches)
    # Accept only a direct argv literal in a subprocess call (including the injected subprocess.run
    # default used by portable tests), or the test assertion of that literal. A stored/mutated list,
    # shell string, unknown wrapper, starred options or any extra flags remains a counted read.
    parents = {child: parent for parent in ast.walk(tree) for child in ast.iter_child_nodes(parent)}
    ignored = []
    lines = text.splitlines(keepends=True)
    def offset(node, end=False):
        line = (node.end_lineno if end else node.lineno) - 1
        column = node.end_col_offset if end else node.col_offset
        return sum(len(part) for part in lines[:line]) + len(lines[line].encode()[:column].decode())
    for node in ast.walk(tree):
        if not isinstance(node, (ast.List, ast.Tuple)) or len(node.elts) != 4:
            continue
        first = node.elts[:3]
        if not all(isinstance(part, ast.Constant) and isinstance(part.value, str) for part in first):
            continue
        if (first[0].value not in ("security", "/usr/bin/security")
                or first[1].value != "find-generic-password" or first[2].value != "-s"
                or isinstance(node.elts[3], ast.Starred)):
            continue
        call = parents.get(node)
        if not isinstance(call, ast.Call) or node not in call.args:
            continue
        name = ast.unparse(call.func)
        known = name in ("subprocess.run", "run_bounded", "self.assertEqual")
        if name == "run":
            scope = call
            while scope in parents and not isinstance(scope, (ast.FunctionDef, ast.AsyncFunctionDef)):
                scope = parents[scope]
            if isinstance(scope, (ast.FunctionDef, ast.AsyncFunctionDef)):
                args = [*scope.args.posonlyargs, *scope.args.args]
                known = any(arg.arg == "run" and ast.unparse(default) == "subprocess.run"
                            for arg, default in zip(args[-len(scope.args.defaults):], scope.args.defaults))
        if known and not any(item.arg is None or item.arg == "shell" for item in call.keywords):
            ignored.append((offset(first[1]), offset(first[1], True)))
    return sum(not any(start <= match.start() and match.end() <= end for start, end in ignored)
               for match in matches)


def reads_fleet_sudo(text: str) -> bool:
    return KEYCHAIN_SERVICE in text and bool(KEYCHAIN_READ.search(text))


# pgrep -P PID lists the children of a PID the script holds: its own, so not a lookup by name.
# A process listing (`ps -ax...`, `ps -e`, `ps aux`) is a lookup too; `ps -p PID` is not.
PS_LIST = r"ps\s+(?:-[A-Za-z]*[Aae][A-Za-z]*\b|aux\b)"
LOOKUP = re.compile(r"(?<![\w-])(?:pgrep(?!\s+-P\b)|pidof|" + PS_LIST + r")(?![\w-])")
KILL_WORD = re.compile(r"(?<![\w-])kill(?![\w-])")
_LOOKUP_CMD = r"\s*(?:sudo\s+(?:-\S+\s+)*)?(?:/usr/bin/|/bin/)?(?:pgrep(?!\s+-P\b)|pidof|" + PS_LIST + r")"
LOOKUP_FOR = re.compile(r"\bfor\s+([A-Za-z_][A-Za-z0-9_]*)\s+in\s+[\"']?(?:\$\(|`)" + _LOOKUP_CMD)
LOOKUP_DONE = re.compile(r"\bdone\b\s*<\s*<\(" + _LOOKUP_CMD)
# x=$(pgrep ...), x=`pidof ...`, and the array form x=($(pgrep ...)).
LOOKUP_ASSIGN = re.compile(r"([A-Za-z_][A-Za-z0-9_]*)=\(?[\"']?(?:\$\(|`)" + _LOOKUP_CMD)
# for p in "${pids[@]}" / $pids: the loop variable carries the lookup's PIDs.
FOR_OVER = re.compile(r"\bfor\s+([A-Za-z_][A-Za-z0-9_]*)\s+in\s+[^;]*?\$\{?([A-Za-z_][A-Za-z0-9_]*)")


_LINE_CONT = re.compile(r"(\\|\|)[ \t]*\n\s*")
# Literal-anchored patterns (no leading lookbehind) so Python's C FASTSEARCH skips non-matching multi-MB files in ms.
_PGREP_LIT = re.compile(r"pgrep")
_PIDOF_LIT = re.compile(r"pidof")
_PS_RAW_LIT = re.compile(r"ps(?:\s+(?:-[A-Za-z]*[Aae][A-Za-z]*\b|aux\b)|[ \t]*\\[ \t]*\n)")
_PS_NORM_LIT = re.compile(r"ps\s+(?:-[A-Za-z]*[Aae][A-Za-z]*\b|aux\b)")
_PIPED_WHILE = re.compile(r"\|\s*while\b(.*)")
_DONE_WORD = re.compile(r"\bdone\b")
_WHILE_WORD = re.compile(r"\bwhile\b")


def _has_bounded_token(text: str, pat: re.Pattern[str]) -> bool:
    n = len(text)
    for m in pat.finditer(text):
        s, e = m.start(), m.end()
        if (s == 0 or not (text[s - 1].isalnum() or text[s - 1] in "_-")) and (
            e == n or not (text[e].isalnum() or text[e] in "_-")
        ):
            return True
    return False


def _has_lookup_token(text: str, ps_pat: re.Pattern[str]) -> bool:
    return (
        ("pgrep" in text and _has_bounded_token(text, _PGREP_LIT))
        or ("pidof" in text and _has_bounded_token(text, _PIDOF_LIT))
        or ("ps" in text and _has_bounded_token(text, ps_pat))
    )


def pkill_lines(text: str) -> int:
    """pkill/killall occurrences, plus each kill fed by a name lookup: a line with both pgrep/pidof and kill,
    a pgrep/pidof piped into a loop, and a kill of a variable a pgrep/pidof filled."""
    # Every counted match (pkill, killall, or kill fed by pgrep/pidof/ps) contains the literal substring "kill".
    # Line continuation replaces with " " or "| " so it can never synthesize "kill" across a newline.
    if "kill" not in text:
        return 0
    has_direct = "pkill" in text or "killall" in text
    has_lookup = _has_lookup_token(text, _PS_RAW_LIT)
    if not has_direct and not has_lookup:
        return 0
    # A pipeline continued after a trailing | or a backslash is one logical line.
    if "\n" in text and ("\\" in text or "|" in text):
        text = _LINE_CONT.sub(lambda m: " " if m.group(1) == "\\" else "| ", text)
    if not has_lookup or not _has_lookup_token(text, _PS_NORM_LIT):
        return len(_PKILL_DIRECT.findall(text)) if has_direct else 0
    n = len(_PKILL_DIRECT.findall(text)) if has_direct else 0
    lookup_vars: set[str] = set()
    lookup_var_re: re.Pattern[str] | None = None
    piped = False  # inside `pgrep ... | while read` until its `done`
    lines = text.splitlines()
    for line in lines:
        if "kill" in line and ("pgrep" in line or "pidof" in line):
            n += len(PKILL_LOOKUP.findall(line))
        has_lookup_word = "pgrep" in line or "pidof" in line or "ps" in line
        if has_lookup_word:
            if "=" in line:
                added = LOOKUP_ASSIGN.findall(line)
                if added:
                    lookup_vars.update(added)
                    lookup_var_re = None
            if "for" in line:
                added = LOOKUP_FOR.findall(line)
                if added:
                    lookup_vars.update(added)
                    lookup_var_re = None
        if lookup_vars and "for" in line and "$" in line:
            added = [v for v, src in FOR_OVER.findall(line) if src in lookup_vars]
            if added:
                lookup_vars.update(added)
                lookup_var_re = None
        kills = len(KILL_WORD.findall(line)) if "kill" in line else 0
        if has_lookup_word and LOOKUP.search(line):
            # A loop that opens and closes on this line ends here.
            opened = _PIPED_WHILE.search(line)
            if opened and not _DONE_WORD.search(opened.group(1)):
                piped = True
            # Every kill on a lookup line counts once: the ones PKILL_LOOKUP already counted are not added again.
            n += max(0, kills - (len(PKILL_LOOKUP.findall(line)) if kills else 0))
            continue
        if piped:
            n += kills
            if "done" in line and _DONE_WORD.search(line):
                piped = False
            continue
        if kills and lookup_vars and "$" in line:
            if lookup_var_re is None:
                lookup_var_re = re.compile(r"\$\{?(?:" + "|".join(sorted(lookup_vars)) + r")\b")
            if lookup_var_re.search(line):
                n += kills
    # while ...; do kill ...; done < <(pgrep ...): the lookup comes after the body.
    if "done" in text and "<(" in text:
        for i, line in enumerate(lines):
            if "done" in line and "<(" in line and LOOKUP_DONE.search(line):
                j = i
                while j > 0 and not _WHILE_WORD.search(lines[j]):
                    j -= 1
                # The lookup line itself was counted above.
                n += sum(len(KILL_WORD.findall(l)) for l in lines[j:i + 1] if "kill" in l and not LOOKUP.search(l))
    return n


def big_red_lines(text: str) -> int:
    low = text.lower()
    if not any(w in low for w in CANDIDATE_WORDS_ANY_CASE):
        return 0
    return len(BIG_RED.findall(text))


RULES = {
    "keychain": (keychain_lines, lambda rel: not rel.endswith(".swift")),
    "pkill": (pkill_lines, lambda rel: True),
    "big-red": (big_red_lines, lambda rel: not prose(rel)),
}

HOW = {
    "keychain": "nothing in this repository reads the fleet sudo password; the fleet's own sudo tool does",
    "pkill": "signal only processes you started, by recorded PID or process group (kill PID, kill -- -PGID, "
             "pkill -P PID of your own child); never pkill/killall by name or pattern",
    "big-red": "that is a personal machine: nothing (service, timer, runner, cache, default) may depend on it; "
               "use the fleet or Blacksmith",
}


def scan() -> dict[str, dict[str, int]]:
    found: dict[str, dict[str, int]] = {rule: {} for rule in RULES}
    by_rule = rule_candidates()
    cache: dict[str, str | None] = {}
    for rule, (count, applies) in RULES.items():
        for rel in by_rule.get(rule, ()):
            if rel in SELF or not applies(rel):
                continue
            if rel not in cache:
                cache[rel] = read_text(rel)
            text = cache[rel]
            if text is None:
                continue
            n = count(text)
            if n:
                found[rule][rel] = n
    return found


def base_ref() -> str:
    """The base commit, when CI names one this checkout holds."""
    base = (os.environ.get("FLEET_RULE_BASE") or os.environ.get("CMUX_GUARDS_BASE_SHA") or "").strip()
    if not base or set(base) == {"0"}:
        return ""
    p = subprocess.run(["git", "-C", str(ROOT), "cat-file", "-e", f"{base}^{{commit}}"], capture_output=True)
    return base if p.returncode == 0 else ""


def base_allowlist() -> dict | None:
    """The allowlist at FLEET_RULE_BASE (CI's base commit), or None when unset or the base has none."""
    base = base_ref()
    if not base:
        return None
    p = subprocess.run(["git", "-C", str(ROOT), "show", f"{base}:{ALLOWLIST.relative_to(ROOT)}"],
                       capture_output=True, text=True)
    return json.loads(p.stdout) if p.returncode == 0 else None


def base_tree_count(rule: str, rel: str) -> int:
    """How many lines of `rel` match `rule` at the base commit (0 when the base has no such file)."""
    p = subprocess.run(["git", "-C", str(ROOT), "show", f"{base_ref()}:{rel}"], capture_output=True)
    if p.returncode != 0:
        return 0
    try:
        return RULES[rule][0](p.stdout.decode())
    except UnicodeDecodeError:
        return 0


def grown(base: dict, allow: dict, rule: str) -> list[str]:
    """Entries added or raised since the base allowlist whose reason is not "safe:": debt only shrinks."""
    out = []
    old = base.get(rule, {})

    def debt_in_dir(entries: dict, folder: str) -> int:
        return sum(e.get("count", 0) for k, e in entries.items()
                   if os.path.dirname(k) == folder and not str(e.get("reason", "")).startswith("safe:"))

    for rel, entry in sorted(allow.get(rule, {}).items()):
        was = old.get(rel, {}).get("count", 0)
        if entry.get("count", 0) > was:
            # Debt the base tree already held (an entry a wrong cleanup dropped) is recorded, not grown.
            was = max(was, base_tree_count(rule, rel))
        # A test module moved out of its file (foo.rs -> foo_tests.rs) takes its entry along: the folder's debt
        # did not grow, so the new row is not new debt.
        if rel.endswith(("_tests.rs", "/tests.rs")) and \
                debt_in_dir(allow[rule], os.path.dirname(rel)) <= debt_in_dir(old, os.path.dirname(rel)):
            continue
        if entry.get("count", 0) > was and not str(entry.get("reason", "")).startswith("safe:"):
            out.append(f"{rel}: allowlist {was} -> {entry.get('count')} since the base: debt only shrinks "
                       f"(a genuinely safe new use gets a reason starting with \"safe:\" that says why)")
    return out


class FleetRuleLints(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.allow = load_allowlist(ALLOWLIST)
        cls.base = base_allowlist()
        cls.found = scan()

    def check(self, rule: str):
        allowed = self.allow.get(rule, {})
        found = self.found[rule]
        problems = []
        # workflow): those entries may sit above their current count, or match nothing yet.
        for rel, n in sorted(found.items()):
            entry = allowed.get(rel)
            if entry is None:
                problems.append(f"{rel}: {n} new line(s) match; {HOW[rule]}")
            elif n > entry["count"]:
                problems.append(f"{rel}: {n} matching lines, allowlist says {entry['count']}: a new one; {HOW[rule]}")
            elif n < entry["count"]:
                problems.append(f"{rel}: {n} matching lines, allowlist says {entry['count']}: lower the count in "
                                f"tests/fleet-rule-allowlist.json (it only shrinks)")
        for rel, entry in sorted(allowed.items()):
            count = entry.get("count")
            if type(count) is not int or count < 1:
                problems.append(f"{rel}: allowlist count must be a positive integer, not {count!r}")
            if rel not in found and rel not in left_out():
                problems.append(f"{rel}: allowlisted but no longer matches; remove its entry")
            if not re.match(r"(safe|debt): \S", str(entry.get("reason", ""))):
                problems.append(f"{rel}: allowlist reason must start with \"safe: \" or \"debt: \" and say why")
        if self.base is not None:
            problems += grown(self.base, self.allow, rule)
        self.assertEqual(problems, [], f"{rule} lint ({HOW[rule]}):\n  " + "\n  ".join(problems))

    def test_keychain(self):
        self.check("keychain")

    def test_fleet_sudo_item_read_only_by_the_sanctioned_readers(self):
        bad = []
        for rel in rule_candidates()["keychain"]:
            if rel in SELF or rel in FLEET_SUDO_READERS:
                continue
            text = read_text(rel)
            if text is not None and reads_fleet_sudo(text):
                bad.append(rel)
            elif text is not None and KEYCHAIN_SERVICE in text and not prose(rel) and rel not in FLEET_SUDO_NAMERS:
                bad.append(f"{rel} (names the item)")
        self.assertEqual(bad, [], HOW["keychain"])

    def test_pkill(self):
        self.check("pkill")

    def test_big_red(self):
        self.check("big-red")

    def test_only_known_rules(self):
        self.assertEqual(set(self.allow) - set(RULES), set())


class Patterns(unittest.TestCase):
    def test_keychain_catches_direct_reads(self):
        for text in ('security find-generic-password -s manaflow-fleet-sudo -w',
                     'subprocess.run(["security", "find-generic-password", "-s", "manaflow-fleet-sudo", "-w"])',
                     'SVC=manaflow-fleet-sudo\npw=$(security find-generic-password -s "$SVC" -w)'):
            self.assertGreater(keychain_lines(text), 0, text)
        self.assertEqual(keychain_lines("fleet-sudo HOST 'true'  # manaflow-fleet-sudo stays in the keychain"), 0)
        self.assertEqual(keychain_lines('svc = cfg["service"]\nrun(["security", "find-generic-password", "-s", svc])'), 1)
        self.assertTrue(reads_fleet_sudo('KEYCHAIN_SERVICE = "manaflow-fleet-sudo"\nrun(["security", "find-generic-password"])'))
        self.assertFalse(reads_fleet_sudo('KEYCHAIN_SERVICE = "cmuxterm-circleci"\nrun(["security", "find-generic-password"])'))

    def test_attributes_only_keychain_probe_is_not_a_secret_read(self):
        vector = '["/usr/bin/security", "find-generic-password", "-s", namespace + ".device-hub"]'
        for source in ('subprocess.run(' + vector + ', capture_output=True)',
                       'run_bounded(' + vector + ', capture_output=True, timeout=20)',
                       'def probe(run=subprocess.run):\n    run(' + vector + ')',
                       'self.assertEqual(argv, ' + vector + ')'):
            self.assertEqual(keychain_lines(source), 0, source)
        for source in ('subprocess.run(' + vector[:-1] + ', "-w"])',
                       'subprocess.run(' + vector[:-1] + ', "-g"])',
                       'subprocess.run(' + vector[:-1] + ', *options])',
                       'subprocess.run(' + vector + ', shell=True)',
                       'run_bounded(' + vector + ', shell=True, timeout=20)',
                       'run_bounded(' + vector[:-1] + ', "-w"], timeout=20)',
                       'run(' + vector + ')', 'unknown(' + vector + ')',
                       'argv=' + vector + '\nargv.append("-w")\nsubprocess.run(argv)',
                       'subprocess.run(["security", "find-generic-password", "-ws", service])',
                       'security find-generic-password -s "$service"',
                       'subprocess.run(' + vector + ')\nkeyring.get_password("service", "account")'):
            self.assertEqual(keychain_lines(source), 1, source)

    def test_pkill_catches_kills_by_name(self):
        for line in ('pkill -f "cmux DEV"', "killall Dock", "sudo pkill -x tccd",
                     'subprocess.run(["/usr/bin/pkill", "-9", "x"])', 'exec.Command("pkill", "-f", tag)'):
            self.assertEqual(pkill_lines(line), 1, line)
        for line in ("kill $(pgrep -f foo)", "pgrep -x Dock | xargs kill -9", "kill -9 $( pidof meshline )"):
            self.assertEqual(pkill_lines(line), 1, line)
        self.assertEqual(pkill_lines("pkill -x a; pkill -x b"), 2)
        self.assertEqual(pkill_lines('p=$(pgrep x)\nkill -STOP "$p"; kill -CONT "$p"'), 2)
        for text in ('pids="$(pgrep -f foo)"\nkill "$pids"', "p=`pidof x`\nkill -9 $p",
                     "pgrep -f foo | while read -r p; do\n  kill $p\ndone",
                     'pids=$(pgrep -f x || true); [ -z "$pids" ] || printf "%s\\n" "$pids" | xargs kill -9',
                     'for p in $(pgrep -f foo); do\n  kill "$p"\ndone',
                     'while read -r pid; do\n  kill "$pid"\ndone < <(pgrep -f foo)'):
            self.assertGreaterEqual(pkill_lines(text), 1, text)
        self.assertEqual(pkill_lines('w="$(pgrep -P "$pid" | head -1)"\nkill -TERM "$w"'), 0)
        for line in ('pkill -TERM -P "$worker" 2>/dev/null', 'pkill -P $$', "pkill -9 -P 4242"):
            self.assertEqual(pkill_lines(line), 0, line)
        self.assertEqual(pkill_lines('pkill -TERM -f "lane worker"'), 1)
        for line in ("kill -TERM -- -$pgid", "pkill_guard_test", "nx-pkill-shim", "skill", 'kill "$(cat pidfile)"',
                     "pgrep -f x >/dev/null && echo running"):
            self.assertEqual(pkill_lines(line), 0, line)

    def test_shrink_only_against_the_base(self):
        base = {"pkill": {"a.sh": {"count": 2, "reason": "r"}}}
        self.assertEqual(grown(base, {"pkill": {"a.sh": {"count": 1, "reason": "r"}}}, "pkill"), [])
        self.assertEqual(len(grown(base, {"pkill": {"a.sh": {"count": 3, "reason": "r"}}}, "pkill")), 1)
        self.assertEqual(len(grown(base, {"pkill": {"b.sh": {"count": 1, "reason": "r"}}}, "pkill")), 1)
        self.assertEqual(len(grown(base, {"pkill": {"b.sh": {"count": 1, "reason": "debt: x"}}}, "pkill")), 1)
        self.assertEqual(grown(base, {"pkill": {"a.sh": {"count": 3, "reason": "safe: own pgid"}}}, "pkill"), [])

    def test_big_red_catches_the_names(self):
        for line in ("runs-on: big-red-owned-linux", "ssh big-red true", "BIG_RED_HOST=1", "Big Red"):
            self.assertEqual(big_red_lines(line), 1, line)
        self.assertEqual(big_red_lines("bigredundant"), 0)
        self.assertEqual(big_red_lines("a smaller green landing beats a big red one"), 0)
        self.assertTrue(prose("knowledge/x.md") and prose("docs/a.txt") and not prose("scripts/a.sh"))
        self.assertFalse(prose("docs/tool.py") or prose("docs/run.sh"))

    def test_pkill_counts_each_kill_once(self):
        self.assertEqual(pkill_lines('pgrep -f worker | while read -r p; do\n  printf "%s\\n" "$p"\ndone'), 0)
        self.assertEqual(pkill_lines('pgrep -f worker | while read -r p; do\n  kill "$p"\ndone'), 1)
        self.assertEqual(pkill_lines('while read -r p; do kill "$p"; done < <(pgrep -f worker)'), 1)
        self.assertEqual(pkill_lines('while read -r p; do\n  kill "$p"\ndone < <(pgrep -f worker)'), 1)
        self.assertEqual(pkill_lines('pgrep -f worker |\n  while read -r p; do\n  kill "$p"\ndone'), 1)
        self.assertEqual(pkill_lines('pgrep -f worker \\\n  | xargs kill'), 1)
        self.assertEqual(pkill_lines('p=$(pgrep -f foo); pkill -x bar; kill "$p"'), 2)
        self.assertEqual(pkill_lines('PIDS=($(pgrep -f app))\nfor PID in "${PIDS[@]}"; do\n  kill "$PID"\ndone'), 1)
        self.assertEqual(pkill_lines('while read -r pid; do\n  kill "$pid"\ndone < <(ps -axo pid=,command= | awk \'/x/ {print $1}\')'), 1)
        self.assertEqual(pkill_lines('ps aux | grep x | awk \'{print $2}\' | xargs kill'), 1)
        self.assertEqual(pkill_lines('age=$(ps -o etimes= -p "$pid")\nkill "$pid"'), 0)
        self.assertEqual(pkill_lines('kill $(pgrep -f foo); pkill helper'), 2)
        self.assertEqual(pkill_lines('pgrep worker | while read p; do echo "$p"; done\nkill "$owned_pid"'), 0)
        self.assertEqual(pkill_lines('pgrep worker | while read p; do kill "$p"; done\nkill "$owned_pid"'), 1)


        # Fast-path verification on large non-matching payloads and edge cases.
        blob = ("column_a\tcolumn_b\tvalue_12345\n" * 50000)
        self.assertEqual(pkill_lines(blob), 0)
        self.assertEqual(RULES[CANDIDATE_WORDS_ANY_CASE[0]][0](blob), 0)
        self.assertEqual(pkill_lines("skill\n" * 1000 + "pkill -f foo\n"), 1)
        self.assertEqual(pkill_lines("skill\n" * 1000), 0)
        self.assertEqual(pkill_lines("pgrep -f foo\nps aux\n"), 0)
        # Verify sparse-vs-full --cached gating and rg submodule exclusion.
        from unittest import mock

        seen_argvs: list[list[str]] = []

        class FakeProc:
            def __init__(self, argv, out: bytes = b"", returncode: int = 0, err: bytes = b""):
                seen_argvs.append(argv)
                self.returncode = returncode
                self._out = out
                self._err = err

            def communicate(self):
                return self._out, self._err

        rule_candidates.cache_clear()
        try:
            with mock.patch(__name__ + "._real_rg", return_value=None), \
                    mock.patch(__name__ + ".left_out", return_value=frozenset()), \
                    mock.patch("subprocess.Popen", side_effect=lambda argv, **kw: FakeProc(argv)):
                rule_candidates()
            self.assertEqual(len(seen_argvs), 3)
            self.assertFalse(any("--cached" in argv for argv in seen_argvs), seen_argvs)

            seen_argvs.clear()
            rule_candidates.cache_clear()
            with mock.patch(__name__ + "._real_rg", return_value=None), \
                    mock.patch(__name__ + ".left_out", return_value=frozenset({"sparse/file.sh"})), \
                    mock.patch("subprocess.Popen", side_effect=lambda argv, **kw: FakeProc(argv)):
                rule_candidates()
            self.assertEqual(len(seen_argvs), 6)
            self.assertEqual(sum("--cached" in argv for argv in seen_argvs), 3, seen_argvs)

            # Verify rg excludes gitlink/submodule roots, __pycache__, and *.pyc* temp files.
            seen_argvs.clear()
            rule_candidates.cache_clear()
            fake_stage = subprocess.CompletedProcess(
                args=[],
                returncode=0,
                stdout=b"100644 deadbeef 0\tscripts/ok.sh\x00160000 cafebabe 0\tsubmod\x00",
                stderr=b"",
            )
            rg_out = b"scripts/ok.sh\0submod/inner.sh\0untracked.sh\0"
            with mock.patch(__name__ + "._real_rg", return_value="/usr/bin/rg"), \
                    mock.patch(__name__ + ".left_out", return_value=frozenset()), \
                    mock.patch("subprocess.run", return_value=fake_stage), \
                    mock.patch("subprocess.Popen", side_effect=lambda argv, **kw: FakeProc(argv, rg_out)):
                got = rule_candidates()
            self.assertEqual(len(seen_argvs), 3)
            for required in ("--no-config", "!submod/**", "!__pycache__", "!**/__pycache__/**", "!*.pyc", "!*.pyc.*"):
                self.assertTrue(all(required in argv for argv in seen_argvs), (required, seen_argvs))
            for rels in got.values():
                self.assertEqual(rels, ("scripts/ok.sh",))

            # Verify transient rg walk errors (e.g. ENOENT on concurrent .pyc.<pid>) fall back to git grep.
            seen_argvs.clear()
            rule_candidates.cache_clear()
            enoent_err = b"rg: ./scripts/cmux-doctor/packs/__pycache__/webviews.cpython-312.pyc.124222853779456: No such file or directory (os error 2)\n"

            def _rg_enoent_then_git_grep(argv, **kw):
                if argv[0] == "/usr/bin/rg":
                    return FakeProc(argv, out=b"scripts/ok.sh\0", returncode=2, err=enoent_err)
                return FakeProc(argv, out=b"scripts/ok.sh\0", returncode=0)

            with mock.patch(__name__ + "._real_rg", return_value="/usr/bin/rg"), \
                    mock.patch(__name__ + ".left_out", return_value=frozenset()), \
                    mock.patch("subprocess.run", return_value=fake_stage), \
                    mock.patch("subprocess.Popen", side_effect=_rg_enoent_then_git_grep):
                got = rule_candidates()
            self.assertEqual(len(seen_argvs), 6)
            self.assertEqual(sum(argv[0] == "/usr/bin/rg" for argv in seen_argvs), 3, seen_argvs)
            self.assertEqual(sum(argv[0] == "git" for argv in seen_argvs), 3, seen_argvs)
            for rels in got.values():
                self.assertEqual(rels, ("scripts/ok.sh",))

            # When real ripgrep is available, verify __pycache__ and concurrent *.pyc.<pid> churn are ignored.
            real_rg = _real_rg()
            if real_rg:
                import tempfile
                import threading

                with tempfile.TemporaryDirectory() as td:
                    pkg = Path(td) / "pkg"
                    pycache = pkg / "__pycache__"
                    pycache.mkdir(parents=True)
                    (pkg / "demo.py").write_text("pkill -f demo\n")
                    (pycache / "demo.cpython-312.pyc").write_text("pkill -f demo\n")
                    stop = threading.Event()

                    def _churn_pyc():
                        i = 0
                        while not stop.is_set():
                            tmp = pycache / f"demo.cpython-312.pyc.{i}"
                            dst = pycache / "demo.cpython-312.pyc"
                            stray = Path(td) / f"stray.pyc.{i}"
                            try:
                                tmp.write_text("pkill -f churn\n")
                                tmp.replace(dst)
                                stray.write_text("pkill -f stray\n")
                                stray.unlink(missing_ok=True)
                            except OSError:
                                pass
                            i += 1

                    worker = threading.Thread(target=_churn_pyc, daemon=True)
                    worker.start()
                    try:
                        argv = _rg_argv(real_rg, ("pkill",))
                        for _ in range(10):
                            res = subprocess.run(argv, cwd=td, capture_output=True)
                            self.assertEqual(res.returncode, 0, res.stderr.decode(errors="replace"))
                            rels = [r[2:] if r.startswith("./") else r for r in res.stdout.decode().split("\0") if r]
                            self.assertEqual(rels, ["pkg/demo.py"])
                    finally:
                        stop.set()
                        worker.join(timeout=2)
        finally:
            rule_candidates.cache_clear()

if __name__ == "__main__":
    unittest.main()
