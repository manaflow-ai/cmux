#!/usr/bin/env python3
"""check-copy.py COPY.app OUT NIGHTLY.app: exit 1 unless the copy runs OUT's code against production.
Mach-O files are compared by LC_UUID (the seal changes their bytes), others by sha256; bin/cmux must also carry
OUT's commit, and nothing in the copy's Info.plist may name a backend."""
import hashlib, json, os, plistlib, re, subprocess, sys, tempfile
copy, swap, nightly = sys.argv[1:4]
out = os.path.join(swap, "app")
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
for d, _, files in os.walk(out):
    for name in files:
        p = os.path.join(d, name); rel = os.path.relpath(p, out)
        if os.path.islink(p) or "/_CodeSignature/" in rel: continue
        c = os.path.join(copy, rel); n += 1
        if not os.path.exists(c): bad.append("missing " + rel); continue
        if macho(p):
            a, b = uuid(p), uuid(c)
            if not a or a != b: bad.append(f"UUID {rel}: build {a} copy {b}")
            else:
                o = os.path.join(nightly, rel)
                code.append((rel, a[0], os.path.exists(o) and uuid(o) == a))
        elif sha(p) != sha(c): bad.append("differs " + rel)
bin_ = os.path.join(copy, "Contents/Resources/bin")
for l in ("acpmux", "cmux-tui"):
    if os.path.realpath(os.path.join(bin_, l)) != os.path.realpath(os.path.join(bin_, "cmux")): bad.append(f"bin/{l} is not bin/cmux")
for rel, u, same in code: print("ok", u, rel, "(same as the NIGHTLY's)" if same else "(ours)")
for need in ("Contents/MacOS/cmux", "CmuxNextApp.framework/Versions/A/CmuxNextApp", "Contents/Resources/bin/cmux"):
    if not any(r.endswith(need) and not same for r, _, same in code): bad.append(f"{need}: not our build")
def run(*args, app=copy):
    with tempfile.TemporaryDirectory() as home:
        r = subprocess.run([os.path.join(app, "Contents/Resources/bin/cmux"), *args], capture_output=True, text=True, stdin=subprocess.DEVNULL,
                           timeout=60, env={"HOME": home, "PATH": "/usr/bin:/bin"})
    try: return json.loads(r.stdout)
    except ValueError: return {"error": (r.stdout + r.stderr)[:300]}
want = json.load(open(os.path.join(swap, "build.json")))["ref"]
got = run("--version", "--json")
print("bin/cmux says", got.get("build_commit"))
if got.get("build_commit") != want: bad.append(f"bin/cmux is of {got.get('build_commit')}, not {want}")
info = plistlib.load(open(os.path.join(copy, "Contents/Info.plist"), "rb"))
bundle, env = info.get("CFBundleIdentifier", ""), info.get("LSEnvironment", {})
if not bundle.startswith("com.cmuxterm.app.nightly.side-"): bad.append(f"bundle id {bundle}: production is fixed only for a NIGHTLY's side copy")
named = [k for k in env if re.search(r"BACKEND|CLOUD_ENV|API_BASE|ORIGIN|AUTH_|STACK_|_URL$", k)]
if named: bad.append(f"Info.plist names a backend: {named}")
picked = run("cloud", "env", "get", "--json")
print("backend", {k: picked.get(k) for k in ("name", "api_origin", "auth_web_origin", "bundle_id")} if "name" in picked else picked)
if picked.get("name") != "prod": bad.append(f"the copy selects {picked.get('name')}, not prod")
own = run("cloud", "env", "get", "--json", app=nightly)
for k in ("name", "api_origin", "auth_web_origin", "stack_origin", "stack_project_id"):
    if not own.get(k) or picked.get(k) != own.get(k): bad.append(f"backend {k}: copy {picked.get(k)}, the NIGHTLY {own.get(k)}")
print(f"{n} files compared, {len(bad)} wrong"); print("\n".join(bad)); sys.exit(1 if bad else 0)
