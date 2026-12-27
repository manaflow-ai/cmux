#!/usr/bin/env python3
"""Reads the vector paths out of the SF Symbol PDFs export_sf_symbols.swift writes (CGContext PDF pages), as
absolute SVG path data in the page's top-left coordinates. Usage: pdf2path.py DIR > paths.json"""
import json, re, sys, zlib, os

_OBJ_RE = re.compile(rb"(\d+) 0 obj(.*?)endobj", re.S)
_STREAM_RE = re.compile(rb"stream\r?\n(.*)\r?\nendstream", re.S)
_XOBJ_REF_RE = re.compile(rb"/XObject\s*(\d+) 0 R")
_XOBJ_DICT_RE = re.compile(rb"/XObject\s*<<(.*?)>>", re.S)
_XOBJ_ENTRY_RE = re.compile(rb"/(\S+?)\s+(\d+) 0 R")
_RES_REF_RE = re.compile(rb"/Resources\s*(\d+) 0 R")
_RES_DICT_RE = re.compile(rb"/Resources\s*(<<.*>>)", re.S)
_MATRIX_RE = re.compile(rb"/Matrix\s*\[([^\]]*)\]")
_PAGE_RE = re.compile(rb"/Type\s*/Page[^s]")
_MEDIABOX_RE = re.compile(rb"/MediaBox\s*\[([^\]]*)\]")
_CONTENTS_RE = re.compile(rb"/Contents\s*(\d+) 0 R")
_NUM_FIRST_BYTES = frozenset(b"0123456789-.")

def objects(data):
    objs = {}
    for m in _OBJ_RE.finditer(data):
        objs[int(m.group(1))] = m.group(2)
    return objs

def stream_of(body):
    m = _STREAM_RE.search(body)
    if not m:
        return None
    raw = m.group(1)
    if b"/FlateDecode" in body[: body.find(b"stream")]:
        return zlib.decompress(raw)
    return raw

def dict_part(body):
    i = body.find(b"stream")
    return body if i < 0 else body[:i]

def resolve_xobjects(objs, dict_bytes):
    out = {}
    if b"/XObject" not in dict_bytes:
        return out
    m = _XOBJ_REF_RE.search(dict_bytes)
    if m:
        dict_bytes = objs[int(m.group(1))]
    m = _XOBJ_DICT_RE.search(dict_bytes)
    if m:
        for name, num in _XOBJ_ENTRY_RE.findall(m.group(1)):
            out[name.decode()] = int(num)
    return out

def resources_of(objs, dict_bytes):
    if b"/Resources" not in dict_bytes:
        return b""
    m = _RES_REF_RE.search(dict_bytes)
    if m:
        return objs[int(m.group(1))]
    m = _RES_DICT_RE.search(dict_bytes)
    return m.group(1) if m else b""

def mul(a, b):
    a0, a1, a2, a3, a4, a5 = a
    b0, b1, b2, b3, b4, b5 = b
    return (a0 * b0 + a1 * b2, a0 * b1 + a1 * b3, a2 * b0 + a3 * b2, a2 * b1 + a3 * b3,
            a4 * b0 + a5 * b2 + b4, a4 * b1 + a5 * b3 + b5)

def apply(m, x, y):
    return (m[0] * x + m[2] * y + m[4], m[1] * x + m[3] * y + m[5])

TOK = re.compile(rb"/[^\s/\[\]()<>]+|-?\d*\.?\d+(?:[eE]-?\d+)?|[A-Za-z'\"*]+|\[|\]|<<|>>|\([^)]*\)")

def run(objs, content, resources, ctm, fills, depth=0):
    xobjs = resolve_xobjects(objs, resources)
    stack = []
    path = []
    cur = None
    gs = [ctm]
    m = ctm
    num_first = _NUM_FIRST_BYTES
    for t in TOK.findall(content):
        if t[0] in num_first:
            try:
                stack.append(float(t))
                continue
            except ValueError:
                pass
        op = t.decode(errors="replace")
        if op.startswith("/"):
            stack.append(op[1:])
            continue
        n = stack
        if op == "q":
            gs.append(m)
        elif op == "Q":
            m = gs.pop() if len(gs) > 1 else ctm
        elif op == "cm":
            m = mul(tuple(n[-6:]), m)
        elif op == "m":
            cur = apply(m, n[-2], n[-1]); path.append(("M", cur))
        elif op == "l":
            cur = apply(m, n[-2], n[-1]); path.append(("L", cur))
        elif op == "c":
            p = [apply(m, n[-6], n[-5]), apply(m, n[-4], n[-3]), apply(m, n[-2], n[-1])]
            path.append(("C", *p)); cur = p[2]
        elif op == "v":
            p = [cur, apply(m, n[-4], n[-3]), apply(m, n[-2], n[-1])]
            path.append(("C", *p)); cur = p[2]
        elif op == "y":
            p = [apply(m, n[-4], n[-3]), apply(m, n[-2], n[-1]), apply(m, n[-2], n[-1])]
            path.append(("C", *p)); cur = p[2]
        elif op == "h":
            path.append(("Z",))
        elif op == "re":
            x, y, w, h = n[-4:]
            path += [("M", apply(m, x, y)), ("L", apply(m, x + w, y)), ("L", apply(m, x + w, y + h)),
                     ("L", apply(m, x, y + h)), ("Z",)]
        elif op in ("f", "F", "f*", "B", "B*", "b", "b*"):
            if path:
                fills.append({"rule": "evenodd" if op.endswith("*") else "nonzero", "path": path})
            path = []
        elif op in ("n", "S", "s"):
            if op != "n" and path:
                fills.append({"rule": "stroke", "path": path})
            path = []
        elif op == "Do":
            name = n[-1]
            num = xobjs.get(name)
            if num is not None and depth < 8:
                body = objs[num]
                d = dict_part(body)
                if b"/Form" in d:
                    fm = _MATRIX_RE.search(d)
                    fmat = tuple(float(v) for v in fm.group(1).split()) if fm else (1, 0, 0, 1, 0, 0)
                    run(objs, stream_of(body) or b"", resources_of(objs, d) or d, mul(fmat, m), fills, depth + 1)
                elif b"/Image" in d:
                    fills.append({"rule": "image"})
        if op.isalpha() or op in ("f*", "B*", "b*", "'", '"'):
            stack = []
    return fills

def page(path):
    with open(path, "rb") as fh:
        data = fh.read()
    objs = objects(data)
    for num, body in objs.items():
        d = dict_part(body)
        if _PAGE_RE.search(d):
            # A page may inherit its MediaBox from its /Pages parent (CoreGraphics writes it there).
            mb = _MEDIABOX_RE.search(d) or _MEDIABOX_RE.search(data)
            box = [float(v) for v in mb.group(1).split()]
            cm = _CONTENTS_RE.search(d)
            content = stream_of(objs[int(cm.group(1))])
            res = resources_of(objs, d)
            fills = run(objs, content, res, (1, 0, 0, 1, 0, 0), [])
            return box, fills
    raise SystemExit(f"no page in {path}")

def svg(path_ops, height):
    out = []
    append = out.append
    for op in path_ops:
        kind = op[0]
        if kind == "Z":
            append("Z")
        elif kind in "ML":
            p = op[1]
            append(f"{kind}{p[0]:.3f} {height - p[1]:.3f}")
        else:
            p1, p2, p3 = op[1], op[2], op[3]
            append(f"C{p1[0]:.3f} {height - p1[1]:.3f} {p2[0]:.3f} {height - p2[1]:.3f} {p3[0]:.3f} {height - p3[1]:.3f}")
    return " ".join(out)

def main(argv=None):
    argv = sys.argv[1:] if argv is None else argv
    result = {}
    d = argv[0]
    for name in sorted(os.listdir(d)):
        if not name.endswith(".pdf"):
            continue
        box, fills = page(os.path.join(d, name))
        h = box[3]
        result[name[:-4]] = {
            "width": box[2], "height": h,
            "layers": [{"rule": x["rule"], "d": svg(x["path"], h) if "path" in x else ""} for x in fills],
        }
    json.dump(result, sys.stdout, indent=1)


if __name__ == "__main__":
    main()
