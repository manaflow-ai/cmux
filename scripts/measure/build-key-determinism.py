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
  scripts/measure/build-key-determinism.py compare A.json B.json     # advisory replay prediction plus proof fields
  scripts/measure/build-key-determinism.py check A.json B.json        # strict evidence check, nonzero unless proven

On the fleet: cmux-ci run --class light --measurement --os linux --timeout 7200 \
    --script scripts/measure/build-key-determinism.py --ref SHA [--arg variants=path-a,path-b]
Prints BKD-ROW {json} per compared pair and BKD-KEYS-B64 lines (gzip base64 of each variant's keys) so a
second machine's keys can be compared with `compare`.
"""
import base64, gzip, hashlib, json, os, re, shutil, subprocess, sys, tempfile, time
from pathlib import Path

CAPTURE_SCHEMA = 2
ENV_SKIP = {"CARGO_MAKEFLAGS", "CARGO_TARGET_TMPDIR", "CARGO_BUILD_JOBS", "CARGO_HOME", "CARGO_TARGET_DIR"}
PATH_ENV_NAMES = {
    "CARGO_HOME", "CARGO_MANIFEST_DIR", "CARGO_TARGET_DIR", "OUT_DIR", "HOME", "RUSTC_WRAPPER",
}
CAPTURE_FIELDS = ("capture_schema", "unit", "key", "bkey", "out_paths", "secs", "comp", "parts", "outs", "incomplete")


class CaptureError(ValueError):
    """The capture cannot support a trustworthy comparison."""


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
            path = os.path.realpath(path).rstrip("/")
            if path and path != "/":
                out.append((path, tok))
    out.sort(key=lambda p: -len(p[0]))
    return out


def norm_path(text: str, rs) -> str:
    text = str(text)
    candidate = os.path.realpath(text) if os.path.isabs(text) else text
    for path, tok in rs:
        if candidate == path:
            return tok
        if candidate.startswith(path + "/") or candidate.startswith(path + "\\"):
            return tok + candidate[len(path):]
    return text


def norm(text: str, rs) -> str:
    """Normalize path arguments without rewriting a path-looking substring in a value."""
    for path, tok in rs:
        text = re.sub(rf"(?<![A-Za-z0-9_.-]){re.escape(path)}(?=$|[/\\])", tok, text)
    return text


def digest_env(name, value, rs):
    if value is None:
        return None
    if name in PATH_ENV_NAMES or name.endswith(("_DIR", "_PATH", "_LINKER")):
        if name.endswith("_PATH") and os.pathsep in value:
            value = os.pathsep.join(norm_path(part, rs) for part in value.split(os.pathsep))
        else:
            value = norm_path(value, rs)
    return sha(value.encode())


def command_output(argv):
    try:
        result = subprocess.run(argv, check=False, capture_output=True, text=True, timeout=10)
    except (OSError, subprocess.TimeoutExpired):
        return None
    if result.returncode != 0:
        return None
    return result.stdout.strip()


def executable_identity(value, rs):
    if not value:
        return {"path": None, "sha": None}
    path = shutil.which(value) or value
    return {"path": norm_path(os.path.abspath(path), rs), "sha": file_sha(path)}


def toolchain_receipt(rs, wrapper, env):
    rustc = shutil.which(env.get("RUSTC", "rustc")) or env.get("RUSTC", "rustc")
    version = command_output([rustc, "-vV"])
    sysroot = command_output([rustc, "--print", "sysroot"])
    sdk_path = command_output(["xcrun", "--show-sdk-path"])
    sdk_version = command_output(["xcrun", "--show-sdk-version"])
    cache_names = ("SCCACHE", "CARGO_NET_OFFLINE", "CARGO_REGISTRIES", "RUSTC_WRAPPER", "RUSTC_WORKSPACE_WRAPPER")
    cache = {}
    for name, value in sorted(env.items()):
        if name.startswith(cache_names) or name in {"CARGO_INCREMENTAL", "CARGO_TARGET_DIR"}:
            cache[name] = digest_env(name, value, rs)
    return {
        "schema": CAPTURE_SCHEMA,
        "compiler": {"identity": executable_identity(rustc, rs), "version": version, "version_sha": sha(version.encode()) if version else None},
        "toolchain": {"rustup_toolchain": digest_env("RUSTUP_TOOLCHAIN", env.get("RUSTUP_TOOLCHAIN"), rs)},
        "sysroot": {"path": norm_path(sysroot, rs) if sysroot else None,
                    "path_sha": sha(norm_path(sysroot, rs).encode()) if sysroot else None},
        "sdk": {"path": norm_path(sdk_path, rs) if sdk_path else None,
                "path_sha": sha(norm_path(sdk_path, rs).encode()) if sdk_path else None, "version": sdk_version},
        "linker": {"env": {name: digest_env(name, value, rs) for name, value in sorted(env.items()) if name.endswith("_LINKER")}},
        "wrapper": executable_identity(wrapper, rs),
        "cache": cache,
    }


def valid_toolchain_receipt(receipt):
    if not isinstance(receipt, dict) or receipt.get("schema") != CAPTURE_SCHEMA:
        return False
    required = {
        "compiler": {"identity", "version", "version_sha"},
        "toolchain": {"rustup_toolchain"},
        "sysroot": {"path", "path_sha"},
        "sdk": {"path", "path_sha", "version"},
        "linker": {"value", "sha", "env"},
        "wrapper": {"path", "sha"},
        "cache": None,
    }
    if not isinstance(receipt.get("target"), str):
        return False
    for name, fields in required.items():
        value = receipt.get(name)
        if fields is None:
            if not isinstance(value, dict):
                return False
            continue
        if not isinstance(value, dict) or not fields.issubset(value):
            return False
    identity = receipt["compiler"]["identity"]
    if not isinstance(identity, dict) or not {"path", "sha"}.issubset(identity):
        return False
    for section, fields in (("sysroot", ("path", "path_sha")), ("sdk", ("path", "path_sha")), ("wrapper", ("path", "sha"))):
        if any(not isinstance(receipt[section].get(field), (str, type(None))) for field in fields):
            return False
    if not isinstance(receipt["linker"].get("env"), dict) or any(
        not isinstance(key, str) or not isinstance(value, str) for key, value in receipt["linker"]["env"].items()
    ):
        return False
    if not isinstance(receipt["cache"], dict) or any(
        not isinstance(key, str) or not isinstance(value, (str, type(None))) for key, value in receipt["cache"].items()
    ):
        return False
    return (
        all(isinstance(identity.get(field), (str, type(None))) for field in ("path", "sha"))
        and all(isinstance(receipt["compiler"].get(field), (str, type(None))) for field in ("version", "version_sha"))
        and isinstance(receipt["toolchain"].get("rustup_toolchain"), (str, type(None)))
        and all(isinstance(receipt["sdk"].get(field), (str, type(None))) for field in ("version",))
        and all(isinstance(receipt["linker"].get(field), (str, type(None))) for field in ("value", "sha"))
    )


def parse_depinfo(path: Path):
    deps, envs = [], {}
    try:
        lines = path.read_text(errors="replace").splitlines()
    except OSError:
        return deps, envs, ["dep-info-missing"]
    reasons = []
    rule_lines = []
    continuation = False
    for line in lines:
        if line.startswith("# env-dep:"):
            kv = line[len("# env-dep:"):]
            k, _, v = kv.partition("=")
            envs[k] = v if _ else None
        elif line and not line.startswith("#"):
            if not rule_lines and ":" in line:
                _, _, rest = line.partition(":")
                rule_lines.append(rest)
                continuation = line.rstrip().endswith("\\")
            elif rule_lines and continuation:
                rule_lines.append(line)
                continuation = line.rstrip().endswith("\\")
    if rule_lines:
        joined = " ".join(part.rstrip().rstrip("\\").strip() for part in rule_lines)
        deps = [d.replace("\\ ", " ") for d in re.split(r"(?<!\\) +", joined) if d]
    if not deps:
        reasons.append("dep-info-has-no-dependencies")
    return deps, envs, reasons


def linker_identity(args, rs):
    for i, value in enumerate(args[:-1]):
        if value == "-C" and args[i + 1].startswith("linker="):
            linker = args[i + 1].split("=", 1)[1]
            resolved = shutil.which(linker) or linker
            return {"value": norm_path(os.path.abspath(resolved), rs), "sha": file_sha(resolved)}
    return {"value": None, "sha": None}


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
    depinfo = Path(outdir) / f"{name}{extra}.d"
    deps, envdeps, incomplete = parse_depinfo(depinfo)
    env = {k: v for k, v in os.environ.items() if k.startswith("CARGO_") and k not in ENV_SKIP}
    for k in envdeps:
        env[k] = os.environ.get(k)
    env_n = {k: digest_env(k, v, rs) for k, v in sorted(env.items())}
    srcs = {norm_path(os.path.abspath(d), rs): file_sha(os.path.abspath(d)) for d in deps}
    missing_sources = sorted(k for k, value in srcs.items() if value == "missing")
    incomplete.extend(f"source-missing:{path}" for path in missing_sources)
    # Keep raw external bytes in each receipt. Producer edges are resolved once in chain_keys after capture,
    # so every rustc wrapper call is O(1) in the log size and cannot read a concurrently appended JSON line.
    ext_bytes = {norm_path(str(Path(e).resolve()), rs): file_sha(e) for e in externs}
    incomplete.extend(f"extern-missing:{path}" for path, value in ext_bytes.items() if value == "missing")
    args_n = [norm(x, rs) for x in args]
    try:
        capture = json.loads(os.environ.get("BKD_TOOLCHAIN_JSON", "{}"))
    except json.JSONDecodeError:
        capture = {}
        incomplete.append("toolchain-receipt-invalid")
    if not isinstance(capture, dict) or not capture:
        capture = {}
        incomplete.append("toolchain-receipt-missing")
    capture = dict(capture)
    linker = linker_identity(args, rs)
    base_linker = capture.get("linker")
    linker["env"] = base_linker.get("env", {}) if isinstance(base_linker, dict) else {}
    capture.update({"schema": CAPTURE_SCHEMA, "target": a.get("--target", "host"), "linker": linker})
    parts = {"args": args_n, "env": env_n, "srcs": srcs, "externs": ext_bytes,
             "cwd": norm_path(os.getcwd(), rs), "toolchain": capture}
    outs, out_paths = {}, []
    for p in sorted(Path(outdir).glob(f"*{name}{extra}*")):
        if p.is_file() and not p.name.endswith(".d"):
            outs[p.name] = file_sha(str(p))
            out_paths.append(norm(str(p.resolve()), rs))
    if not out_paths:
        incomplete.append("compiler-output-missing")
    pkg = f"{os.environ.get('CARGO_PKG_NAME','?')}@{os.environ.get('CARGO_PKG_VERSION','?')}"
    unit = f"{pkg}:{name}:{','.join(ctypes) or 'bin'}:{a.get('--target','host')}:{sha(' '.join(sorted(feats)).encode())[:6]}"
    if "build_script_build" in name or name.startswith("build_script_"):
        unit += ":build-script"
    rec = {"capture_schema": CAPTURE_SCHEMA, "unit": unit, "key": sha(json.dumps(parts, sort_keys=True).encode()),
           "bkey": sha(json.dumps(parts, sort_keys=True).encode()), "out_paths": out_paths, "secs": secs,
           "comp": {k: sha(json.dumps(v, sort_keys=True).encode()) for k, v in parts.items()},
           "parts": parts, "outs": outs, "incomplete": sorted(set(incomplete))}
    payload = (json.dumps(rec, sort_keys=True) + "\n").encode()
    fd = os.open(log, os.O_WRONLY | os.O_CREAT | os.O_APPEND, 0o600)
    try:
        written = 0
        while written < len(payload):
            written += os.write(fd, payload[written:])
    finally:
        os.close(fd)
    return rc


def load(path):
    capture_path = Path(path)
    try:
        lines = capture_path.read_text().splitlines()
    except OSError as exc:
        raise CaptureError(f"capture unreadable: {capture_path}: {exc}") from exc
    if not any(line.strip() for line in lines):
        raise CaptureError(f"capture empty: {capture_path}")
    units = {}
    for lineno, line in enumerate(lines, 1):
        if not line.strip():
            continue
        try:
            r = json.loads(line)
        except json.JSONDecodeError as exc:
            raise CaptureError(f"capture malformed: {capture_path}:{lineno}: {exc.msg}") from exc
        if not isinstance(r, dict):
            raise CaptureError(f"capture record is not an object: {capture_path}:{lineno}")
        missing = [field for field in CAPTURE_FIELDS if field not in r]
        if missing:
            raise CaptureError(f"capture record incomplete: {capture_path}:{lineno}: missing {','.join(missing)}")
        if not isinstance(r["capture_schema"], int) or r["capture_schema"] != CAPTURE_SCHEMA:
            raise CaptureError(f"capture schema mismatch: {capture_path}:{lineno}: {r['capture_schema']}")
        unit = r["unit"]
        if not isinstance(unit, str) or not unit:
            raise CaptureError(f"capture unit missing: {capture_path}:{lineno}")
        if unit in units:
            raise CaptureError(f"capture duplicate unit: {capture_path}:{lineno}: {unit}")
        for name in ("key", "bkey"):
            if not isinstance(r[name], str) or not r[name]:
                raise CaptureError(f"capture {name} malformed: {capture_path}:{lineno}: {unit}")
        if not isinstance(r["comp"], dict) or any(not isinstance(name, str) or not isinstance(value, str) for name, value in r["comp"].items()):
            raise CaptureError(f"capture component hashes malformed: {capture_path}:{lineno}: {unit}")
        if isinstance(r["secs"], bool) or not isinstance(r["secs"], (int, float)) or r["secs"] < 0:
            raise CaptureError(f"capture duration malformed: {capture_path}:{lineno}: {unit}")
        if not isinstance(r["parts"], dict) or not isinstance(r["parts"].get("toolchain"), dict):
            raise CaptureError(f"capture toolchain missing: {capture_path}:{lineno}: {unit}")
        if not valid_toolchain_receipt(r["parts"]["toolchain"]):
            raise CaptureError(f"capture toolchain invalid: {capture_path}:{lineno}: {unit}")
        required_parts = {"args", "env", "srcs", "externs", "cwd", "toolchain"}
        if not required_parts.issubset(r["parts"]):
            missing_parts = sorted(required_parts - set(r["parts"]))
            raise CaptureError(f"capture parts incomplete: {capture_path}:{lineno}: {','.join(missing_parts)}")
        if not isinstance(r["parts"]["args"], list) or any(not isinstance(value, str) for value in r["parts"]["args"]):
            raise CaptureError(f"capture args malformed: {capture_path}:{lineno}: {unit}")
        if not isinstance(r["parts"]["cwd"], str):
            raise CaptureError(f"capture cwd malformed: {capture_path}:{lineno}: {unit}")
        for name in ("env", "srcs", "externs"):
            if not isinstance(r["parts"][name], dict):
                raise CaptureError(f"capture {name} malformed: {capture_path}:{lineno}: {unit}")
            if any(not isinstance(key, str) for key in r["parts"][name]):
                raise CaptureError(f"capture {name} keys malformed: {capture_path}:{lineno}: {unit}")
            if name == "env":
                valid_values = all(value is None or isinstance(value, str) for value in r["parts"][name].values())
            else:
                valid_values = all(isinstance(value, str) for value in r["parts"][name].values())
            if not valid_values:
                raise CaptureError(f"capture {name} values malformed: {capture_path}:{lineno}: {unit}")
        expected_comp = {name: sha(json.dumps(value, sort_keys=True).encode()) for name, value in r["parts"].items()}
        expected_key = sha(json.dumps(r["parts"], sort_keys=True).encode())
        if r["comp"] != expected_comp or r["key"] != expected_key or r["bkey"] != expected_key:
            raise CaptureError(f"capture key hashes do not match parts: {capture_path}:{lineno}: {unit}")
        if not isinstance(r["out_paths"], list) or any(not isinstance(path, str) or not path for path in r["out_paths"]):
            raise CaptureError(f"capture output fields malformed: {capture_path}:{lineno}: {unit}")
        if not isinstance(r["outs"], dict) or any(
            not isinstance(path, str) or not path or not isinstance(value, str) for path, value in r["outs"].items()
        ):
            raise CaptureError(f"capture output hashes malformed: {capture_path}:{lineno}: {unit}")
        if not r["out_paths"] or not r["outs"]:
            raise CaptureError(f"capture output missing: {capture_path}:{lineno}: {unit}")
        if {Path(path).name for path in r["out_paths"]} != set(r["outs"]):
            raise CaptureError(f"capture outputs do not match paths: {capture_path}:{lineno}: {unit}")
        if not isinstance(r["incomplete"], list) or any(not isinstance(reason, str) or not reason for reason in r["incomplete"]):
            raise CaptureError(f"capture incomplete reasons malformed: {capture_path}:{lineno}: {unit}")
        units[unit] = r
    if not units:
        raise CaptureError(f"capture empty: {capture_path}")
    output_owner = {}
    for unit, row in units.items():
        for output in row["out_paths"]:
            if output in output_owner:
                raise CaptureError(f"capture output ambiguous: {capture_path}: {output}")
            output_owner[output] = unit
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
            ext[path] = key(dep, depth + 1) if dep and dep != u and depth < 200 else "bytes:" + value
        parts["externs"] = ext
        comp = {k: sha(json.dumps(v, sort_keys=True).encode()) for k, v in parts.items()}
        keys[u] = sha(json.dumps(parts, sort_keys=True).encode())
        r["key"], r["comp"], r["parts"] = keys[u], comp, parts
        return keys[u]

    for u in units:
        key(u)


def compare(a, b):
    """Return an advisory replay prediction plus the independent evidence proof."""
    a_rows = {u: r for u, r in a.items() if not u.startswith("__")}
    b_rows = {u: r for u, r in b.items() if not u.startswith("__")}
    hit, miss, roots_, cascades, out_diff = 0, [], {}, 0, []
    for u, rb in sorted(b_rows.items()):
        ra = a_rows.get(u)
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
        if "toolchain" in diff:
            detail["toolchain"] = True
        kind = "cascade" if diff == ["externs"] else "root"
        if kind == "cascade":
            cascades += 1
        else:
            roots_[u] = {"differs": diff, **detail}
        miss.append({"unit": u, "why": kind, "differs": diff})
    missing_from_b = sorted(set(a_rows) - set(b_rows))
    for u in missing_from_b:
        miss.append({"unit": u, "why": "missing-unit"})
    n = len(b_rows)
    bhits = sum(1 for u, rb in b_rows.items() if u in a_rows and a_rows[u].get("bkey") == rb.get("bkey"))
    # Compile seconds: what the misses cost (b's own time per unit), so a miss of cmux-tui-lib counts as what it is.
    total = sum(r.get("secs", 0) for r in b_rows.values())
    hit_secs = sum(r.get("secs", 0) for u, r in b_rows.items() if u in a_rows and a_rows[u]["key"] == r["key"])
    all_rows = list(a_rows.values()) + list(b_rows.values())
    incomplete = sorted({reason for row in all_rows for reason in row.get("incomplete", [])})
    metadata_consistent = all(valid_toolchain_receipt(row["parts"]["toolchain"]) for row in all_rows)
    common_units = set(a_rows) & set(b_rows)
    metadata_match = metadata_consistent and all(
        a_rows[unit]["parts"]["toolchain"] == b_rows[unit]["parts"]["toolchain"] for unit in common_units
    )
    same_units = set(a_rows) == set(b_rows)
    proof = {"nonempty": bool(a_rows and b_rows), "same_units": same_units, "metadata_match": metadata_match,
             "metadata_consistent": metadata_consistent, "complete": not incomplete, "no_misses": not miss,
             "no_output_mismatches": not out_diff,
             "same_input_proven": bool(a_rows and b_rows and same_units and metadata_match and not incomplete and not miss and not out_diff)}
    prediction = {"kind": "advisory-replay-prediction", "hit_units": hit, "miss_units": len(miss),
                  "byte_extern_hit_units": bhits}
    return {"units": n, "hits": hit, "byte_extern_hits": bhits,
            "compile_secs": round(total, 1), "hit_secs_pct": round(100.0 * hit_secs / total, 1) if total else None, "hit_pct": round(100.0 * hit / n, 1) if n else 0.0,
            "misses": len(miss), "root_misses": len(roots_), "cascade_misses": cascades,
            "same_key_different_output": len(out_diff), "roots": roots_, "incomplete": incomplete,
            "metadata_match": metadata_match, "proof": proof, "prediction": prediction,
            "out_diff_units": out_diff[:40], "missing_from_b": missing_from_b, "miss_units": [m["unit"] for m in miss]}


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
            raise CaptureError(f"submodule source unavailable: {sub}")
        pin = subprocess.run(["git", "-C", str(tree), "ls-tree", "HEAD", sub], capture_output=True, text=True).stdout.split()
        if len(pin) < 3 or pin[1] != "commit":
            raise CaptureError(f"submodule pin unavailable: {sub}")
        dst = tree / sub
        shutil.rmtree(dst, ignore_errors=True)
        sh(["git", "clone", "-q", "--shared", "--no-checkout", str(src), str(dst)])
        want = pin[2]
        if subprocess.run(["git", "-C", str(dst), "checkout", "-q", "--detach", want]).returncode != 0:
            raise CaptureError(f"submodule pin unavailable: {sub} {want}")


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
    source_env = dict(os.environ)
    rustc = shutil.which(source_env.get("RUSTC", "rustc")) or source_env.get("RUSTC", "rustc")
    sysroot = command_output([rustc, "--print", "sysroot"])
    sdk_path = command_output(["xcrun", "--show-sdk-path"])
    cache_path = source_env.get("SCCACHE_DIR")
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
            # A carried commit may move a gitlink. Refresh submodules after the cherry-pick so the
            # capture measures the carried source pin rather than the pre-carry checkout.
            populate_submodules(root, tree)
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
        env = {k: val for k, val in source_env.items()
               if k not in ("RUSTC_WRAPPER", "CARGO_BUILD_RUSTC_WRAPPER", "RUSTC_WORKSPACE_WRAPPER", "SCCACHE_DIR")}
        env.update({"RUSTC_WRAPPER": str(wrapper), "BKD_LOG": str(log), "CARGO_TARGET_DIR": str(target),
                    "CARGO_INCREMENTAL": "0",
                    "BKD_ROOTS": "\x1f".join([f"$ROOT={tree}", f"$TARGET={target}", f"$CARGO_HOME={cargo_home}",
                                              f"$HOME={Path.home()}", f"$WRAPPER={wrapper}"]
                                             + ([f"$SYSROOT={sysroot}"] if sysroot else [])
                                             + ([f"$SDK={sdk_path}"] if sdk_path else [])
                                             + ([f"$CACHE={cache_path}"] if cache_path else []))})
        receipt_roots = [(path, token) for token, path in (item.split("=", 1) for item in env["BKD_ROOTS"].split("\x1f"))]
        env["BKD_TOOLCHAIN_JSON"] = json.dumps(toolchain_receipt(receipt_roots, wrapper, {**source_env, **env}), sort_keys=True)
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
        if v == "path-b" and not row["proof"]["same_input_proven"]:
            rc = 1
    return rc


def main():
    if os.environ.get("BKD_LOG") and len(sys.argv) > 1 and os.path.basename(sys.argv[1]).startswith("rustc"):
        return wrap(sys.argv[1:])
    if len(sys.argv) > 1 and sys.argv[1] in ("compare", "check"):
        try:
            row = compare(load(sys.argv[2]), load(sys.argv[3]))
        except (CaptureError, IndexError) as exc:
            print(f"BKD-ERROR {exc}", file=sys.stderr)
            return 2
        print(json.dumps(row, indent=1))
        return 1 if sys.argv[1] == "check" and not row["proof"]["same_input_proven"] else 0
    opts = {}
    for arg in sys.argv[1:]:
        k, _, v = arg.partition("=")
        opts[k] = v
    try:
        return run(opts)
    except CaptureError as exc:
        print(f"BKD-ERROR {exc}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    sys.exit(main())
