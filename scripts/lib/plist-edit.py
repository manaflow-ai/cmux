#!/usr/bin/env python3
"""Applies a list of Info.plist edits in one process (scripts/reload.sh's tagged-app identity edits).

Usage: plist-edit.py PLIST OP [ARGS] [OP [ARGS] ...], applied in order, then written once in the plist's own
format (XML or binary). Each OP is what the one PlistBuddy command it replaces did:
  set-string KEY VALUE   Set :KEY VALUE, else Add :KEY string VALUE
  set-bool KEY VALUE     Add :KEY bool VALUE (true/false, yes/no, 1/0), replacing any value
  delete KEY             Delete :KEY; a missing key is fine
  ensure-dict KEY        Add :KEY dict when KEY is missing
  set-if-present KEY VALUE  Set :KEY VALUE only when KEY exists (no Add)
KEY is colon-separated, PlistBuddy's own path; a number picks an array item.
reload.sh used to run about 50 PlistBuddy processes per tagged build, one per key (cmux#77567: "post-build checks
~15 s").
"""
import plistlib
import sys

ARITY = {"set-string": 2, "set-bool": 2, "delete": 1, "ensure-dict": 1, "set-if-present": 2}


def walk(root, parts):
    node = root
    for part in parts:
        if isinstance(node, list):
            if not part.isdigit() or int(part) >= len(node):
                return None
            node = node[int(part)]
        elif isinstance(node, dict):
            if part not in node:
                return None
            node = node[part]
        else:
            return None
    return node


def parent_of(root, key, op):
    parts = key.split(":")
    parent = walk(root, parts[:-1])
    if not isinstance(parent, (dict, list)):
        raise SystemExit(f"plist-edit: {op} :{key}: no container at :{':'.join(parts[:-1])}")
    return parent, parts[-1]


def has(parent, leaf):
    if isinstance(parent, list):
        return leaf.isdigit() and int(leaf) < len(parent)
    return leaf in parent


def put(parent, leaf, value, op, key):
    if isinstance(parent, list):
        if not leaf.isdigit() or int(leaf) > len(parent):
            raise SystemExit(f"plist-edit: {op} :{key}: no array item {leaf}")
        if int(leaf) == len(parent):
            parent.append(value)
        else:
            parent[int(leaf)] = value
    else:
        parent[leaf] = value


def boolean(text, key):
    low = text.strip().lower()
    if low in ("true", "yes", "1"):
        return True
    if low in ("false", "no", "0"):
        return False
    raise SystemExit(f"plist-edit: set-bool :{key}: {text!r} is not a bool")


def main(argv):
    if len(argv) < 2:
        raise SystemExit(__doc__)
    path, args = argv[1], argv[2:]
    with open(path, "rb") as f:
        data = f.read()
    fmt = plistlib.FMT_BINARY if data.startswith(b"bplist") else plistlib.FMT_XML
    root = plistlib.loads(data)
    i = 0
    while i < len(args):
        op = args[i]
        if op not in ARITY or i + ARITY[op] > len(args) - 1:
            raise SystemExit(f"plist-edit: {op!r} at argument {i + 1}: unknown or missing its arguments")
        key, rest = args[i + 1], args[i + 2:i + 1 + ARITY[op]]
        i += 1 + ARITY[op]
        if op in ("set-if-present", "delete") and not isinstance(walk(root, key.split(":")[:-1]), (dict, list)):
            continue  # PlistBuddy's Set or Delete of a missing entry failed, and reload.sh ignored that
        parent, leaf = parent_of(root, key, op)
        if op == "set-string":
            put(parent, leaf, rest[0], op, key)
        elif op == "set-bool":
            put(parent, leaf, boolean(rest[0], key), op, key)
        elif op == "delete":
            if has(parent, leaf):
                if isinstance(parent, list):
                    del parent[int(leaf)]
                else:
                    del parent[leaf]
        elif op == "ensure-dict":
            if not has(parent, leaf):
                put(parent, leaf, {}, op, key)
        elif op == "set-if-present":
            if has(parent, leaf):
                put(parent, leaf, rest[0], op, key)
    out = plistlib.dumps(root, fmt=fmt, sort_keys=False)
    if out != data:
        with open(path, "wb") as f:
            f.write(out)


if __name__ == "__main__":
    main(sys.argv)
