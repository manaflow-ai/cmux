#!/usr/bin/env python3
"""Why a live code build's executable exports no module symbol (lib/two-pass.sh live_code_why_unexported).

symbols      stdin: `nm -a BIN`. Prints how many symbols, locals, Swift ones, and the Swift modules by count:
             no locals at all is a stripped binary; Swift under other module names is a pattern miss.
link-inputs  stdin: the executable's link command line. Reads its file list (`-filelist PATH[,DIR]`, or one
             inside an `@RESPONSE` file) and prints how many inputs are LLVM bitcode (an LTO link) and which
             name CmuxNextApp.
"""
import collections
import os
import re
import shlex
import sys

PREFIX = "live-code build:"


def swift_module(name):
    """The first module a Swift mangled name (_$s...) names: its length-prefixed identifier."""
    m = re.match(r"_?\$s(\d+)", name)
    if not m:
        return None
    n, rest = int(m.group(1)), name[m.end():]
    return rest[:n] if len(rest) >= n else None


def symbols(lines):
    total = local = swift = 0
    modules = collections.Counter()
    for line in lines:
        parts = line.split()
        if len(parts) < 2:
            continue
        name, kind = parts[-1], parts[-2]
        total += 1
        if len(kind) == 1 and kind.islower():
            local += 1
        if name.startswith(("_$s", "$s")):
            swift += 1
            module = swift_module(name)
            if module:
                modules[module] += 1
    top = ", ".join(f"{m} {c}" for m, c in modules.most_common(3)) or "none"
    print(f"{PREFIX} nm -a: {total} symbols, {local} local{' (stripped)' if total and not local else ''}, "
          f"{swift} Swift; Swift modules by count: {top}")


def file_list_paths(words, base):
    """Every input path the link names through a file list, an @response file included."""
    paths = []
    for i, word in enumerate(words):
        if word == "-filelist" and i + 1 < len(words):
            spec = words[i + 1]
            path, _, prefix = spec.partition(",")
            try:
                for line in open(path, errors="surrogateescape"):
                    line = line.strip()
                    if line:
                        paths.append(os.path.join(prefix, line) if prefix else line)
            except OSError:
                print(f"{PREFIX} link file list {path}: unreadable")
        elif word.startswith("@") and len(word) > 1:
            path = word[1:]
            try:
                inner = shlex.split(open(path, errors="surrogateescape").read())
            except (OSError, ValueError):
                print(f"{PREFIX} link response file {path}: unreadable")
                continue
            paths += [w for w in inner if w.endswith((".o", ".a")) and not w.startswith("-")]
            paths += file_list_paths(inner, base)
    return paths


def kind(path):
    try:
        with open(path, "rb") as f:
            head = f.read(4)
    except OSError:
        return "unreadable"
    return "bitcode" if head in (b"BC\xc0\xde", b"\xde\xc0\x17\x0b") else "object"


def link_inputs(text):
    try:
        words = shlex.split(text)
    except ValueError:
        words = text.split()
    paths = file_list_paths(words, os.getcwd())
    if not paths:
        forms = [w for w in words if w == "-filelist" or w.startswith("@")]
        print(f"{PREFIX} link file list: none read (forms on the line: {' '.join(forms) or 'none'})")
        return
    kinds = [kind(p) for p in paths]
    print(f"{PREFIX} link file list: {len(paths)} inputs, {kinds.count('bitcode')} LLVM bitcode (an LTO link), "
          f"{kinds.count('unreadable')} unreadable")
    app = [(k, p) for p, k in zip(paths, kinds) if "CmuxNextApp" in p]
    print(f"{PREFIX} inputs naming CmuxNextApp: {len(app)}")
    for k, p in app[:10]:
        print(f"  {k}: {p.rsplit('/', 1)[-1]}")


def main():
    mode = sys.argv[1] if len(sys.argv) > 1 else ""
    data = sys.stdin.buffer.read().decode("utf-8", "surrogateescape")
    if mode == "symbols":
        symbols(data.splitlines())
    elif mode == "link-inputs":
        link_inputs(data.strip().splitlines()[-1] if data.strip() else "")
    else:
        sys.exit("usage: why_unexported.py symbols|link-inputs < input")


if __name__ == "__main__":
    main()
