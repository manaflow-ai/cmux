#!/usr/bin/env python3
"""Keeps the part of an OpenAPI document that cmux-cloud-client uses.

It keeps the operations whose first tag is named in tags.txt, removes the paths that have no
operation left, and keeps only the component schemas that the kept operations reach (through
`$ref`s). It fails when tags.txt names a tag that no operation carries, so a renamed group stops
the refresh and does not drop its routes without a message.

    select_spec.py FULL_SPEC TAGS_FILE OUT_SPEC
"""

import json
import sys
from collections import deque

METHODS = ("get", "put", "post", "delete", "options", "head", "patch", "trace")
PREFIX = "#/components/schemas/"


def refs(value, out):
    if isinstance(value, dict):
        ref = value.get("$ref")
        if isinstance(ref, str) and ref.startswith(PREFIX):
            out.append(ref[len(PREFIX):].replace("~1", "/").replace("~0", "~"))
        for item in value.values():
            refs(item, out)
    elif isinstance(value, list):
        for item in value:
            refs(item, out)


def keep_tags(doc, tags):
    seen = set()
    paths = doc.get("paths") or {}
    for item in paths.values():
        if not isinstance(item, dict):
            continue
        for key in [k for k in item if k in METHODS]:
            operation_tags = (item[key] or {}).get("tags") or [""]
            tag = operation_tags[0]
            seen.add(tag)
            if tag not in tags:
                del item[key]
    for name in [n for n, item in paths.items() if not any(k in METHODS for k in (item or {}))]:
        del paths[name]
    queue = deque()
    refs(paths, queue)
    reached = set()
    schemas = (doc.get("components") or {}).get("schemas") or {}
    while queue:
        name = queue.popleft()
        if name in reached:
            continue
        reached.add(name)
        if name in schemas:
            pending = []
            refs(schemas[name], pending)
            queue.extend(pending)
    for name in [n for n in schemas if n not in reached]:
        del schemas[name]
    return sorted(t for t in tags if t not in seen)


def main(argv):
    if len(argv) != 4:
        print(__doc__.strip().splitlines()[-1].strip(), file=sys.stderr)
        return 64
    with open(argv[1], encoding="utf-8") as handle:
        doc = json.load(handle)
    with open(argv[2], encoding="utf-8") as handle:
        tags = {line.split("#", 1)[0].strip() for line in handle} - {""}
    missing = keep_tags(doc, tags)
    if missing:
        print(f"{argv[2]} names tags no operation carries: {', '.join(missing)}", file=sys.stderr)
        return 1
    with open(argv[3], "w", encoding="utf-8") as handle:
        handle.write(json.dumps(doc, indent=2, ensure_ascii=False) + "\n")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
