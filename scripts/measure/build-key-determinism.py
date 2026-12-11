#!/usr/bin/env python3
"""build-key-determinism.py: is a Rust unit's cache key the same on every machine and at every checkout path?

Leo, 2026-12-11: "we should honestly be able to predict compile cache hits faster than the compiles themselves and
iterate faster there, faster than real time. we need mor ehelpers investigating this."

It builds cargo PACKAGES in the cmux-tui workspace once per VARIANT, each in its own copy of the checkout and its own
target dir, through itself as RUSTC_WRAPPER. Per rustc unit it records what a content cache (sccache, kache) keys
on: the arguments with the checkout root, target dir, CARGO_HOME and HOME replaced by tokens, the CARGO_* env and
every env var rustc's dep-info names (env!/option_env!), the bytes of every source file in the dep-info, and the
bytes of every --extern input. Two units with one key are a hit for a path-normalized cache. It also hashes each
unit's outputs, so an output that differs for the same key (embedded path, time) is named too.

Variants (comma separated, each builds once):
  path-a, path-b   the same commit at two checkout paths (the cross-path and cross-machine case)
  edit             path-a's commit with one appended comment in EDIT_FILE (the one-file edit)
  commit:SHA       another commit (NIGHTLY after NIGHTLY: the previous nightly's commit)

  scripts/measure/build-key-determinism.py [variants=path-a,path-b] [packages=acpmux] [edit=FILE] [out=DIR]
  scripts/measure/build-key-determinism.py compare A.json B.json     # two keys files, e.g. from two machines
  scripts/measure/build-key-determinism.py check A.json B.json        # exit 1 when a unit's key differs

On the fleet: cmux-ci run --class light --measurement --os linux --timeout 7200 \
    --script scripts/measure/build-key-determinism.py --ref SHA [--arg variants=path-a,path-b]
Prints BKD-ROW {json} per compared pair and BKD-KEYS-B64 lines (gzip base64 of each variant's keys) so a
second machine's keys can be compared with `compare`.
"""
import base64, gzip, hashlib, json, os, re, shutil, subprocess, sys, tempfile, time
from pathlib import Path

ENV_SKIP = {"CARGO_MAKEFLAGS", "CARGO_TARGET_TMPDIR", "CARGO_BUILD_JOBS", "CARGO_HOME", "CARGO_TARGET_DIR"}


def sha(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()[:20]


def file_sha(path: str) -> str:
    try:
        with open(path, "rb") as f:
            return sha(f.read())
    except OSError:
        return "missing"


def roots():
    out = []
    for item in os.environ.get("BKD_ROOTS", "").split("\x1f"):
        if "=" in item:
            tok, path = item.split("=", 1)
            if path:
                out.append((path.rstrip("/"), tok))
    out.sort(key=lambda p: -len(p[0]))
    return out


def norm(text: str, rs) -> str:
    for path, tok in rs:
        text = text.replace(path, tok)
    return text


def parse_depinfo(path: Path):
    deps, envs = [], {}
    try:
        lines = path.read_text(errors="replace").splitlines()
    except OSError:
        return deps, envs
    for line in lines:
        if line.startswith("# env-dep:"):
            kv = line[len("# env-dep:"):]
            k, _, v = kv.partition("=")
            envs[k] = v if _ else None
        elif line and not line.startswith("#") and ":" in line and not deps:
            target, _, rest = line.partition(": ")
            deps = [d.replace("\\ ", " ") for d in re.split(r"(?<!\\) ", rest.strip()) if d]
    return deps, envs


def wrap(argv):
    rustc, args = argv[0], argv[1:]
    t0 = time.time()
    rc = subprocess.call([rustc] + args)
    secs = round(time.time() - t0, 3)
    log = os.environ.get("BKD_LOG")
    if rc != 0 or not log or "--crate-name" not in args or "___" in args:
        return rc
    a = dict()
    for i, x in enumerate(args[:-1]):
        if x in ("--crate-name", "--out-dir", "--target"):
            a[x] = args[i + 1]
    extra = ""
    ctypes, externs, feats = [], [], []
    for i, x in enumerate(args):
        nxt = args[i + 1] if i + 1 < len(args) else ""
        if x == "-C" and nxt.startswith("extra-filename="):
            extra = nxt.split("=", 1)[1]
        if x == "--crate-type":
            ctypes.append(nxt)
        if x == "--extern" and "=" in nxt:
            externs.append(nxt.split("=", 1)[1])
        if x == "--cfg" and nxt.startswith("feature="):
            feats.append(nxt)
    name, outdir = a.get("--crate-name", "?"), a.get("--out-dir", ".")
    rs = roots()
    deps, envdeps = parse_depinfo(Path(outdir) / f"{name}{extra}.d")
    env = {k: v for k, v in os.environ.items() if k.startswith("CARGO_") and k not in ENV_SKIP}
    for k in envdeps:
        env[k] = os.environ.get(k)
    env_n = {k: (norm(v, rs) if v is not None else None) for k, v in sorted(env.items())}
    srcs = {norm(os.path.abspath(d), rs): file_sha(d) for d in deps}
    # A dependency is keyed by its producer's key (what a populated cache returns for it: the first machine's
    # bytes), and separately by its bytes here (what a cache that hashes --extern files sees after a local miss).
    producers = {}
    try:
        with open(log) as f:
            for line in f:
                r = json.loads(line)
                for o in r.get("out_paths", []):
                    producers[o] = r["key"]
    except OSError:
        pass
    ext_bytes = {norm(str(Path(e).resolve()), rs): file_sha(e) for e in externs}
    ext = {k: producers.get(k, "bytes:" + v) for k, v in ext_bytes.items()}
    args_n = [norm(x, rs) for x in args]
    parts = {"args": args_n, "env": env_n, "srcs": srcs, "externs": ext,
             "cwd": norm(os.getcwd(), rs)}
    outs, out_paths = {}, []
    for p in sorted(Path(outdir).glob(f"*{name}{extra}*")):
        if p.is_file() and not p.name.endswith(".d"):
            outs[p.name] = file_sha(str(p))
            out_paths.append(norm(str(p.resolve()), rs))
    pkg = f"{os.environ.get('CARGO_PKG_NAME','?')}@{os.environ.get('CARGO_PKG_VERSION','?')}"
    unit = f"{pkg}:{name}:{','.join(ctypes) or 'bin'}:{a.get('--target','host')}:{sha(' '.join(sorted(feats)).encode())[:6]}"
    if "build_script_build" in name or name.startswith("build_script_"):
        unit += ":build-script"
    bparts = dict(parts, externs=ext_bytes)
    rec = {"unit": unit, "key": sha(json.dumps(parts, sort_keys=True).encode()),
           "bkey": sha(json.dumps(bparts, sort_keys=True).encode()), "out_paths": out_paths, "secs": secs,
           "comp": {k: sha(json.dumps(v, sort_keys=True).encode()) for k, v in parts.items()},
           "parts": parts, "outs": outs}
    with open(log, "a") as f:
        f.write(json.dumps(rec) + "\n")
    return rc


def load(path):
    units = {}
    for line in Path(path).read_text().splitlines():
        if line.strip():
            r = json.loads(line)
            units[r["unit"]] = r
    chain_keys(units)
    return units


def chain_keys(units):
    """Each unit's key over its own inputs and its dependencies' keys (what a cache that the first machine
    populated returns for them), computed after the build: with pipelined compilation a unit starts on its
    dependency's rmeta before that dependency's rustc has exited and logged."""
    producer = {o: u for u, r in units.items() for o in r.get("out_paths", [])}
    keys = {}

    def key(u, depth=0):
        if u in keys:
            return keys[u]
        r = units[u]
        parts = dict(r["parts"])
        ext = {}
        for path, value in parts["externs"].items():
            dep = producer.get(path)
            ext[path] = key(dep, depth + 1) if dep and dep != u and depth < 200 else value
        parts["externs"] = ext
        comp = {k: sha(json.dumps(v, sort_keys=True).encode()) for k, v in parts.items()}
        keys[u] = sha(json.dumps(parts, sort_keys=True).encode())
        r["key"], r["comp"], r["parts"] = keys[u], comp, parts
        return keys[u]

    for u in units:
        key(u)


def compare(a, b):
    """Per unit of b: hit when a has the unit with the same key. A miss is a root cause when only args, env or
    sources differ and the externs agree; a cascade when only the externs (a dependency's output) differ."""
    hit, miss, roots_, cascades, out_diff = 0, [], {}, 0, []
    for u, rb in sorted(b.items()):
        ra = a.get(u)
        if ra is None:
            miss.append({"unit": u, "why": "new-unit"})
            continue
        if ra["key"] == rb["key"]:
            hit += 1
            if ra["outs"] != rb["outs"]:
                out_diff.append(u)
            continue
        diff = [k for k in rb["comp"] if ra["comp"].get(k) != rb["comp"][k]]
        detail = {}
        pa, pb = ra["parts"], rb["parts"]
        if "env" in diff:
            detail["env"] = sorted(k for k in set(pa["env"]) | set(pb["env"]) if pa["env"].get(k) != pb["env"].get(k))
        if "args" in diff:
            sa, sb = set(pa["args"]), set(pb["args"])
            detail["args"] = sorted(sb - sa)[:6] + ["-"] + sorted(sa - sb)[:6]
        if "srcs" in diff:
            detail["srcs"] = sorted(k for k in set(pa["srcs"]) | set(pb["srcs"]) if pa["srcs"].get(k) != pb["srcs"].get(k))[:8]
        if "cwd" in diff:
            detail["cwd"] = [pa["cwd"], pb["cwd"]]
        kind = "cascade" if diff == ["externs"] else "root"
        if kind == "cascade":
            cascades += 1
        else:
            roots_[u] = {"differs": diff, **detail}
        miss.append({"unit": u, "why": kind, "differs": diff})
    n = len(b)
    bhits = sum(1 for u, rb in b.items() if u in a and a[u].get("bkey") == rb.get("bkey"))
    # Compile seconds: what the misses cost (b's own time per unit), so a miss of cmux-tui-lib counts as what it is.
    total = sum(r.get("secs", 0) for r in b.values())
    hit_secs = sum(r.get("secs", 0) for u, r in b.items() if u in a and a[u]["key"] == r["key"])
    return {"units": n, "hits": hit, "byte_extern_hits": bhits,
            "compile_secs": round(total, 1), "hit_secs_pct": round(100.0 * hit_secs / total, 1) if total else None, "hit_pct": round(100.0 * hit / n, 1) if n else 0.0,
            "misses": len(miss), "root_misses": len(roots_), "cascade_misses": cascades,
            "same_key_different_output": len(out_diff), "roots": roots_,
            "out_diff_units": out_diff[:40], "miss_units": [m["unit"] for m in miss]}


def sh(cmd, **kw):
    print("+", " ".join(cmd), flush=True)
    return subprocess.run(cmd, check=True, **kw)


def populate_submodules(root: Path, tree: Path):
    """A worktree has empty submodules (ghostty-next feeds ghostty-vt-sys). Clone each populated submodule of the
    job's checkout into the tree (--shared: no copy of objects) at the commit the tree's own gitlink pins."""
    out = subprocess.run(["git", "-C", str(root), "config", "-f", ".gitmodules", "--get-regexp", r"\.path$"],
                         capture_output=True, text=True).stdout
    for line in out.splitlines():
        sub = line.split()[1]
        src = root / sub
        if not (src / ".git").exists():
            continue
        pin = subprocess.run(["git", "-C", str(tree), "ls-tree", "HEAD", sub], capture_output=True, text=True).stdout.split()
        dst = tree / sub
        shutil.rmtree(dst, ignore_errors=True)
        sh(["git", "clone", "-q", "--shared", "--no-checkout", str(src), str(dst)])
        want = pin[2] if len(pin) >= 3 else "HEAD"
        if subprocess.run(["git", "-C", str(dst), "checkout", "-q", "--detach", want]).returncode != 0:
            print(f"BKD-NOTE submodule {sub}: {want} not in the job checkout; using its HEAD", flush=True)
            sh(["git", "-C", str(dst), "checkout", "-q", "--detach", "HEAD"])


def run(opts):
    root = Path(subprocess.check_output(["git", "rev-parse", "--show-toplevel"], text=True).strip())
    head = subprocess.check_output(["git", "-C", str(root), "rev-parse", "HEAD"], text=True).strip()
    os.environ["PATH"] = f"{Path.home()}/.cargo/bin:" + os.environ["PATH"]
    if not shutil.which("cargo") and (root / "scripts/install-rust-ci.sh").exists():
        sh([str(root / "scripts/install-rust-ci.sh")])
    work = Path(opts.get("out") or tempfile.mkdtemp(prefix="bkd-"))
    work.mkdir(parents=True, exist_ok=True)
    work = work.resolve()
    variants = opts.get("variants", "path-a,path-b").split(",")
    packages = opts.get("packages", "acpmux").split(",")
    edit = opts.get("edit", "cmux-tui/crates/cmux-bounded/src/lib.rs")
    profile = opts.get("profile", "dev")
    verb = opts.get("cmd", "build")
    bins = opts.get("bins", "") == "1"
    # stamp=1: stamp each build with its commit as the nightly and release builds do (nightly.yml,
    # nightly-steps/app-build-fast-cmux-tui.sh, macos-cross.sh), so commit-to-commit misses show the stamps' cost.
    stamp = opts.get("stamp", "") == "1"
    cargo_home = os.environ.get("CARGO_HOME", str(Path.home() / ".cargo"))
    wrapper = Path(__file__).resolve()
    results = {}
    for v in variants:
        commit = v.split(":", 1)[1] if v.startswith("commit:") else head
        # Same-length siblings, so only the path's bytes differ, not its length. The edit reuses path-a's tree and
        # target paths (path-a's are gone by then), so path-a against edit is the one-file edit alone, at one path.
        place = sha(("path-a" if v == "edit" else v).encode())[:8]
        tree = work / ("src-" + place)
        if tree.exists():
            shutil.rmtree(tree)
        sh(["git", "-C", str(root), "worktree", "add", "--detach", str(tree), commit])
        populate_submodules(root, tree)
        # carry=SHA[,SHA]: cherry-pick these commits onto another commit's tree, so two commits both carry a fix
        # under test (the after arm of NIGHTLY after NIGHTLY).
        if v.startswith("commit:") and opts.get("carry"):
            for c in opts["carry"].split(","):
                sh(["git", "-C", str(tree), "-c", "user.name=bkd", "-c", "user.email=bkd@localhost",
                    "cherry-pick", "--no-commit", c])
        if v == "edit":
            with open(tree / edit, "a") as f:
                f.write("\n// build-key-determinism one-file edit\n")
            sh(["git", "-C", str(tree), "commit", "-q", "-am", "bkd edit", "--no-verify",
                "--author", "bkd <bkd@localhost>"], env={**os.environ, "GIT_COMMITTER_NAME": "bkd",
                                                          "GIT_COMMITTER_EMAIL": "bkd@localhost",
                                                          "GIT_COMMITTER_DATE": "2026-01-01T00:00:00Z",
                                                          "GIT_AUTHOR_DATE": "2026-01-01T00:00:00Z"})
        target = work / ("tgt-" + place)
        log = work / f"keys-{re.sub(r'[^a-z0-9-]', '_', v)}.jsonl"
        log.unlink(missing_ok=True)
        env = {k: val for k, val in os.environ.items()
               if k not in ("RUSTC_WRAPPER", "CARGO_BUILD_RUSTC_WRAPPER", "RUSTC_WORKSPACE_WRAPPER", "SCCACHE_DIR")}
        env.update({"RUSTC_WRAPPER": str(wrapper), "BKD_LOG": str(log), "CARGO_TARGET_DIR": str(target),
                    "CARGO_INCREMENTAL": "0",
                    "BKD_ROOTS": "\x1f".join([f"$ROOT={tree}", f"$TARGET={target}", f"$CARGO_HOME={cargo_home}",
                                              f"$HOME={Path.home()}"])})
        # remap=1: map the checkout, target and CARGO_HOME to fixed names in what rustc writes (debuginfo, panic
        # locations, rmeta source paths), as a release build would; the outputs should then be byte-identical
        # across paths, which a cache that hashes --extern bytes (sccache) needs to chain hits.
        if opts.get("remap") == "1":
            flags = [f"--remap-path-prefix={tree}=/src", f"--remap-path-prefix={target}=/target",
                     f"--remap-path-prefix={cargo_home}=/cargo"]
            if sys.platform == "darwin":
                flags += ["-C", "llvm-args=--emit-compact-unwind-non-canonical"]
            env["CARGO_ENCODED_RUSTFLAGS"] = "\x1f".join(flags)
        if stamp:
            sha_v = subprocess.check_output(["git", "-C", str(tree), "rev-parse", "HEAD"], text=True).strip()
            env.update({"CMUX_TUI_BUILD_COMMIT": sha_v, "CMUX_TUI_GHOSTTY_COMMIT": sha_v, "CMUX_GIT_SHORT_SHA": sha_v[:9],
                        "CMUX_BUILD_SHA": sha_v})
        t0 = time.time()
        cmd = ["cargo", verb, "--locked", "--profile", profile] + (["--bins"] if bins else [])
        for p in packages:
            cmd += ["-p", p]
        sh(cmd, cwd=tree / "cmux-tui", env=env)
        secs = round(time.time() - t0, 1)
        results[v] = {"log": str(log), "secs": secs}
        blob = base64.b64encode(gzip.compress(log.read_bytes())).decode()
        print(f"BKD-BUILD {json.dumps({'variant': v, 'commit': commit, 'secs': secs, 'units': sum(1 for _ in open(log))})}")
        for i in range(0, len(blob), 16000):
            print(f"BKD-KEYS-B64 {v} {i // 16000} {blob[i:i + 16000]}")
        shutil.rmtree(target, ignore_errors=True)
        sh(["git", "-C", str(root), "worktree", "remove", "--force", str(tree)])
    base = variants[0]
    rc = 0
    for v in variants[1:]:
        row = compare(load(results[base]["log"]), load(results[v]["log"]))
        row.update({"a": base, "b": v, "host": os.uname().nodename, "packages": packages})
        print("BKD-ROW " + json.dumps({k: row[k] for k in row if k not in ("miss_units",)}))
        if v == "path-b" and row["root_misses"]:
            rc = 1
    return rc


def main():
    if os.environ.get("BKD_LOG") and len(sys.argv) > 1 and os.path.basename(sys.argv[1]).startswith("rustc"):
        return wrap(sys.argv[1:])
    if len(sys.argv) > 1 and sys.argv[1] in ("compare", "check"):
        row = compare(load(sys.argv[2]), load(sys.argv[3]))
        print(json.dumps(row, indent=1))
        return 1 if sys.argv[1] == "check" and row["root_misses"] else 0
    opts = {}
    for arg in sys.argv[1:]:
        k, _, v = arg.partition("=")
        opts[k] = v
    return run(opts)


if __name__ == "__main__":
    sys.exit(main())
