#!/usr/bin/env python3
"""check-copy.py COPY.app OUT NIGHTLY.app: exit 1 unless the copy runs OUT's code. Mach-O files by LC_UUID, others by sha256.
Also fails when a CmuxNext binary or bin/cmux of the copy still has the NIGHTLY's UUID."""
import hashlib, os, re, subprocess, sys
copy, out, nightly = sys.argv[1], os.path.join(sys.argv[2], "app"), sys.argv[3]
def uuid(p):
    t = subprocess.run(["dwarfdump", "--uuid", p], capture_output=True, text=True, stdin=subprocess.DEVNULL).stdout
    return sorted(re.findall(r"UUID: ([0-9A-F-]{36})", t))
def macho(p):
    with open(p, "rb") as f: return f.read(4) in (b"\xcf\xfa\xed\xfe", b"\xca\xfe\xba\xbe")
def sha(p):
    h = hashlib.sha256()
    with open(p, "rb") as f:
        for b in iter(lambda: f.read(1 << 20), b""): h.update(b)
    return h.hexdigest()
bad, n, code = [], 0, []
for d, dirs, files in os.walk(out):
    for name in files:
        p = os.path.join(d, name); rel = os.path.relpath(p, out)
        if os.path.islink(p) or "/_CodeSignature/" in rel: continue
        c = os.path.join(copy, rel); n += 1
        if not os.path.exists(c): bad.append("missing " + rel); continue
        if macho(p):
            a, b = uuid(p), uuid(c)
            if not a or a != b: bad.append(f"UUID {rel}: build {a} copy {b}")
            else:
                same = os.path.exists(os.path.join(nightly, rel)) and uuid(os.path.join(nightly, rel)) == a
                code.append((rel, a[0], same))
        elif sha(p) != sha(c): bad.append("differs " + rel)
b = os.path.join(copy, "Contents/Resources/bin")
for l in ("acpmux", "cmux-tui"):
    if os.path.realpath(os.path.join(b, l)) != os.path.realpath(os.path.join(b, "cmux")): bad.append(f"bin/{l} is not bin/cmux")
for rel, u, same in code: print("ok", u, rel, "(same as the NIGHTLY's)" if same else "(ours)")
for must in ("Contents/MacOS/cmux", "Contents/Resources/bin/cmux"):
    if not any(r == must for r, _, _ in code): bad.append("not compared " + must)
for need in ("CmuxNextApp.framework", "Resources/bin/cmux"):
    if not any(need in r and not same for r, _, same in code): bad.append(f"{need}: not our build")
print(f"{n} files compared, {len(bad)} wrong"); print("\n".join(bad)); sys.exit(1 if bad else 0)
