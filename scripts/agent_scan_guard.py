#!/usr/bin/env python3
"""Refuses an agent's shell command that walks a whole home folder, the worktree farm or `/`.

A PreToolUse hook for Claude Code (`.claude/settings.json`) and Codex (`.codex/hooks.json`). cmux#74402:
a Mac at 100% CPU had a dozen agent `find` scans running for 20 minutes to 4 hours at once
(`find /Users/cmux/manaflow -type d -name .git`, `find ~ ...`), each walking hundreds of worktrees and
their `node_modules`, while `fseventsd` and the disk caches churned under them. The repo rule ("scope
searches to your worktree or a subfolder, never `..`, `~`, `/`, `$TMPDIR`", CLAUDE.md) was prose only.

Refused: `find`, `fd`, `rg`, `du`, `tree`, `grep -r` and `ls -R` over `/`, the home folder or any folder
above it, a folder directly in the home folder (`~/manaflow`, `~/Library`), the temp folders, or a folder
above the current checkout (the farm of sibling worktrees). Allowed: anything inside a checkout, and a
shallow look (`find X -maxdepth 2`, `rg --max-depth 2`, `fd -d 2`, `tree -L 2`). A command that really
needs the walk says so with `CMUX_ALLOW_BROAD_SCAN=1` in it.

Reads the hook's JSON on stdin; exit 2 with the reason on stderr refuses the call, exit 0 lets it run.
Never refuses on its own failure.
"""

from __future__ import annotations

import json
import os
import shlex
import sys

OVERRIDE = "CMUX_ALLOW_BROAD_SCAN=1"
SHALLOW_DEPTH = 2
WALKERS = {"find", "gfind", "fd", "fdfind", "rg", "du", "tree", "grep", "egrep", "fgrep", "ggrep", "ls"}
SEPARATORS = {";", "&&", "||", "|", "&", "(", ")", "\n", "|&"}
WRAPPERS = {"sudo", "nice", "timeout", "gtimeout", "env", "command", "exec", "time", "xargs", "nohup"}


def _command_text(payload: dict) -> str | None:
    tool_input = payload.get("tool_input") or {}
    if not isinstance(tool_input, dict):
        return None
    command = tool_input.get("command", tool_input.get("cmd"))
    if isinstance(command, list):
        # Codex's shell tool: ["bash", "-lc", "..."].
        if len(command) >= 3 and command[-2] in {"-c", "-lc", "-ic"}:
            return str(command[-1])
        return " ".join(shlex.quote(str(part)) for part in command)
    return command if isinstance(command, str) else None


def _segments(text: str) -> list[list[str]]:
    lexer = shlex.shlex(text.replace("\n", " ; "), posix=True, punctuation_chars=";&|()")
    lexer.whitespace_split = True
    lexer.commenters = ""
    segments: list[list[str]] = [[]]
    try:
        for token in lexer:
            if token in SEPARATORS or set(token) <= set(";&|()"):
                segments.append([])
            else:
                segments[-1].append(token)
    except ValueError:
        return []
    return [segment for segment in segments if segment]


def _strip_prefix(argv: list[str]) -> list[str]:
    """The command past `VAR=x` assignments and wrappers (`timeout 30 find ...`, `xargs rg`)."""
    index = 0
    while index < len(argv):
        word = argv[index]
        name = os.path.basename(word)
        if "=" in word and not word.startswith(("-", "/", ".")) and word.split("=", 1)[0].isidentifier():
            index += 1
        elif name in WRAPPERS:
            index += 1
            # A wrapper's own options and numbers (`timeout 30`, `nice -n 5`, `xargs -0 -n 4`).
            while index < len(argv) and (argv[index].startswith("-") or argv[index].replace(".", "").isdigit()):
                index += 1
        else:
            break
    return argv[index:]


def _depth(argv: list[str], names: tuple[str, ...]) -> int | None:
    for index, word in enumerate(argv):
        for name in names:
            value = None
            if word == name and index + 1 < len(argv):
                value = argv[index + 1]
            elif word.startswith(name + "="):
                value = word.split("=", 1)[1]
            elif name.startswith("-") and not name.startswith("--") and len(name) == 2 and word.startswith(name) and word[2:].isdigit():
                value = word[2:]
            if value is not None and value.isdigit():
                return int(value)
    return None


def _is_shallow(tool: str, argv: list[str]) -> bool:
    if tool in {"find", "gfind"}:
        depth = _depth(argv, ("-maxdepth",))
    elif tool in {"fd", "fdfind"}:
        depth = _depth(argv, ("--max-depth", "-d", "--exact-depth"))
    elif tool == "rg":
        depth = _depth(argv, ("--max-depth", "--maxdepth", "-d"))
    elif tool == "tree":
        depth = _depth(argv, ("-L",))
    else:
        depth = None
    return depth is not None and depth <= SHALLOW_DEPTH


def _recursive_flag(tool: str, argv: list[str]) -> bool:
    letters = "R" if tool == "ls" else "rR"  # `ls -r` reverses; only `-R` recurses
    for word in argv[1:]:
        if word in {"--recursive", "--dereference-recursive"}:
            return True
        if word.startswith("-") and not word.startswith("--") and any(letter in word[1:] for letter in letters):
            return True
    return False


def _operands(tool: str, argv: list[str]) -> list[str]:
    args = argv[1:]
    if tool in {"find", "gfind"}:
        paths = []
        for word in args:
            if word in {"-H", "-L", "-P"}:
                continue
            if word.startswith("-") or word in {"(", "!", ")"}:
                break
            paths.append(word)
        return paths or ["."]
    positional = [word for word in args if not word.startswith("-")]
    if tool in {"rg", "grep", "egrep", "fgrep", "ggrep"}:
        explicit_pattern = any(word in {"-e", "-f", "--regexp", "--file"} or word.startswith(("--regexp=", "--file="))
                               for word in args)
        paths = positional if explicit_pattern else positional[1:]
        return paths or ["."]
    return positional or ["."]


def _expand(word: str, cwd: str, home: str) -> str:
    for prefix in ("$HOME", "${HOME}"):
        if word == prefix or word.startswith(prefix + "/"):
            word = home + word[len(prefix):]
    if word == "~" or word.startswith("~/"):
        word = home + word[1:]
    if word.startswith("$TMPDIR") or word.startswith("${TMPDIR}"):
        word = os.environ.get("TMPDIR", "/tmp")
    if not os.path.isabs(word):
        word = os.path.join(cwd, word)
    return os.path.normpath(word)


def _checkout_root(cwd: str) -> str | None:
    at = os.path.normpath(cwd)
    while True:
        if os.path.exists(os.path.join(at, ".git")):
            return at
        parent = os.path.dirname(at)
        if parent == at:
            return None
        at = parent


def _is_within(path: str, root: str) -> bool:
    return path == root or path.startswith(root.rstrip("/") + "/")


def broad_reason(path: str, cwd: str, home: str) -> str | None:
    """Why walking `path` is too broad, or None."""
    home = os.path.normpath(home)
    temp_roots = {"/tmp", "/private/tmp", "/var/folders", "/private/var/folders"}
    tmpdir = os.environ.get("TMPDIR")
    if tmpdir:
        temp_roots.add(os.path.normpath(tmpdir))
    if path == "/":
        return "the whole disk"
    if _is_within(home, path):
        return "the home folder" if path == home else "every home folder"
    if os.path.dirname(path) == home:
        return "a top-level folder of the home folder"
    if path in temp_roots:
        return "the shared temp folder"
    root = _checkout_root(cwd)
    if root and _is_within(root, path) and path != root:
        return "the folder above this checkout (every sibling worktree)"
    return None


def verdict(payload: dict, home: str | None = None) -> str | None:
    """The refusal message for this hook payload, or None to let it run."""
    text = _command_text(payload)
    if not text or OVERRIDE in text:
        return None
    home = home or os.path.expanduser("~")
    cwd = str(payload.get("cwd") or os.getcwd())
    for segment in _segments(text):
        argv = _strip_prefix(segment)
        if not argv:
            continue
        tool = os.path.basename(argv[0])
        if tool in {"cd", "pushd"}:
            # `cd ~ && find .` walks the home folder.
            cwd = _expand(argv[1], cwd, home) if len(argv) > 1 and argv[1] != "-" else home
            continue
        if tool not in WALKERS:
            continue
        if tool in {"grep", "egrep", "fgrep", "ggrep", "ls"} and not _recursive_flag(tool, argv):
            continue
        if _is_shallow(tool, argv):
            continue
        for operand in _operands(tool, argv):
            path = _expand(operand, cwd, home)
            reason = broad_reason(path, cwd, home)
            if reason:
                return (f"agent scan guard: `{' '.join(argv)[:160]}` walks {path} ({reason}). Searches like this ran "
                        f"for hours and pinned the Mac's CPU (cmux#74402). Scope it to your checkout or a subfolder, "
                        f"or look shallow (find -maxdepth {SHALLOW_DEPTH}, rg --max-depth {SHALLOW_DEPTH}). "
                        f"If the whole walk is really needed, put {OVERRIDE} in the command.")
    return None


def main() -> int:
    try:
        payload = json.load(sys.stdin)
        message = verdict(payload) if isinstance(payload, dict) else None
    except Exception:  # noqa: BLE001 - a hook that fails must never block the agent
        return 0
    if message:
        print(message, file=sys.stderr)
        return 2
    return 0


if __name__ == "__main__":
    sys.exit(main())
