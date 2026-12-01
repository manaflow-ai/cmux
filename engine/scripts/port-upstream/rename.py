#!/usr/bin/env python3
# Copyright 2026 Manaflow, Inc.
# SPDX-License-Identifier: GPL-3.0-or-later
"""Apply the engine rename map (engine/UPSTREAM.md) to files copied from upstream.

  rename.py [--paths] FILE_OR_DIR ...

Rewrites text files in place and, with --paths, renames files and directories
whose names carry upstream identifiers. Run it over a copied upstream file or a
patch before applying an upstream fix. Upstream URLs (domains, the upstream
GitHub repository) are left as they are so scripts/check-engine-no-upstream.sh
flags each one for a deliberate replacement.
"""

from __future__ import annotations

import os
import re
import sys

SKIP_NAMES = {"LICENSE", "UPSTREAM.md"}
SKIP_DIRS = {"node_modules", ".git", "patches", "port-upstream", "dist"}

# Kept verbatim so the upstream scan reports them.
PROTECT = [
    re.compile(r"pingdotgg/t3code"),
    re.compile(r"[A-Za-z0-9.-]*t3\.codes"),
    re.compile(r"t3\.chat\b"),
    re.compile(r"t3\.tools\b"),
]

PHRASES = [
    ("T3 Code", "cmux"),
    ("T3 Connect", "cmux relay"),
    ("T3-Connect", "cmux-relay"),
    ("T3 Chat", "cmux chat"),
    ("T3-Chat", "cmux-chat"),
    ("T3 Tools", "cmux"),
]

LITERALS = [
    ("com.t3tools.t3code", "com.cmuxterm.engine"),
    ("@t3tools/", "@cmux-engine/"),
    ("t3tools", "cmux-engine"),
    ("VITE_T3CODE_", "VITE_CMUX_ENGINE_"),
    ("T3CODE_", "CMUX_ENGINE_"),
    ("T3CODE", "CMUX_ENGINE"),
    (".well-known/t3", ".well-known/cmux"),
    ("x-t3-", "x-cmux-"),
    ("X-T3-", "X-Cmux-"),
    ("urn:t3:", "urn:cmux-engine:"),
    ("t3code://", "cmux-engine://"),
    ("t3[-_ ]?code", "cmux[-_ ]?engine"),
    ("t3[-_]?code", "cmux[-_]?engine"),
    ("t3[-_]code", "cmux[-_]engine"),
    ("mcp__t3-code__", "mcp__cmux-engine__"),
    ("mcp__t3_code__", "mcp__cmux_engine__"),
    ("t3-code", "cmux-engine"),
    ("t3_code", "cmux_engine"),
    ("T3_CODE", "CMUX_ENGINE"),
    ("T3Code", "CmuxEngine"),
    ("t3Code", "cmuxEngine"),
    ("__t3code", "__cmux_engine"),
    ("t3code_", "cmux_engine_"),
    ("t3code", "cmux-engine"),
    ("T3CHAT", "CMUX_CHAT"),
    ("T3_CHAT", "CMUX_CHAT"),
    ("T3Chat", "CmuxChat"),
    ("t3Chat", "cmuxChat"),
    ("t3chat", "cmuxchat"),
    ("t3-chat", "cmux"),
]

HEADER = re.compile(r"(?<![A-Za-z0-9])T3-(?=[A-Z])")
GENERIC = re.compile(r"(?<![A-Za-z0-9])[Tt]3(?![0-9a-z])|(?<=[a-z])T3(?![0-9a-z])")
TOKEN_CHARS = re.compile(r"[A-Za-z0-9_]")


def _generic(text: str) -> str:
    def repl(m: re.Match) -> str:
        s, e = m.start(), m.end()
        word = m.group(0)
        prev = text[s - 1] if s > 0 else ""
        # "\nT3 threads" inside a string literal: the escape is a boundary, not camel case.
        escaped = prev.isalpha() and s >= 2 and text[s - 2] == "\\"
        a = s
        if not escaped:
            while a > 0 and TOKEN_CHARS.match(text[a - 1]):
                a -= 1
        b = e
        while b < len(text) and TOKEN_CHARS.match(text[b]):
            b += 1
        token = text[a:b]
        if word == "T3":
            if token == "T3":
                return "cmux"
            letters = [c for c in token if c.isalpha()]
            return "ENGINE" if all(c.isupper() for c in letters) else "Engine"
        return "cmux-engine" if token == "t3" else "engine"

    return GENERIC.sub(repl, text)


def rename_text(text: str, translations: bool = False) -> str:
    saved: list[str] = []

    def protect(m: re.Match) -> str:
        saved.append(m.group(0))
        return f"\x00{len(saved) - 1}\x00"

    for pattern in PROTECT:
        text = pattern.sub(protect, text)
    for old, new in PHRASES:
        text = text.replace(old, new)
    for old, new in LITERALS:
        text = text.replace(old, new)
    text = re.sub(r"__t3(?=[a-z])", "__cmux", text)
    if not translations:
        text = HEADER.sub("Cmux-", text)
    text = _generic(text)
    return re.sub(r"\x00(\d+)\x00", lambda m: saved[int(m.group(1))], text)


def rename_name(name: str) -> str:
    return rename_text(name)


def iter_files(root: str):
    if os.path.isfile(root):
        yield root
        return
    for dirpath, dirnames, filenames in os.walk(root):
        dirnames[:] = [d for d in dirnames if d not in SKIP_DIRS]
        for f in filenames:
            yield os.path.join(dirpath, f)


def main(argv: list[str]) -> int:
    do_paths = "--paths" in argv
    roots = [a for a in argv if a != "--paths"]
    changed = 0
    for root in roots:
        for path in list(iter_files(root)):
            if os.path.basename(path) in SKIP_NAMES:
                continue
            with open(path, "rb") as fh:
                raw = fh.read()
            if b"\x00" in raw:
                continue
            try:
                text = raw.decode("utf-8")
            except UnicodeDecodeError:
                continue
            if path.endswith("pnpm-lock.yaml"):
                new = text.replace("@t3tools/", "@cmux-engine/")
            else:
                new = rename_text(text, translations="/i18n/translations/" in path)
            if new != text:
                with open(path, "w", encoding="utf-8") as fh:
                    fh.write(new)
                changed += 1
        if do_paths and os.path.isdir(root):
            for dirpath, dirnames, filenames in os.walk(root, topdown=False):
                if any(part in SKIP_DIRS for part in dirpath.split(os.sep)):
                    continue
                for name in filenames + dirnames:
                    new_name = rename_name(name)
                    if new_name != name:
                        os.rename(os.path.join(dirpath, name), os.path.join(dirpath, new_name))
                        print(f"renamed {os.path.join(dirpath, name)} -> {new_name}")
    print(f"rename.py: rewrote {changed} files", file=sys.stderr)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
