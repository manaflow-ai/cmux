#!/usr/bin/env python3
"""PreToolUse(Bash): refuse an agent command that writes a whole repository checkout into a temp folder.

On 2026-12-02 one agent session made 14 copies of a 60k-file tree in its temp folder, one per experiment, with
`git worktree add` and `git archive | tar -x`. Each copy is one file event per file written, and another per file
when the folder is removed. macOS's file event daemon keeps every event once per watching stream and does not give
the memory back; it grew until the Mac had to be reset.

This file is shared byte for byte between the maintainers' own agent guards and a project hook: change it in both
places in one turn.

Refused when the destination is a temp folder (/tmp, /private/tmp, /var/folders, $TMPDIR, $TMP, $TEMP, a `mktemp`
result, a variable set to one earlier in the same command, or a relative path that lands in one from the command's
working folder):
  - `git worktree add PATH` (not with --no-checkout);
  - `git archive REF` of the whole tree (no pathspec, or `.`, `:/`), extracted into a temp folder by a `tar -x` in
    the same command;
  - `git clone` from a local path or file:// URL (not --bare, --mirror or --no-checkout);
  - `cp -R`/`cp -r`/`cp -a`, `rsync -a`/`-r` (not a dry run) or `ditto` (not `ditto -c`, which writes one archive)
    of a folder that is a checkout's top (it has .git).
A narrow export (`git archive REF -- some/path`), `git show REF:file`, and every destination outside a temp folder
pass. `CMUX_TREE_COPY_OK=<reason>` in the command lets one through.

decide(payload) -> reason or None. As a hook script it reads the payload on stdin and prints a deny decision, or
nothing. Any fault allows.
"""
from __future__ import annotations

import json
import os
import re
import shlex
import sys

TEMP_ROOTS = ("/tmp/", "/private/tmp/", "/var/folders/", "/private/var/folders/")
TEMP_VAR = re.compile(r"^\$\{?(TMPDIR|TMP|TEMP)(\}|/|:|$)")
SEPARATORS = {";", "&", "&&", "||", "|", "(", ")", "{", "}", "\n"}
REDIRECT = re.compile(r"^\d*(<<?|>>?|&>>?|>&|<&)(\d+|-)?$")  # a redirection with its target in the next word
REDIRECT_JOINED = re.compile(r"^\d*(<<?|>>?|&>>?|>&|<&)\S+$")  # `2>/dev/null`, `>&2`
WHOLE_TREE = {".", "./", ":/", ":(top)", ":/."}
GIT_VALUE_OPTS = {"-C", "-c", "--git-dir", "--work-tree", "--namespace", "--exec-path"}
WORKTREE_VALUE_OPTS = {"-b", "-B", "--reason", "--orphan"}
ARCHIVE_VALUE_OPTS = {"-o", "--output", "--prefix", "--format", "--remote", "--exec", "--add-file",
                      "--add-virtual-file"}
CLONE_VALUE_OPTS = {"-o", "--origin", "-b", "--branch", "-u", "--upload-pack", "--reference", "--reference-if-able",
                    "--separate-git-dir", "--depth", "--shallow-since", "--shallow-exclude", "-c", "--config",
                    "--filter", "-j", "--jobs", "--template", "--server-option", "--bundle-uri", "--ref-format"}

REASON = (
    "This writes a whole checkout into a temp folder ({what}). Each file is one file event, and macOS keeps every "
    "event once per watching stream without giving the memory back: on 2026-12-02 copies like this one grew it "
    "until a Mac had to be reset. Keep one tree and move it instead: make one worktree for the task once, outside "
    "the temp folders (`git worktree add ../<repo>-exp REF`), then per experiment "
    "`git -C <it> checkout --detach -f REF && git -C <it> clean -fdx` (git rewrites only the files that differ). "
    "One file: `git show REF:path`. A few folders: `git archive REF -- <paths>`. If a fresh copy is really needed, "
    "put `CMUX_TREE_COPY_OK=<why>` in the command."
)


def strip_comments(cmd: str) -> str:
    """The command without its `#` comments: a `#` that starts a word outside quotes, to the end of its line. A
    comment's apostrophe (`# don't`) would otherwise leave shlex with an open quote, and the command unjudged."""
    out, quote, i, n = [], "", 0, len(cmd)
    while i < n:
        c = cmd[i]
        if quote:
            out.append(c)
            if c == "\\" and quote == '"' and i + 1 < n:
                out.append(cmd[i + 1])
                i += 1
            elif c == quote:
                quote = ""
        elif c == "\\" and i + 1 < n:
            out.append(c + cmd[i + 1])
            i += 1
        elif c in "'\"":
            quote = c
            out.append(c)
        elif c == "#" and (i == 0 or cmd[i - 1] in " \t\n;&|()"):
            while i < n and cmd[i] != "\n":
                i += 1
            continue
        else:
            out.append(c)
        i += 1
    return "".join(out)


def tokens(cmd: str) -> list[str]:
    # Braces are words (`${TMPDIR}/x`, `${d}/wt`); a brace standing alone is a group, read as a separator below.
    lex = shlex.shlex(cmd, posix=True, punctuation_chars=";&|()")
    lex.commenters = ""
    lex.whitespace = " \t\r"
    lex.wordchars += "$`~:%,@+=-./*[]!?#^{}<>"
    return list(lex)


MKTEMP = re.compile(r"\$\(\s*mktemp\b[^()]*\)|`\s*mktemp\b[^`]*`")
SUBST = re.compile(r"\$\([^()]*\)|`[^`]*`")


def split_segments(cmd: str) -> list[list[str]]:
    segs, cur = [], []
    for tok in tokens(cmd.replace("\n", " ; ")):
        if tok in SEPARATORS or (tok and set(tok) <= set(";&|()")):
            if cur:
                segs.append(cur)
            cur = []
            if tok == "|" and segs:
                segs[-1].append("\0pipe")
        else:
            cur.append(tok)
    if cur:
        segs.append(cur)
    out = []
    for seg in segs:  # redirections and their targets are not arguments
        words, skip = [], False
        for w in seg:
            if skip:
                skip = False
            elif REDIRECT.match(w):
                skip = True
            elif not REDIRECT_JOINED.match(w):
                words.append(w)
        out.append(words)
    return out


def segments(cmd: str) -> list[list[str]]:
    """Simple commands, split on ; & && || | parentheses, braces and newlines. A `mktemp` command substitution reads
    as a temp path; any other substitution as one opaque word. A line shlex cannot read (an open quote) is left out,
    so it never hides the lines around it."""
    cmd = SUBST.sub("__subst__", MKTEMP.sub("/tmp/__mktemp__", strip_comments(cmd)))
    try:
        return split_segments(cmd)
    except ValueError:
        segs = []
        for line in cmd.split("\n"):
            try:
                segs += split_segments(line)
            except ValueError:
                continue
        return segs


def is_temp(word: str, temp_vars: set[str], base: str | None = None) -> bool:
    """Whether WORD names a temp folder. A relative WORD is read from BASE (the command's working folder)."""
    if not word:
        return False
    if TEMP_VAR.match(word) or "mktemp" in word:
        return True
    m = re.match(r"^\$\{?([A-Za-z_][A-Za-z0-9_]*)", word)
    if m:
        return m.group(1) in temp_vars
    if not word.startswith(("/", "~")) and base and os.path.isabs(base):
        word = os.path.normpath(os.path.join(base, word))
    if word.startswith(TEMP_ROOTS) or word.rstrip("/") in ("/tmp", "/private/tmp"):
        return True
    tmpdir = os.environ.get("TMPDIR", "")
    return bool(tmpdir and len(tmpdir) > 4 and word.startswith(tmpdir.rstrip("/") + "/"))


def command_start(words: list[str]) -> int:
    """Index of the command word after env assignments and simple wrappers."""
    i = 0
    while i < len(words):
        w = words[i]
        if re.match(r"^[A-Za-z_][A-Za-z0-9_]*=", w):
            i += 1
        elif w in ("env", "command", "nice", "time", "nohup", "exec", "sudo"):
            i += 1
            while i < len(words) and words[i].startswith("-"):
                i += 1
        else:
            return i
    return i


def positionals(args: list[str], value_opts: set[str]) -> tuple[list[str], set[str]]:
    pos, flags, i = [], set(), 0
    while i < len(args):
        a = args[i]
        if a == "--":
            pos += args[i + 1:]
            break
        if a.startswith("-") and a != "-":
            name = a.split("=", 1)[0]
            flags.add(name)
            if name in value_opts and "=" not in a:
                i += 1
        else:
            pos.append(a)
        i += 1
    return pos, flags


def git_sub(words: list[str], cwd: str | None) -> tuple[str, list[str], str | None]:
    """The git subcommand, its arguments, and the folder it runs in (cwd, moved by -C)."""
    i, where = 1, cwd
    while i < len(words) and words[i].startswith("-"):
        if words[i] in GIT_VALUE_OPTS:
            if words[i] == "-C" and i + 1 < len(words):
                c = os.path.expanduser(words[i + 1])
                where = c if os.path.isabs(c) else (os.path.join(where, c) if where else None)
            i += 1
        i += 1
    return (words[i], words[i + 1:], where) if i < len(words) else ("", [], where)


def tar_extract_dest(words: list[str], cwd: str | None) -> str | None:
    """Where a `tar` command extracts to (its -C/--directory, else the cwd), or None when it does not extract."""
    i = command_start(words)
    if i >= len(words) or os.path.basename(words[i]) not in ("tar", "bsdtar", "gtar"):
        return None
    args, extract, dest = words[i + 1:], False, None
    for j, a in enumerate(args):
        if a in ("-x", "--extract", "--get") or (j == 0 and not a.startswith("-") and "x" in a) or \
                (a.startswith("-") and not a.startswith("--") and "x" in a[1:]):
            extract = True
        if a in ("-C", "--directory", "--cd") and j + 1 < len(args):
            dest = args[j + 1]
        elif a.startswith("--directory="):
            dest = a.split("=", 1)[1]
        elif a.startswith("-") and not a.startswith("--") and a.endswith("C") and j + 1 < len(args):
            dest = args[j + 1]  # -xC DIR
    return (dest or cwd or ".") if extract else None


def judge(cmd: str, cwd: str | None = None) -> str | None:
    if "CMUX_TREE_COPY_OK=" in cmd:
        return None
    segs = segments(cmd)
    temp_vars: set[str] = set()
    for seg in segs:  # VAR=$(mktemp -d ...) or VAR=/tmp/x, anywhere in the command
        for w in seg:
            m = re.match(r"^([A-Za-z_][A-Za-z0-9_]*)=(.*)$", w)
            if m and is_temp(m.group(2), temp_vars, cwd):
                temp_vars.add(m.group(1))
    extract = any(dest is not None and is_temp(dest, temp_vars, cwd)
                  for dest in (tar_extract_dest([w for w in s if w != "\0pipe"], cwd) for s in segs))
    for seg in segs:
        words = [w for w in seg if w != "\0pipe"]
        i = command_start(words)
        if i >= len(words):
            continue
        name, args = os.path.basename(words[i]), words[i + 1:]
        if name == "git":
            sub, rest, where = git_sub(words[i:], cwd)
            if sub == "worktree" and rest[:1] == ["add"]:
                pos, flags = positionals(rest[1:], WORKTREE_VALUE_OPTS)
                if "--no-checkout" not in flags and pos and is_temp(pos[0], temp_vars, where):
                    return "git worktree add"
            elif sub == "archive" and extract:
                pos, flags = positionals(rest, ARCHIVE_VALUE_OPTS)
                whole = len(pos) == 1 or (len(pos) > 1 and all(p in WHOLE_TREE for p in pos[1:]))
                if whole and not flags & {"-o", "--output", "--remote", "-l", "--list"}:
                    return "git archive | tar -x"
            elif sub == "clone":
                pos, flags = positionals(rest, CLONE_VALUE_OPTS)
                local = pos and (pos[0].startswith(("/", "./", "../", "~", "file://")) or pos[0] == "." or
                                 os.path.isdir(os.path.join(where or ".", pos[0])))
                if local and len(pos) > 1 and is_temp(pos[1], temp_vars, where) and \
                        not flags & {"--bare", "--mirror", "--no-checkout", "-n"}:
                    return "git clone"
        elif name in ("cp", "rsync", "ditto"):
            pos, flags = positionals(args, {"--exclude", "--include", "-e", "--filter", "-f"} if name == "rsync"
                                     else set())
            short = "".join(f[1:] for f in flags if not f.startswith("--"))
            if name == "ditto" and "c" in short:
                continue  # ditto -c writes one archive file
            if name == "rsync" and ("n" in short or "--dry-run" in flags):
                continue
            recursive = name == "ditto" or bool(flags & {"--recursive", "--archive"}) or any(c in short for c in "Rra")
            if recursive and len(pos) >= 2 and is_temp(pos[-1], temp_vars, cwd):
                for src in pos[:-1]:
                    path = os.path.expanduser(src.rstrip("/") or "/")
                    path = path if os.path.isabs(path) else os.path.join(cwd or ".", path)
                    if os.path.exists(os.path.join(path, ".git")):
                        return f"{name} of a checkout"
    return None


def decide(payload: object) -> str | None:
    if not isinstance(payload, dict):
        return None
    tool_input = payload.get("tool_input") or {}
    if not isinstance(tool_input, dict):
        return None
    cmd = tool_input.get("cmd" if payload.get("tool_name") == "exec_command" else "command")
    if not isinstance(cmd, str):
        return None
    try:
        what = judge(cmd, payload.get("cwd"))
    except Exception:
        return None
    return REASON.format(what=what) if what else None


def main() -> int:
    try:
        payload = json.load(sys.stdin)
    except ValueError:
        return 0
    reason = decide(payload)
    if reason:
        print(json.dumps({"hookSpecificOutput": {"hookEventName": "PreToolUse", "permissionDecision": "deny",
                                                 "permissionDecisionReason": reason}}))
    return 0


if __name__ == "__main__":
    sys.exit(main())
