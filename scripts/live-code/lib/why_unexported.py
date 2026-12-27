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
_LOWER_ASCII = frozenset("abcdefghijklmnopqrstuvwxyz")
_BITCODE_MAGIC = frozenset((b"BC\xc0\xde", b"\xde\xc0\x17\x0b"))


def swift_module(name):
    """The first module a Swift mangled name (_$s...) names: its length-prefixed identifier."""
    if name.startswith("_$s"):
        i = 3
    elif name.startswith("$s"):
        i = 2
    else:
        return None
    ln = len(name)
    j = i
    while j < ln and "0" <= name[j] <= "9":
        j += 1
    if j == i:
        return None
    end = j + int(name[i:j])
    return name[j:end] if end <= ln else None


def symbols(lines):
    total = local = swift = 0
    modules = {}
    modules_get = modules.get
    lower_ascii = _LOWER_ASCII
    for line in lines:
        parts = line.rsplit(None, 2)
        if len(parts) < 2:
            continue
        name, sym_kind = parts[-1], parts[-2]
        total += 1
        if sym_kind in lower_ascii or (len(sym_kind) == 1 and sym_kind.islower()):
            local += 1
        if name.startswith("_$s"):
            swift += 1
            ln = len(name)
            j = 3
            while j < ln and "0" <= name[j] <= "9":
                j += 1
            if j > 3:
                end = j + int(name[3:j])
                if end <= ln and end > j:
                    mod = name[j:end]
                    modules[mod] = modules_get(mod, 0) + 1
        elif name.startswith("$s"):
            swift += 1
            ln = len(name)
            j = 2
            while j < ln and "0" <= name[j] <= "9":
                j += 1
            if j > 2:
                end = j + int(name[2:j])
                if end <= ln and end > j:
                    mod = name[j:end]
                    modules[mod] = modules_get(mod, 0) + 1
    top = ", ".join(f"{m} {c}" for m, c in collections.Counter(modules).most_common(3)) or "none"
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
                with open(path, errors="surrogateescape") as f:
                    for line in f:
                        line = line.strip()
                        if line:
                            paths.append(os.path.join(prefix, line) if prefix else line)
            except OSError:
                print(f"{PREFIX} link file list {path}: unreadable")
        elif word.startswith("@") and len(word) > 1:
            path = word[1:]
            try:
                with open(path, errors="surrogateescape") as f:
                    inner = shlex.split(f.read())
            except (OSError, ValueError):
                print(f"{PREFIX} link response file {path}: unreadable")
                continue
            paths += [w for w in inner if w.endswith((".o", ".a")) and not w.startswith("-")]
            paths += file_list_paths(inner, base)
    return paths


def kind(path):
    try:
        fd = os.open(path, os.O_RDONLY)
        try:
            head = os.read(fd, 4)
        finally:
            os.close(fd)
    except OSError:
        return "unreadable"
    return "bitcode" if head in _BITCODE_MAGIC else "object"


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
