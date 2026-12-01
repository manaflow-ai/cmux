#!/usr/bin/env python3
"""snap.py DIR: print a JSON snapshot of the folder that holds DIR (its git top, else DIR)."""
import hashlib, json, os, subprocess, sys
d = os.path.realpath(sys.argv[1])
def git(*a, cwd=d):
    r = subprocess.run(["git", "-c", "core.fsmonitor=false", *a], cwd=cwd, capture_output=True, text=True)
    return r.stdout.strip() if r.returncode == 0 else None
out = {"cwd": d, "exists": os.path.isdir(d)}
top = git("rev-parse", "--show-toplevel") if out["exists"] else None
root = top or d
out["top"] = top
if top:
    out["branch"] = git("symbolic-ref", "-q", "--short", "HEAD", cwd=top)
    out["head"] = git("rev-parse", "HEAD", cwd=top)
    out["origin"] = git("remote", "get-url", "origin", cwd=top)
    out["status"] = sorted((git("status", "--porcelain=v1", "--ignored", "--untracked-files=all", cwd=top) or "").splitlines())[:400]
    out["stash"] = len((git("stash", "list", cwd=top) or "").splitlines())
    out["submodules"] = (git("submodule", "status", cwd=top) or "").splitlines()
    out["worktrees"] = len((git("worktree", "list", cwd=top) or "").splitlines())
    out["branches"] = sorted((git("for-each-ref", "--format=%(refname:short)", "refs/heads", cwd=top) or "").splitlines())
    out["gitdir_is_file"] = os.path.isfile(os.path.join(top, ".git"))
files = {}
n = 0
if out["exists"]:
    for base, dirs, names in os.walk(root, followlinks=False):
        rel = os.path.relpath(base, root)
        if ".git" in dirs: dirs.remove(".git")
        keep = []
        for x in dirs:
            p = os.path.join(base, x)
            r = os.path.normpath(os.path.join(rel, x))
            if os.path.islink(p): files[r] = "L:" + os.readlink(p)
            else: keep.append(x)
        dirs[:] = keep
        if not names and not dirs and rel != ".": files[os.path.normpath(rel) + "/"] = "D"
        for x in names:
            p = os.path.join(base, x); r = os.path.normpath(os.path.join(rel, x)); n += 1
            if x == ".git": files[r] = "GITFILE"; continue
            if os.path.islink(p): files[r] = "L:" + os.readlink(p); continue
            st = os.stat(p)
            if n > 5000 or st.st_size > 64 << 20: files[r] = "S:%d" % st.st_size  # big trees: size only
            else:
                h = hashlib.sha256(open(p, "rb").read()).hexdigest()[:16]
                files[r] = ("X:" if st.st_mode & 0o100 else "F:") + h
out["count"] = len(files)
# keep the listing bounded: big trees are summarized per top-level entry
if len(files) > 3000:
    agg = {}
    for k in files: agg[k.split("/")[0]] = agg.get(k.split("/")[0], 0) + 1
    out["files_by_top"] = agg; out["digest"] = hashlib.sha256(json.dumps(sorted(files.items())).encode()).hexdigest()[:16]
else:
    out["files"] = files
print(json.dumps(out))
