#!/usr/bin/env python3
"""A source-keyed cache of CmuxMobileLinkFFI.xcframework for scripts/ci/cmux-next-ios-sim.sh.

Every simulator step built the FFI from a fresh checkout: a cold cargo release build of
cmux-mobile-link-ffi for two iOS targets plus the host bindgen, 285 s of the build phase's
~350 s on an AWS M4 Pro (2026-10-29, at 6bcdfbbe). The FFI's inputs change a few times a day
(6 of 1846 feat-cmux-next commits in three days), so almost every step rebuilt what an earlier
step on the same worker had already built.

    ios_ffi_cache.py key     ROOT INPUTS       print the key of ROOT's FFI inputs and write them to
                                               INPUTS (exit 3: no key, build as before)
    ios_ffi_cache.py restore ROOT KEY [INPUTS] install the cached build for KEY from this worker's cache, else
                                               the fleet's component store, else the R2 seed (exit 0 hit, 1 miss); with INPUTS,
                                               claim the key on a miss or wait for the step that claimed it
    ios_ffi_cache.py probe   INPUTS TIP        write the same paths' trees on feat-cmux-next's tip to
                                               TIP (run beside the build on a miss)
    ios_ffi_cache.py store   ROOT INPUTS TIP   publish ROOT's fresh build under its key
    ios_ffi_cache.py build   ROOT RC CMD...    run the build CMD (on a miss) in a warm cargo target dir and
                                               write its exit code to RC (no RC: the step builds itself)

The key is a sha256 over:
  - the git tree id at HEAD of every directory cargo builds from: the cmux-next-ios/rust
    workspace (build-xcframework.sh, Cargo.lock and rust-toolchain.toml are in it) and each
    path package `cargo metadata` lists (cmux-tui/crates/...), plus any .cargo/config between
    the workspace and the repository root. Those paths must be clean in the working tree, else
    there is no key and the step builds as before;
  - the toolchain: rustc -vV and cargo -V as the workspace's rust-toolchain.toml selects them,
    xcodebuild -version, the iOS and simulator SDK builds, IPHONEOS_DEPLOYMENT_TARGET, the
    machine architecture, and this file's SCHEMA.

An entry is CACHE/ios-ffi/<key>/ with the xcframework, the generated Swift bindings and
manifest.json (the key, its inputs and every file's sha256 and size). restore verifies the
manifest's key and every file against it before it installs anything; an entry that does not
verify is removed and the step builds. A hit touches the entry's `used` file first.

The cache bounds itself: every store keeps at most KEEP_ENTRIES entries, drops the least
recently used beyond that and any entry unused for MAX_AGE_SECONDS, and never removes one used
or written within BUSY_SECONDS. Removal holds the cache's exclusive lock (.lock, flock) and a
restore holds it shared while it verifies and copies, so no entry goes away mid-copy. One entry is about 157 MiB
(2026-10-29), so a worker holds at most about 2.5 GiB. disk-pressure.sh may also remove the
whole cache under low disk: every entry is reproducible.

Every clean build is published under its own key, a landed build and a branch build alike
(2026-11-25: 84 of 133 handoff steps missed, and 44 of those misses were inputs an earlier step had
already built, because only builds of feat-cmux-next's inputs were stored). The key names every
input tree and the toolchain, and restore verifies every byte against the manifest, so a branch's
entry serves only a later step with exactly the same inputs: the same branch rebuilt, a stacked
branch, or feat-cmux-next once that branch lands. It never serves other inputs. probe still runs
beside the build and records in the manifest whether the inputs were the landed ones
(`landed`, `trusted`); a failed probe only means the entry is recorded as a branch build. (Step
code runs as the worker's user either way, as with ensure-web-bundles.sh's cache, so the old
landed-only rule never kept a step's own code out: a step whose FFI inputs matched the tip
could already publish whatever its own scripts built.) Publication is one rename of a private
temp dir, so two steps that miss one key never mix.

A miss no longer builds cold. The key names ~45 input trees, and feat-cmux-next changed one of them
in 263 of its commits over three days (2026-11-23..26, about one every 16 minutes), so a PR's base
rarely matches a key any step on its worker built: fleet step 3f53ebc7e5c403d3b5af5d55, a one-file
Swift edit on feat-cmux-next ab0103ac, missed and paid 227 s (Aziz's earlier steps 416 s) because
the tip had already moved past its base's FFI inputs. Each step's cargo target dir was inside its
fresh checkout, so every miss recompiled all ~445 registry crates for three targets. `build` runs
the build with CARGO_TARGET_DIR in one of TARGET_SLOTS warm per-worker dirs
(CACHE/ios-ffi-target/<n>, held by an exclusive flock for the whole build, so two steps never share
one; with every slot busy the step builds in its checkout as before). Cargo's own fingerprints
decide what is fresh, so a slot only saves work: registry crates compile once per worker and
toolchain, and a miss rebuilds just the path crates. Every step's checkout is a new path, so after
the build `build` removes the path crates' artifacts the build superseded (their names, older than
the build), and empties a slot past TARGET_CAP_BYTES.

The fleet tier (2026-11-27, cmux#13742): a local miss reads the fleet's component store, and a step's fresh build is
left in $CI_JOB_DIR/component-outputs/ios-ffi/<key>/ for the worker to publish (see "The fleet tier" below). The key
is the sha256 of the canonical manifest (`v`, `name`, trees, toolchain, env), which the store checks on write and this
reader checks on read, and every file is checked against its sha256 and size.

Exit codes: 0 done (restore: hit), 1 restore: miss (probe: no tip), 2 usage, 3 no key for an
expected reason (no cache, inputs differ from HEAD), 4 no key because a command it needs failed,
5 any other error, 6 restore: an entry that did not verify, removed; build exits with CMD's code
and writes it to RC, and the step reads RC, so a helper that fails without running CMD only costs
the warm dir. The step builds on every code but 0 from restore, and warns
(log and SUMMARY.md) on everything but a hit, a miss and 3.

CMUX_CI_CACHE_DIR is the cache root (the fleet worker sets it on every step); unset, there is
no cache and the step builds as before. Test seams: CMUX_IOS_FFI_TOOLCHAIN (the toolchain text),
CMUX_IOS_FFI_PATH_PACKAGES (newline-separated package dirs instead of cargo metadata),
CMUX_IOS_FFI_TRUSTED_URL (the repository probe clones instead of GitHub's), CMUX_IOS_FFI_SEED_URL (the R2
seed's base URL; empty: no seed tier).
"""
import concurrent.futures
import contextlib
import fcntl
import hashlib
import http.client
import json
import os
import pathlib
import re
import shutil
import subprocess
import sys
import tempfile
import time

SCHEMA = "ios-ffi-v2"  # v2: the key is the sha256 of a component manifest the fleet store accepts
COMPONENT = "ios-ffi"  # the fleet store's name for this entry (hq build-fleet components.go)
FLEET_NAMESPACE = "dev"
sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
import fleet_config  # noqa: E402
from ci_process_tree import run_bounded, terminate  # noqa: E402
DEFAULT_CONTROLLER = fleet_config.controller()  # scripts/ci/fleet_config.py: read from private config at run time, never written here
EXPORT_DIR = "component-outputs"  # under $CI_JOB_DIR: the worker publishes what a step leaves here
XCF_TAR = "CmuxMobileLinkFFI.xcframework.tar"
SWIFT_FILE = "CmuxMobileLinkFFI.swift"
FLEET_FILES = (XCF_TAR, SWIFT_FILE)
FLEET_MAX_MANIFEST = 16 << 10  # the controller's limit
FLEET_MAX_FILE = 2 << 30
FLEET_DOWNLOAD_SECONDS = 150  # a miss builds in ~230-600 s; a slower download is not worth waiting for
CLAIM_WAIT_SECONDS = 1200  # how long a step waits for another step's claimed build (a miss: 140-1552 s, median 385)
CLAIM_READ_SECONDS = 30  # one waiting read of a claim (the controller answers at once when the entry is written)
CLAIM_SUFFIX = ".claim"  # <key>.claim beside the exports: the key this step claimed (store releases it if it
# stores nothing). Not $CI_JOB_DIR itself: a lent worker's job dir is read-only to the step (2026-11-28 probe:
# "[Errno 13] Permission denied: .../steps/0f623e84.../.ios-ffi-claim"); the worker skips files there.
WORKSPACE = "cmux-next-ios/rust"  # the phone crates and build scripts
CARGO_ROOT = "cmux-tui"  # the Cargo workspace they are members of: its Cargo.toml and Cargo.lock (RFD 0240)
FFI_PACKAGE = "cmux-mobile-link-ffi"
XCFRAMEWORK = "cmux-next-ios/CmuxMobileKit/Frameworks/CmuxMobileLinkFFI.xcframework"
SWIFT = "cmux-next-ios/CmuxMobileKit/Sources/CmuxMobileLinkFFI/CmuxMobileLinkFFI.swift"
OUTPUTS = (XCFRAMEWORK, SWIFT)
# build-xcframework.sh --simulator-only leaves this file in the framework: the simulator slice alone, never the framework
# a key names (scripts/ci/ios_link_ffi.sh). store refuses it, so no worker, the fleet store or the R2 seed serves it.
SIMULATOR_ONLY = "simulator-only"
TRUSTED_URL = "https://github.com/manaflow-ai/cmux.git"
TRUSTED_BRANCH = "feat-cmux-next"
KEY_CHARS = set("0123456789abcdef")
SHA_CHARS = KEY_CHARS
KEEP_ENTRIES = 16  # branch builds are stored too: room for the branches in flight on a worker
MAX_AGE_SECONDS = 7 * 86400
BUSY_SECONDS = 3600
TARGET_SLOTS = 2  # warm cargo target dirs per worker: two steps on one worker each get one
TARGET_CAP_BYTES = 24 << 30  # a slot past this is emptied after its build (one cold build)
TARGET_ARTIFACT_DIRS = ("deps", ".fingerprint", "build", "incremental")
# Build settings that change the FFI's bytes besides the sources and the toolchain.
# Build settings that change the FFI's bytes besides the sources and the toolchain: every
# variable cargo, rustc or the C toolchain reads for a build (CARGO_*, RUST*, the iOS target and
# SDK, compiler and linker flags). Paths that only say where things live are left out, so the key
# stays the same from step to step; CARGO_HOME's config files are keyed by their content.
# cc-rs reads each of its names bare and as NAME_<target>, NAME_<target_with_underscores>,
# HOST_NAME and TARGET_NAME, so a prefix match covers them all. Keying an unrelated variable that
# shares a prefix costs at most a miss; leaving one out could restore another build's bytes.
BUILD_ENV_PREFIXES = ("CARGO_", "RUST", "IPHONEOS_", "CC", "CXX", "AR", "RANLIB", "CFLAGS",
                      "CXXFLAGS", "CPPFLAGS", "LDFLAGS", "HOST_", "TARGET_", "CRATE_CC_", "SDKROOT",
                      "DEVELOPER_DIR", "MACOSX_DEPLOYMENT_TARGET", "LIBCLANG", "CLANG_PATH",
                      "BINDGEN_", "OBJC", "SWIFT")
BUILD_ENV_NAMES = {"LD", "NM", "STRIP"}
BUILD_ENV_LOCATIONS = {"CARGO_HOME", "RUSTUP_HOME", "CARGO_TARGET_DIR", "CARGO_TERM_COLOR",
                       "CARGO_TERM_PROGRESS_WHEN", "CARGO_TERM_QUIET", "CARGO_TERM_VERBOSE",
                       "CARGO_BUILD_JOBS", "CARGO_INCREMENTAL", "CARGO_NET_RETRY", "CARGO_HTTP_TIMEOUT",
                       "CARGO_NET_GIT_FETCH_WITH_CLI", "RUST_BACKTRACE", "RUST_LOG"}


class NoKey(Exception):
    """An expected reason for no key (no cache, inputs differ from HEAD): exit 3, build quietly."""


class ToolFailed(Exception):
    """A command the key needs failed (cargo, rustc, xcodebuild, xcrun): exit 4, a warning."""


def git(root, *args, check=True):
    p = subprocess.run(["git", "-C", str(root), *args], capture_output=True, text=True)
    if check and p.returncode != 0:
        raise ToolFailed("git %s: %s" % (" ".join(args), p.stderr.strip()[:300]))
    return p


def cmd(argv, cwd):
    p = subprocess.run(argv, cwd=cwd, capture_output=True, text=True)
    if p.returncode != 0:
        raise ToolFailed("%s: %s" % (" ".join(argv), (p.stderr or p.stdout).strip()[:300]))
    return p.stdout.strip()


def uses_joined_workspace(root):
    """Whether the phone anchor names cmux-tui as its Cargo workspace (RFD 0240)."""
    try:
        text = (root / WORKSPACE / "Cargo.toml").read_text()
    except OSError:
        return False
    return re.search(r'''(?m)^\s*workspace\s*=\s*["']\.\./\.\./cmux-tui["']\s*$''', text) is not None


LOCAL_PATH_PACKAGES_SECONDS = 30  # bound for the Python 3.9 -> Homebrew 3.11+ tomllib helper


class _LocalResolveFallback(Exception):
    """Local Cargo.toml/Cargo.lock resolution could not prove exact parity; fall back to cargo."""


def _path_packages_local(root, cargo_root, joined):
    """Resolve local path package dirs from Cargo.toml + Cargo.lock without cargo fetch/network.

    Matches `cargo metadata --format-version 1 --locked --offline` (all path packages in the
    workspace when not joined; normal + build transitive path packages of FFI_PACKAGE when joined),
    including workspace inheritance, optional-dependency feature activation, and [patch.*] path
    overrides (direct or transitive through registry/git crates via Cargo.lock). Raises
    _LocalResolveFallback whenever tomllib is unavailable or local manifests/lock cannot prove
    exact parity so path_packages() falls back cleanly to cargo.
    """
    try:
        import tomllib
    except ModuleNotFoundError as e:
        raise _LocalResolveFallback("no tomllib: %s" % e)
    real = root.resolve()
    cargo_root = cargo_root.resolve()
    toml_cache = {}

    def load_toml(path):
        rp = path.resolve()
        if rp not in toml_cache:
            try:
                toml_cache[rp] = tomllib.loads(rp.read_text(encoding="utf-8"))
            except (OSError, ValueError) as e:
                raise _LocalResolveFallback("unreadable %s: %s" % (rp, e))
        return toml_cache[rp]

    root_doc = load_toml(cargo_root / "Cargo.toml")
    if "replace" in root_doc:
        raise _LocalResolveFallback("[replace] table in Cargo.toml")
    lock_doc = load_toml(cargo_root / "Cargo.lock")
    lock_pkgs = lock_doc.get("package") or []
    if not isinstance(lock_pkgs, list):
        raise _LocalResolveFallback("unexpected Cargo.lock package list")
    lock_by_name = {}
    lock_path_names = set()
    for i, entry in enumerate(lock_pkgs):
        if not isinstance(entry, dict) or not isinstance(entry.get("name"), str):
            raise _LocalResolveFallback("unexpected Cargo.lock package entry")
        lock_by_name.setdefault(entry["name"], []).append(i)
        if entry.get("source") is None:
            lock_path_names.add(entry["name"])

    def resolve_lock_dep(spec):
        parts = spec.split()
        if not parts:
            return []
        cands = lock_by_name.get(parts[0], [])
        if len(parts) == 1:
            return cands
        ver = parts[1]
        cands = [i for i in cands if lock_pkgs[i].get("version") == ver]
        if len(parts) >= 3:
            src = parts[2].strip("()")
            cands = [i for i in cands if lock_pkgs[i].get("source") == src]
        return cands

    ws_root_cache = {}

    def find_ws_root(pkg_dir, doc):
        pkg_dir = pkg_dir.resolve()
        if pkg_dir in ws_root_cache:
            return ws_root_cache[pkg_dir]
        named = (doc.get("package") or {}).get("workspace")
        if isinstance(named, str):
            res = (pkg_dir / named).resolve()
            ws_root_cache[pkg_dir] = res
            return res
        cur = pkg_dir
        res = None
        while True:
            mf = cur / "Cargo.toml"
            if mf.is_file() and "workspace" in load_toml(mf):
                res = cur
                break
            if cur == real or cur == cur.parent:
                break
            cur = cur.parent
        ws_root_cache[pkg_dir] = res
        return res

    ws_table = root_doc.get("workspace") or {}
    excluded = set()
    for pat in ws_table.get("exclude") or []:
        if any(c in pat for c in "*?["):
            for m in cargo_root.glob(pat):
                excluded.add(m.resolve())
        else:
            excluded.add((cargo_root / pat).resolve())

    def is_excluded(d):
        return any(d == ex or ex in d.parents for ex in excluded)

    members = set()
    if "package" in root_doc:
        members.add(cargo_root)
    for pat in ws_table.get("members") or []:
        if any(c in pat for c in "*?["):
            for m in cargo_root.glob(pat):
                if m.is_dir() and (m / "Cargo.toml").is_file() and not is_excluded(m.resolve()):
                    members.add(m.resolve())
        else:
            m = (cargo_root / pat).resolve()
            if not (m / "Cargo.toml").is_file():
                raise _LocalResolveFallback("missing member manifest %s" % m)
            if not is_excluded(m):
                members.add(m)
    if not members:
        raise _LocalResolveFallback("no workspace members in %s" % cargo_root)

    patched_by_name = {}
    patched_by_name_ver = {}
    for patch_tbl in (root_doc.get("patch") or {}).values():
        if not isinstance(patch_tbl, dict):
            continue
        for spec in patch_tbl.values():
            if isinstance(spec, dict) and isinstance(spec.get("path"), str):
                pdir = (cargo_root / spec["path"]).resolve()
                pdoc = load_toml(pdir / "Cargo.toml")
                pkg_tbl = pdoc.get("package") or {}
                pname = pkg_tbl.get("name")
                if not isinstance(pname, str):
                    raise _LocalResolveFallback("patched manifest lacks package.name: %s" % pdir)
                patched_by_name.setdefault(pname, []).append(pdir)
                pver = pkg_tbl.get("version")
                if isinstance(pver, dict) and pver.get("workspace") is True:
                    pws = find_ws_root(pdir, pdoc)
                    if pws is not None:
                        pver = ((load_toml(pws / "Cargo.toml").get("workspace") or {}).get("package") or {}).get("version")
                if isinstance(pver, str):
                    patched_by_name_ver.setdefault((pname, pver), []).append(pdir)

    def match_patched_dirs(lock_pkg):
        name, ver = lock_pkg["name"], lock_pkg.get("version")
        if isinstance(ver, str) and (name, ver) in patched_by_name_ver:
            return patched_by_name_ver[(name, ver)]
        return patched_by_name.get(name, [])

    def parse_pkg_deps(pkg_dir, doc, include_dev):
        ws_root = find_ws_root(pkg_dir, doc)
        ws_deps = ((load_toml(ws_root / "Cargo.toml").get("workspace") or {}).get("dependencies") or {}) if ws_root else {}
        table_names = ("dependencies", "build-dependencies", "dev-dependencies") if include_dev else ("dependencies", "build-dependencies")
        tables = [doc.get(t) for t in table_names]
        for tv in (doc.get("target") or {}).values():
            if isinstance(tv, dict):
                tables.extend(tv.get(t) for t in table_names)
        records = []
        for tbl in tables:
            if not isinstance(tbl, dict):
                continue
            for dep_key, spec in tbl.items():
                is_opt = isinstance(spec, dict) and bool(spec.get("optional"))
                path_dir = None
                pkg_name = dep_key
                dep_df = True
                dep_feats = set()
                if isinstance(spec, dict):
                    if isinstance(spec.get("path"), str):
                        path_dir = (pkg_dir / spec["path"]).resolve()
                        pkg_name = spec.get("package") or dep_key
                        if spec.get("default-features") is False:
                            dep_df = False
                        dep_feats.update(spec.get("features") or [])
                    elif spec.get("workspace") is True:
                        base = ws_deps.get(dep_key)
                        if isinstance(base, dict):
                            if isinstance(base.get("path"), str):
                                path_dir = (ws_root / base["path"]).resolve()
                            pkg_name = spec.get("package") or base.get("package") or dep_key
                            base_df = base.get("default-features", True)
                            spec_df = spec.get("default-features")
                            dep_df = base_df if spec_df is None else bool(spec_df)
                            dep_feats.update(base.get("features") or [])
                            dep_feats.update(spec.get("features") or [])
                        else:
                            pkg_name = spec.get("package") or dep_key
                            if spec.get("default-features") is False:
                                dep_df = False
                            dep_feats.update(spec.get("features") or [])
                    else:
                        pkg_name = spec.get("package") or dep_key
                        if spec.get("default-features") is False:
                            dep_df = False
                        dep_feats.update(spec.get("features") or [])
                records.append((dep_key, is_opt, path_dir, pkg_name, dep_df, frozenset(dep_feats)))
        return records

    if joined:
        start = [m for m in members if (load_toml(m / "Cargo.toml").get("package") or {}).get("name") == FFI_PACKAGE]
        if not start:
            if FFI_PACKAGE not in lock_path_names:
                raise ToolFailed("cargo metadata names no package %s" % FFI_PACKAGE)
            raise _LocalResolveFallback("%s not in workspace members" % FFI_PACKAGE)
    else:
        start = sorted(members)

    visited = set()
    pkg_deps = {}
    pkg_opt_keys = {}
    enabled_feats = {}
    default_applied = set()
    active_opt_keys = {}
    pending_dep_feats = {}
    fired_edges = set()
    visited_lock = set()
    todo_lock = []

    def visit_dir(d, want_default=True, extra_feats=()):
        if d not in visited:
            visited.add(d)
            doc = load_toml(d / "Cargo.toml")
            if (not joined and d not in members and cargo_root in d.parents
                    and not is_excluded(d) and find_ws_root(d, doc) == cargo_root):
                members.add(d)
            include_dev = (not joined) and (d in members)
            recs = parse_pkg_deps(d, doc, include_dev)
            pkg_deps[d] = recs
            pkg_opt_keys[d] = {r[0] for r in recs if r[1]}
            enabled_feats.setdefault(d, set())
            active_opt_keys.setdefault(d, set())
            for idx, rec in enumerate(recs):
                if not rec[1]:
                    fire_edge(d, idx)
        if want_default and d not in default_applied:
            default_applied.add(d)
            feats_tbl = load_toml(d / "Cargo.toml").get("features") or {}
            if "default" in feats_tbl:
                enable_feature(d, "default")
        for feat in extra_feats:
            enable_feature(d, feat)

    def activate_opt_key(d, dep_key):
        if dep_key not in pkg_opt_keys.get(d, ()) or dep_key in active_opt_keys[d]:
            return
        active_opt_keys[d].add(dep_key)
        for idx, rec in enumerate(pkg_deps[d]):
            if rec[0] == dep_key:
                fire_edge(d, idx)

    def forward_dep_feature(d, dep_key, feat, weak=False):
        pending_dep_feats.setdefault((d, dep_key), set()).add(feat)
        if not weak:
            activate_opt_key(d, dep_key)
        for idx, rec in enumerate(pkg_deps.get(d, ())):
            if rec[0] == dep_key and (d, idx) in fired_edges:
                if rec[2] is not None:
                    enable_feature(rec[2], feat)
                elif patched_by_name:
                    for pdir in _lock_patched_targets(d, rec[3]):
                        enable_feature(pdir, feat)

    def enable_feature(d, feat):
        if d not in visited or feat in enabled_feats[d]:
            return
        enabled_feats[d].add(feat)
        feats_tbl = load_toml(d / "Cargo.toml").get("features") or {}
        if feat in feats_tbl:
            for item in feats_tbl[feat] or []:
                if not isinstance(item, str):
                    continue
                if item.startswith("dep:"):
                    activate_opt_key(d, item[4:])
                elif "/" in item:
                    lhs, rhs = item.split("/", 1)
                    if lhs.endswith("?"):
                        forward_dep_feature(d, lhs[:-1], rhs, weak=True)
                    else:
                        forward_dep_feature(d, lhs, rhs, weak=False)
                else:
                    if item in feats_tbl:
                        enable_feature(d, item)
                    if item in pkg_opt_keys[d]:
                        activate_opt_key(d, item)
        elif feat in pkg_opt_keys[d]:
            activate_opt_key(d, feat)

    def _lock_patched_targets(d, dep_pkg_name):
        pname = (load_toml(d / "Cargo.toml").get("package") or {}).get("name")
        targets = []
        for idx in lock_by_name.get(pname, []):
            if lock_pkgs[idx].get("source") is not None:
                continue
            for dep_spec in lock_pkgs[idx].get("dependencies") or []:
                if dep_spec.split(" ", 1)[0] != dep_pkg_name:
                    continue
                for tidx in resolve_lock_dep(dep_spec):
                    if lock_pkgs[tidx].get("source") is None:
                        targets.extend(match_patched_dirs(lock_pkgs[tidx]))
        return targets

    def fire_edge(d, idx):
        if (d, idx) in fired_edges:
            return
        fired_edges.add((d, idx))
        dep_key, _, path_dir, pkg_name, dep_df, dep_feats = pkg_deps[d][idx]
        extra = set(dep_feats) | pending_dep_feats.get((d, dep_key), set())
        if path_dir is not None:
            visit_dir(path_dir, want_default=dep_df, extra_feats=extra)
            return
        if patched_by_name:
            pname = (load_toml(d / "Cargo.toml").get("package") or {}).get("name")
            entries = [i for i in lock_by_name.get(pname, []) if lock_pkgs[i].get("source") is None]
            if not entries:
                raise _LocalResolveFallback("package %s missing from Cargo.lock" % pname)
            for lidx in entries:
                for dep_spec in lock_pkgs[lidx].get("dependencies") or []:
                    if dep_spec.split(" ", 1)[0] != pkg_name:
                        continue
                    for tidx in resolve_lock_dep(dep_spec):
                        if lock_pkgs[tidx].get("source") is None:
                            for pdir in match_patched_dirs(lock_pkgs[tidx]):
                                visit_dir(pdir, want_default=dep_df, extra_feats=extra)
                        elif tidx not in visited_lock:
                            todo_lock.append(tidx)

    for s in start:
        visit_dir(s, want_default=True)
    while todo_lock:
        lidx = todo_lock.pop()
        if lidx in visited_lock:
            continue
        visited_lock.add(lidx)
        for dep_spec in lock_pkgs[lidx].get("dependencies") or []:
            for tidx in resolve_lock_dep(dep_spec):
                if lock_pkgs[tidx].get("source") is None:
                    for pdir in match_patched_dirs(lock_pkgs[tidx]):
                        visit_dir(pdir, want_default=True)
                elif tidx not in visited_lock:
                    todo_lock.append(tidx)

    dirs = set()
    visited_names = set()
    for d in visited:
        try:
            rel = d.relative_to(real)
        except ValueError:
            raise ToolFailed("path package %s is outside the repository" % d)
        dirs.add(rel.as_posix())
        pname = (load_toml(d / "Cargo.toml").get("package") or {}).get("name")
        if not isinstance(pname, str):
            raise _LocalResolveFallback("manifest lacks package.name: %s" % d)
        visited_names.add(pname)

    if not (visited_names <= lock_path_names):
        raise _LocalResolveFallback("local manifests out of sync with Cargo.lock")

    if not joined:
        extra_lock = lock_path_names - visited_names
        if extra_lock:
            # Cargo.lock retains unactivated optional dependencies that `cargo metadata` omits.
            # Account for them (and their transitive Cargo.lock path closure); fall back for anything else.
            opt_seeds = []
            for d in visited:
                for idx, rec in enumerate(pkg_deps[d]):
                    if rec[1] and (d, idx) not in fired_edges:
                        if rec[2] is not None and (rec[2] / "Cargo.toml").is_file():
                            oname = (load_toml(rec[2] / "Cargo.toml").get("package") or {}).get("name")
                            if isinstance(oname, str):
                                opt_seeds.extend(lock_by_name.get(oname, []))
                        else:
                            opt_seeds.extend(lock_by_name.get(rec[3], []))
            opt_seen = set()
            opt_path_names = set()
            while opt_seeds:
                oi = opt_seeds.pop()
                if oi in opt_seen:
                    continue
                opt_seen.add(oi)
                if lock_pkgs[oi].get("source") is None:
                    opt_path_names.add(lock_pkgs[oi]["name"])
                for dep_spec in lock_pkgs[oi].get("dependencies") or []:
                    for tidx in resolve_lock_dep(dep_spec):
                        if tidx not in opt_seen:
                            opt_seeds.append(tidx)
            unaccounted = extra_lock - opt_path_names
            if unaccounted:
                raise _LocalResolveFallback("unaccounted Cargo.lock path packages: %s" % sorted(unaccounted))

    return sorted(dirs)


def _path_packages_local_via_py311(root, cargo_root, joined):
    """Run _path_packages_local under Homebrew Python 3.11+ when this process is macOS Python 3.9."""
    py = next((p for p in ("/opt/homebrew/bin/python3", "/usr/local/bin/python3") if os.access(p, os.X_OK)), None)
    if not py:
        raise _LocalResolveFallback("no Python 3.11+ with tomllib")
    script = (
        "import importlib.util, json, pathlib, sys; "
        "spec = importlib.util.spec_from_file_location('_ios_ffi_cache_local', sys.argv[1]); "
        "m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m); "
        "print(json.dumps(m._path_packages_local(pathlib.Path(sys.argv[2]), pathlib.Path(sys.argv[3]), sys.argv[4] == '1')))"
    )
    try:
        p = run_bounded([py, "-I", "-c", script, str(pathlib.Path(__file__).resolve()),
                         str(root), str(cargo_root), "1" if joined else "0"],
                        cwd=root, capture_output=True, text=True, timeout=LOCAL_PATH_PACKAGES_SECONDS)
    except (OSError, subprocess.TimeoutExpired) as e:
        raise _LocalResolveFallback(str(e))
    if p.returncode != 0:
        err = (p.stderr or p.stdout).strip()
        if "ToolFailed:" in err:
            raise ToolFailed(err.split("ToolFailed:", 1)[1].strip()[:300])
        raise _LocalResolveFallback(err[:300])
    try:
        dirs = json.loads(p.stdout)
    except ValueError as e:
        raise _LocalResolveFallback(str(e))
    if not isinstance(dirs, list) or not all(isinstance(d, str) for d in dirs):
        raise _LocalResolveFallback("unexpected py311 helper output")
    return dirs


def path_packages(root):
    """Repository-relative directories of the path packages the FFI workspace builds."""
    seam = os.environ.get("CMUX_IOS_FFI_PATH_PACKAGES")
    if seam is not None:
        return sorted({line.strip() for line in seam.splitlines() if line.strip()})
    ws = root / WORKSPACE
    joined = uses_joined_workspace(root)
    cargo_root = root / CARGO_ROOT if joined else ws
    # A build-xcframework.sh killed mid-build (a CI step timeout) leaves Cargo.lock patched; --locked below
    # would refuse it ("cannot update the lock file"), so put the checked-in lock back first.
    restore = ws / "scripts" / "restore-ios-patch-lock.sh"
    if restore.is_file():
        cmd(["bash", str(restore)], ws)
    try:
        if sys.version_info >= (3, 11):
            return _path_packages_local(root, cargo_root, joined)
        return _path_packages_local_via_py311(root, cargo_root, joined)
    except _LocalResolveFallback:
        return _path_packages_via_cargo(root, cargo_root, joined)


def _path_packages_via_cargo(root, cargo_root, joined):
    """Fallback when local Cargo.toml/Cargo.lock resolution cannot prove exact parity."""
    cmd(["cargo", "fetch", "--locked"], cargo_root)
    meta = json.loads(cmd(["cargo", "metadata", "--format-version", "1", "--locked", "--offline"], cargo_root))
    real = root.resolve()
    packages = meta.get("packages", [])
    if joined:
        by_id = {pkg["id"]: pkg for pkg in packages}
        nodes = {node["id"]: node for node in (meta.get("resolve") or {}).get("nodes", [])}
        # The workspace holds the whole Mac too: only what the FFI library builds (normal and build
        # dependencies, transitively) is an input, not its other members.
        start = [i for i, pkg in by_id.items() if pkg["name"] == FFI_PACKAGE]
        if not start:
            raise ToolFailed("cargo metadata names no package %s" % FFI_PACKAGE)
        built, todo = set(), list(start)
        while todo:
            pid = todo.pop()
            if pid in built:
                continue
            built.add(pid)
            for dep in (nodes.get(pid) or {}).get("deps", []):
                if any(k.get("kind") in (None, "build") for k in dep.get("dep_kinds") or [{}]):
                    todo.append(dep["pkg"])
        packages = [by_id[pid] for pid in built]
    dirs = set()
    for pkg in packages:
        if pkg.get("source") is not None:
            continue  # a registry or git dependency: pinned by Cargo.lock's checksum
        d = pathlib.Path(pkg["manifest_path"]).resolve().parent
        try:
            rel = d.relative_to(real)
        except ValueError:
            raise ToolFailed("path package %s is outside the repository" % d)
        dirs.add(rel.as_posix())
    return sorted(dirs)


def input_paths(root):
    """The workspace, each path package outside it, and any .cargo config above the workspace."""
    joined = uses_joined_workspace(root)
    paths = {WORKSPACE}
    if joined:
        paths.update(CARGO_ROOT + "/" + name for name in ("Cargo.toml", "Cargo.lock", "rust-toolchain.toml"))
    for d in path_packages(root):
        if d != WORKSPACE and not d.startswith(WORKSPACE + "/"):
            paths.add(d)
    for workspace in (WORKSPACE, CARGO_ROOT) if joined else (WORKSPACE,):
        parts = workspace.split("/")
        for i in range(len(parts) + 1):
            base = "/".join(parts[:i])
            for name in ("config", "config.toml"):
                rel = (base + "/" if base else "") + ".cargo/" + name
                if (root / rel).exists():
                    paths.add(rel)
    return sorted(paths)


def trees(root, rev, paths):
    """Each path's object id at REV ("" when it is not there), from one git process.

    One `git cat-file --batch-check` for every path, not one `git rev-parse` each: in a checkout
    with tens of thousands of packs every git process spends seconds opening them, and the key
    names about 45 paths (2026-11-25, a developer Mac with 50,619 packs: 70 s per key, 2 s batched).
    """
    paths = list(paths)
    if not paths:
        return {}
    for rel in paths:
        if "\n" in rel:
            raise NoKey("path with a newline: %r" % rel)
    p = subprocess.run(["git", "-C", str(root), "cat-file", "--batch-check=%(objectname) %(objecttype)"],
                       input="".join("%s:%s\n" % (rev, rel) for rel in paths), capture_output=True, text=True)
    if p.returncode != 0:
        raise ToolFailed("git cat-file --batch-check: %s" % p.stderr.strip()[:300])
    lines = p.stdout.splitlines()
    if len(lines) != len(paths):
        raise ToolFailed("git cat-file --batch-check answered %d lines for %d paths" % (len(lines), len(paths)))
    out = {}
    for rel, line in zip(paths, lines):
        oid = "" if line.endswith(" missing") else line.split(" ", 1)[0]
        if oid and (len(oid) != 40 or not set(oid) <= SHA_CHARS):
            raise NoKey("%s:%s is not a full object id: %r" % (rev, rel, oid))
        out[rel] = oid
    return out


def toolchain(root):
    seam = os.environ.get("CMUX_IOS_FFI_TOOLCHAIN")
    if seam is not None:
        return seam
    ws = root / WORKSPACE
    probes = (
        (["rustc", "-vV"], ""),
        (["cargo", "-V"], ""),
        (["xcodebuild", "-version"], ""),
        (["xcrun", "--sdk", "iphoneos", "--show-sdk-build-version"], "iphoneos "),
        (["xcrun", "--sdk", "iphonesimulator", "--show-sdk-build-version"], "iphonesimulator "),
    )
    with concurrent.futures.ThreadPoolExecutor(max_workers=len(probes)) as pool:
        lines = list(pool.map(lambda item: item[1] + cmd(item[0], ws), probes))
    lines.append("arch " + os.uname().machine)
    return "\n".join(lines)


def build_env():
    env = {name: value for name, value in os.environ.items()
           if (name in BUILD_ENV_NAMES or name.startswith(BUILD_ENV_PREFIXES)) and name not in BUILD_ENV_LOCATIONS}
    env.setdefault("IPHONEOS_DEPLOYMENT_TARGET", "17.0")
    # Values as their sha256: the manifest goes to the fleet store, where every step can read it, and a variable
    # with a matching prefix may hold a credential (CARGO_REGISTRIES_*_TOKEN). The key still follows every value.
    env = {name: hashlib.sha256(value.encode()).hexdigest() for name, value in env.items()}
    cargo_home = pathlib.Path(os.environ.get("CARGO_HOME") or pathlib.Path.home() / ".cargo")
    for name in ("config", "config.toml"):
        f = cargo_home / name
        if f.is_file():
            env["cargo-home/" + name] = hashlib.sha256(f.read_bytes()).hexdigest()
    return env


def inputs(root):
    paths = input_paths(root)
    dirty = git(root, "status", "--porcelain", "--untracked-files=all", "--", *paths).stdout.strip()
    if dirty:
        raise NoKey("FFI inputs differ from HEAD: " + dirty.splitlines()[0])
    t = trees(root, "HEAD", paths)
    missing = [p for p, tree in t.items() if not tree]
    if missing:
        raise NoKey("not tracked at HEAD: " + ", ".join(missing))
    return t


def compute_key(root):
    """The key and its manifest: canonical JSON of every input, whose sha256 is the key. The manifest names its
    component ("name") and key version ("v"), so the fleet store can check sha256(manifest) == key itself."""
    if os.environ.get("CMUX_IOS_FFI_TOOLCHAIN") is None:
        with concurrent.futures.ThreadPoolExecutor(max_workers=2) as pool:
            inputs_fut = pool.submit(inputs, root)
            toolchain_fut = pool.submit(toolchain, root)
            # Check inputs() first so NoKey (exit 3) keeps precedence over ToolFailed (exit 4).
            trees_map = inputs_fut.result()
            tools = toolchain_fut.result()
    else:
        trees_map = inputs(root)
        tools = toolchain(root)
    data = {"v": SCHEMA, "name": COMPONENT, "trees": trees_map, "toolchain": tools, "env": build_env()}
    blob = json.dumps(data, sort_keys=True, separators=(",", ":"))
    return hashlib.sha256(blob.encode()).hexdigest(), data, blob


def sha256(path):
    with open(path, "rb") as f:
        if hasattr(hashlib, "file_digest"):
            return hashlib.file_digest(f, "sha256").hexdigest()
        h = hashlib.sha256()
        buf = bytearray(262144)
        view = memoryview(buf)
        while True:
            n = f.readinto(buf)
            if not n:
                break
            h.update(view[:n])
        return h.hexdigest()


def listing(base):
    """Every regular file under base (relative path -> (sha256, size)); a link is refused."""
    items = []
    base_str = os.fspath(base)
    stack = [(base_str, "")]
    while stack:
        cur_dir, rel_prefix = stack.pop()
        try:
            with os.scandir(cur_dir) as entries:
                for entry in entries:
                    if entry.is_symlink():
                        raise ValueError("link in cache entry: %s" % entry.path)
                    if entry.is_dir(follow_symlinks=False):
                        stack.append((entry.path, f"{rel_prefix}{entry.name}/"))
                    elif entry.is_file(follow_symlinks=False):
                        items.append((
                            f"{rel_prefix}{entry.name}",
                            entry.path,
                            entry.stat(follow_symlinks=False).st_size,
                        ))
        except OSError:
            continue
    # Parallelize SHA-256 across the xcframework slices (e.g., two ~122 MiB static archives);
    # hashlib.file_digest releases the GIL in C, cutting verify/store hashing time ~2x.
    if len(items) > 1 and sum(sz for _, _, sz in items) >= (4 << 20):
        import concurrent.futures

        def _hash_one(item):
            rel, path, size = item
            return rel, [sha256(path), size]

        workers = min(4, len(items), os.cpu_count() or 2)
        with concurrent.futures.ThreadPoolExecutor(max_workers=workers) as pool:
            return dict(pool.map(_hash_one, items))
    return {rel: [sha256(path), size] for rel, path, size in items}


def cache_root():
    base = os.environ.get("CMUX_CI_CACHE_DIR")
    return pathlib.Path(base) / "ios-ffi" if base else None


def valid_key(key):
    return len(key) == 64 and set(key) <= KEY_CHARS


def verify(entry, key):
    """The entry's manifest names KEY and its payload is exactly the manifest's files."""
    try:
        manifest = json.loads((entry / "manifest.json").read_text())
    except (OSError, ValueError):
        return False, "no readable manifest"
    if manifest.get("schema") != SCHEMA or manifest.get("key") != key:
        return False, "manifest is for another key"
    try:
        got = listing(entry / "payload")
    except (OSError, ValueError) as e:
        return False, str(e)
    if got != manifest.get("files"):
        return False, "payload does not match its manifest"
    for out in OUTPUTS:
        if not (entry / "payload" / out).exists():
            return False, "payload lacks " + out
    return True, ""


def install(src, dst):
    if dst.is_dir() and not dst.is_symlink():
        shutil.rmtree(dst)
    elif dst.exists() or dst.is_symlink():
        dst.unlink()
    dst.parent.mkdir(parents=True, exist_ok=True)
    if src.is_dir():
        # One clonefile(2) where the cache and the checkout share a volume (Leo, 2026-12-09: "an APFS clone / we
        # should do this a lot more than we have"); a copy elsewhere.
        sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
        import apfs_clone
        if not apfs_clone.clone_directory(src, dst):
            shutil.copytree(src, dst, symlinks=True)
    else:
        shutil.copy2(src, dst)


@contextlib.contextmanager
def cache_lock(cache, exclusive, wait=True):
    """The cache's lock: restore holds it shared while it verifies and copies an entry, and
    prune and a dropped entry's removal hold it exclusive, so nothing is removed mid-copy.
    Yields False when wait is False and another step holds it."""
    cache.mkdir(parents=True, exist_ok=True)
    with open(cache / ".lock", "a") as f:
        flags = (fcntl.LOCK_EX if exclusive else fcntl.LOCK_SH) | (0 if wait else fcntl.LOCK_NB)
        try:
            fcntl.flock(f, flags)
        except BlockingIOError:
            yield False
            return
        try:
            yield True
        finally:
            fcntl.flock(f, fcntl.LOCK_UN)


def _prism_fetch(cache, key):
    try:
        import ios_ffi_prism_cache as prism_cache  # noqa: PLC0415

        res = prism_cache.restore_entry(ffi_key=key, dest_entry=cache / key)
        return "prism-cas" if res.get("hit") else ""
    except Exception:
        return ""


def _prism_store(entry, key):
    try:
        import ios_ffi_prism_cache as prism_cache  # noqa: PLC0415

        prism_cache.store_entry(ffi_key=key, src_entry=entry)
    except Exception:
        pass


def restore(root, key, inputs_file=None):
    cache = cache_root()
    if cache is None or not valid_key(key):
        print("ios-ffi cache: off (no CMUX_CI_CACHE_DIR)" if cache is None else "ios-ffi cache: bad key")
        return 1
    entry = cache / key
    fleet = ""
    if not entry.is_dir():
        fleet = _prism_fetch(cache, key) or fleet_fetch(cache, key) or seed_fetch(root, cache, key)
        if not fleet and inputs_file:
            fleet = coalesce(cache, key, json.loads(pathlib.Path(inputs_file).read_text()).get("manifest"))
        if not fleet:
            print("ios-ffi cache: miss %s" % key[:12])
            return 1
    with cache_lock(cache, exclusive=False):
        if not entry.is_dir():
            print("ios-ffi cache: miss %s" % key[:12])
            return 1
        ok, why = verify(entry, key)
        if ok:
            # A use, for least-recently-used pruning and the busy window.
            (entry / "used").write_text(str(int(time.time())) + "\n")
            for out in OUTPUTS:
                install(entry / "payload" / out, root / out)
            print("ios-ffi cache: hit %s%s" % (key[:12], " (" + fleet + ")" if fleet else ""))
            hit = True
        else:
            hit = False
    if hit:
        if fleet:
            if fleet != "prism-cas":
                _prism_store(entry, key)
            # A worker that only gets hits never stores, so a fetched entry bounds the cache here (after the
            # shared lock: prune takes the exclusive one; the new entry is busy, so it stays).
            prune(cache)
        return 0
    print("ios-ffi cache: dropped %s (%s)" % (key[:12], why))
    with cache_lock(cache, exclusive=True):
        if entry.is_dir() and not verify(entry, key)[0]:
            shutil.rmtree(entry, ignore_errors=True)
    return 6


def probe(inputs_file, out_file):
    paths = sorted(json.loads(pathlib.Path(inputs_file).read_text())["trees"])
    url = os.environ.get("CMUX_IOS_FFI_TRUSTED_URL", TRUSTED_URL)
    tmp = tempfile.mkdtemp(prefix="ios-ffi-tip.")
    try:
        p = subprocess.run(["git", "clone", "--quiet", "--bare", "--depth=1", "--filter=blob:none",
                            "--single-branch", "--branch", TRUSTED_BRANCH, url, tmp + "/tip.git"],
                           capture_output=True, text=True)
        if p.returncode != 0:
            print("ios-ffi cache: no %s tip (%s)" % (TRUSTED_BRANCH, p.stderr.strip()[:300]))
            return 1
        tip = pathlib.Path(tmp) / "tip.git"
        sha = git(tip, "rev-parse", "HEAD").stdout.strip()
        if len(sha) != 40 or not set(sha) <= SHA_CHARS:
            print("ios-ffi cache: %s tip is not a full commit sha: %r" % (TRUSTED_BRANCH, sha))
            return 1
        data = {"branch": TRUSTED_BRANCH, "sha": sha, "trees": trees(tip, "HEAD", paths)}
        pathlib.Path(out_file).write_text(json.dumps(data, sort_keys=True) + "\n")
        return 0
    finally:
        shutil.rmtree(tmp, ignore_errors=True)


# The fleet tier. The local cache is per worker: in 15 h (2026-11-26 21:45Z..11-27 12:30Z) 44 simulator steps missed
# and paid 31,407 s of FFI builds, and 13 of those misses were keys another worker had already built (a2b7b418 missed
# on 5 hosts). So a local miss asks the fleet's component store (the controller's /v1/components index, objects in its
# artifact store), and a fresh build goes there through the worker:
#   - the key is the sha256 of the manifest (every input tree, the toolchain, the build settings), the controller
#     accepts an entry only when sha256(manifest) == key, and this reader checks it again: an entry serves exactly the
#     inputs it names, never others;
#   - every file is named by its sha256 and size in the index; the download must match both, and the local entry it
#     becomes is verified file by file (verify) before anything is installed;
#   - the step never writes the store. It leaves its build in $CI_JOB_DIR/component-outputs/ios-ffi/<key>/ and the
#     worker uploads it after the step with its worker token, from its own tailnet node; the controller takes ios-ffi
#     entries only from a fleet worker's simulator step it ran (cmux#13742: fleet-wide sharing, all workers ours).
#     Entries are write-once (the first build of a key wins).
# CMUX_CI_COMPONENT_REMOTE=0 turns the tier off (no read, no export), as for the build's components.

def remote_off():
    return os.environ.get("CMUX_CI_COMPONENT_REMOTE", "1") == "0"


def controller_base():
    return (os.environ.get("CMUX_CI_CONTROLLER") or DEFAULT_CONTROLLER).rstrip("/")


def _deadline_http():
    sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
    import deadline_http
    return deadline_http


def _open(url, timeout, total=None):
    """GET, as a stream: each wait ends after TIMEOUT s of silence and the whole call by TOTAL (default TIMEOUT)
    (deadline_http.stream). Inside a step the host's tailnet identity authorizes the read; no token is sent."""
    import urllib.request
    # The artifact edge refuses urllib's default User-Agent.
    return _deadline_http().stream(urllib.request.Request(url, headers={"User-Agent": "cmux-ios-ffi-cache"}),
                                   total or timeout, stall=timeout, raise_errors=True)


def fleet_entry(key):
    """The store's entry for KEY, checked (its manifest hashes to KEY, its files are exactly FLEET_FILES), or None."""
    import urllib.error
    url = "%s/v1/components/%s/%s/%s" % (controller_base(), FLEET_NAMESPACE, COMPONENT, key)
    try:
        with _open(url, 10) as res:
            entry = json.loads(res.read(1 << 20))
    except urllib.error.HTTPError as e:
        if e.code != 404:
            print("ios-ffi cache: fleet store answered %d for %s" % (e.code, key[:12]))
        return None
    except (OSError, ValueError, http.client.HTTPException) as e:
        print("ios-ffi cache: fleet store unavailable (%s)" % e)
        return None
    manifest = entry.get("manifest") if isinstance(entry, dict) else None
    if not isinstance(manifest, str) or hashlib.sha256(manifest.encode()).hexdigest() != key:
        print("ios-ffi cache: fleet entry %s does not hash to its key; ignored" % key[:12])
        return None
    files = entry.get("files")
    rows = {}
    for f in files if isinstance(files, list) else []:
        name, digest, size = (f.get("name"), f.get("sha256"), f.get("size")) if isinstance(f, dict) else (None,) * 3
        if (name in FLEET_FILES and name not in rows and isinstance(digest, str) and digest.startswith("sha256:")
                and valid_key(digest[7:]) and type(size) is int and 0 < size <= FLEET_MAX_FILE):
            rows[name] = (digest, size)
    if sorted(rows) != sorted(FLEET_FILES) or len(files) != len(FLEET_FILES):
        print("ios-ffi cache: fleet entry %s has an unexpected file list; ignored" % key[:12])
        return None
    try:
        data = json.loads(manifest)
    except ValueError:
        return None
    if not isinstance(data, dict) or data.get("v") != SCHEMA or data.get("name") != COMPONENT:
        print("ios-ffi cache: fleet entry %s is another schema; ignored" % key[:12])
        return None
    return {"manifest": data, "files": rows, "worker": str(entry.get("worker", ""))[:64]}


def download(name, digest, size, target):
    """One object through the controller's signed URL; its bytes must match DIGEST and SIZE."""
    with _open("%s/v1/artifacts/%s/url" % (controller_base(), digest), 30) as res:
        url = json.loads(res.read(64 << 10)).get("url", "")
    if not isinstance(url, str) or not url.startswith(("https://", "http://")):
        raise OSError("no download URL for " + name)
    h, total = hashlib.sha256(), 0
    deadline = time.monotonic() + FLEET_DOWNLOAD_SECONDS
    with _open(url, 60, FLEET_DOWNLOAD_SECONDS) as res, open(target, "wb") as out:
        while True:
            if time.monotonic() > deadline:
                raise TimeoutError("%s took longer than %d s; building is faster" % (name, FLEET_DOWNLOAD_SECONDS))
            chunk = res.read(1 << 20)
            if not chunk:
                break
            total += len(chunk)
            if total > size:
                raise ValueError("%s is larger than its index entry" % name)
            h.update(chunk)
            out.write(chunk)
    if total != size or "sha256:" + h.hexdigest() != digest:
        raise ValueError("%s does not match its sha256 and size" % name)


def _validate_member(m, top, rooted):
    parts = pathlib.PurePosixPath(m.name).parts
    if rooted and not m.name.startswith("/"):
        parts = (top,) + parts
    if (not parts or parts[0] != top or ".." in parts or m.name.startswith("/")
            or not (m.isreg() or m.isdir()) or m.issparse() or m.size < 0):
        raise ValueError("archive member %r is not a file or directory of the xcframework" % m.name)
    return "/".join(parts)


def _extract_member_hashed(tar, m, target, *, remaining):
    h = hashlib.sha256()
    written = 0
    with tar.extractfile(m) as src, open(target, "wb") as out:
        while True:
            chunk = src.read(1 << 20)
            if not chunk:
                break
            written += len(chunk)
            if written > remaining:
                raise ValueError("archive unpacks larger than %d bytes" % FLEET_MAX_FILE)
            h.update(chunk)
            out.write(chunk)
    os.chmod(target, 0o755 if m.mode & 0o111 else 0o644)
    return h.hexdigest(), written


def unpack(tar_path, dest, rooted=False, *, rel_prefix=None):
    """The xcframework archive into DEST: regular files and directories only, every name inside the xcframework.
    ROOTED: the archive holds the xcframework's contents (./Info.plist, as r2-cache.sh saves a directory), not the
    xcframework directory itself. Returns {rel_path: [sha256, size]} hashed in-flight."""
    import tarfile
    top = pathlib.PurePosixPath(XCFRAMEWORK).name
    prefix = (rel_prefix.rstrip("/") + "/") if rel_prefix else ""
    files = {}
    with tarfile.open(tar_path, "r:") as tar:
        members = tar.getmembers()
        names = [_validate_member(m, top, rooted) for m in members]
        if sum(m.size for m in members) > FLEET_MAX_FILE:
            raise ValueError("archive unpacks larger than %d bytes" % FLEET_MAX_FILE)
        total = 0
        for m, name in zip(members, names):
            target = dest / name
            if m.isdir():
                target.mkdir(parents=True, exist_ok=True)
                continue
            target.parent.mkdir(parents=True, exist_ok=True)
            digest, written = _extract_member_hashed(tar, m, target, remaining=FLEET_MAX_FILE - total)
            total += written
            files[prefix + name] = [digest, written]
    return files


def _unpack_stream(stream, dest, *, rooted=False, rel_prefix=None):
    import tarfile
    top = pathlib.PurePosixPath(XCFRAMEWORK).name
    prefix = (rel_prefix.rstrip("/") + "/") if rel_prefix else ""
    files = {}
    total = 0
    with tarfile.open(fileobj=stream, mode="r|") as tar:
        for m in tar:
            name = _validate_member(m, top, rooted)
            if total + m.size > FLEET_MAX_FILE:
                raise ValueError("archive unpacks larger than %d bytes" % FLEET_MAX_FILE)
            target = dest / name
            if m.isdir():
                target.mkdir(parents=True, exist_ok=True)
                continue
            target.parent.mkdir(parents=True, exist_ok=True)
            digest, written = _extract_member_hashed(tar, m, target, remaining=FLEET_MAX_FILE - total)
            total += written
            files[prefix + name] = [digest, written]
    return files


def _copy_file_hashed(src, dst):
    if src.is_symlink():
        raise ValueError("link in cache entry: %s" % src)
    dst.parent.mkdir(parents=True, exist_ok=True)
    h = hashlib.sha256()
    written = 0
    with open(src, "rb") as fin, open(dst, "wb") as fout:
        while True:
            chunk = fin.read(1 << 20)
            if not chunk:
                break
            written += len(chunk)
            h.update(chunk)
            fout.write(chunk)
    return [h.hexdigest(), written]


def fleet_fetch(cache, key):
    """Install the fleet store's entry for KEY as a local entry; a description of it on success, else ""."""
    if remote_off():
        return ""
    entry = fleet_entry(key)
    if entry is None:
        return ""
    started = time.monotonic()
    cache.mkdir(parents=True, exist_ok=True)
    tmp = pathlib.Path(tempfile.mkdtemp(prefix=".tmp.", dir=cache))
    try:
        items = sorted(entry["files"].items())
        if len(items) > 1:
            with concurrent.futures.ThreadPoolExecutor(max_workers=len(items)) as pool:
                futs = [pool.submit(download, name, digest, size, tmp / name) for name, (digest, size) in items]
                for fut in futs:
                    fut.result()
        else:
            for name, (digest, size) in items:
                download(name, digest, size, tmp / name)
        total = sum(size for _, (_, size) in items)
        payload = tmp / "payload"
        xcf_parent = pathlib.PurePosixPath(XCFRAMEWORK).parent
        files = unpack(tmp / XCF_TAR, payload / xcf_parent, rel_prefix=xcf_parent.as_posix())
        swift = payload / SWIFT
        swift.parent.mkdir(parents=True, exist_ok=True)
        os.rename(tmp / SWIFT_FILE, swift)
        swift_digest, swift_size = entry["files"][SWIFT_FILE]
        files[SWIFT] = [swift_digest[7:], swift_size]
        (tmp / XCF_TAR).unlink()
        for out in OUTPUTS:
            if not (payload / out).exists():
                raise ValueError("the fleet entry lacks " + out)
        trees = entry["manifest"].get("trees")
        manifest = {"schema": SCHEMA, "key": key, "inputs": trees if isinstance(trees, dict) else {},
                    "landed": False, "trusted": None, "fleet": {"worker": entry["worker"]},
                    "files": files, "created_at": int(time.time())}
        (tmp / "manifest.json").write_text(json.dumps(manifest, indent=1, sort_keys=True) + "\n")
        try:
            os.rename(tmp, cache / key)
        except OSError:
            shutil.rmtree(tmp, ignore_errors=True)  # another step installed the key first; restore verifies it
    except Exception as e:  # never fatal: a miss builds
        shutil.rmtree(tmp, ignore_errors=True)
        print("ios-ffi cache: fleet entry %s not used (%s: %s)" % (key[:12], type(e).__name__, e))
        return ""
    built = " built on " + entry["worker"] if entry["worker"] else ""
    return "fleet store%s, %d MiB in %.1f s" % (built, total >> 20, time.monotonic() - started)


# The R2 seed tier (2026-11-29). Leo: "can we do faster iphone builds?" A device-app step (the since-removed cnx-ios-try, his phone) missed
# both tiers above and built the FFI for 394 s at 1e45d133, though ios-link-ffi-cache-seed.yml had put that exact
# xcframework in R2 at 00:52:56Z, 17 minutes before the step started: every feat-cmux-next push seeds it there, and the
# fleet key changes ~88 times a day (the toolchain and the ~53 path packages), so a step on a fresh worker or a new
# key misses the fleet store but finds the seed. The download is ~69 MB (7 s over the public edge, 2026-11-29).
#   - The object is the seed workflow's: cmux-next-ios-link-ffi-xcf-fleet-v1-<scripts/ci/ios_link_ffi_key.py>.tar.zst,
#     the git object ids of every input the build reads, the checked-in bindings among them (the workflow's drift
#     check compared the generated ones with them). The key is computed here from this checkout's HEAD, and those
#     paths must be clean, so the seed serves exactly the inputs it was built from.
#   - Only the seed workflow's r2 job writes there, on a feat-cmux-next push, in the next-cache-writer environment
#     (R2 write keys); the read is the public URL, no credentials. The bindings come from this checkout (they are in
#     the key), the xcframework from the seed, unpacked with the same checks as a fleet entry.
#   - It becomes a local entry under this step's key (the next step on this worker hits locally) and is not exported
#     to the fleet store: the store takes only builds a step made.
#   - Off with CMUX_CI_COMPONENT_REMOTE=0 or CMUX_IOS_FFI_SEED_URL="" (the test seam: the objects' base URL).
SEED_URL = "https://ci-cache-next.cmux.com/v1/any/objects/"
SEED_PREFIX = "cmux-next-ios-link-ffi-xcf-fleet-v1-"
SEED_KEY_SECONDS = 60


def seed_key(root):
    """ios_link_ffi_key.py's key of ROOT's HEAD and its input paths, or (None, why)."""
    script = pathlib.Path(__file__).resolve().with_name("ios_link_ffi_key.py")
    # It needs tomllib (3.11+); a worker's python3 may be macOS's 3.9 (a fleet Mac, 2026-11-29) beside Homebrew's.
    python = sys.executable
    if sys.version_info < (3, 11):
        python = next((p for p in ("/opt/homebrew/bin/python3", "/usr/local/bin/python3") if os.access(p, os.X_OK)),
                      python)
    try:
        p = run_bounded([python, "-I", str(script), "--list"], cwd=root, capture_output=True, text=True,
                           timeout=SEED_KEY_SECONDS)
    except (OSError, subprocess.TimeoutExpired) as e:
        return None, str(e)
    lines = p.stdout.split("\n")
    lines = [line for line in lines if line]
    if p.returncode != 0 or not lines:
        return None, (p.stderr.strip().splitlines() or ["exit %d" % p.returncode])[-1][:200]
    key, paths = lines[-1], [line.split(" ", 1)[1] for line in lines[:-1] if " " in line]
    if len(key) != 32 or not set(key) <= KEY_CHARS or not paths:
        return None, "unexpected key %r" % key[:40]
    dirty = git(root, "status", "--porcelain", "--untracked-files=all", "--", *paths).stdout.strip()
    if dirty:
        return None, "its inputs differ from HEAD: " + dirty.splitlines()[0]
    return key, ""


def _zstd_exe():
    return shutil.which("zstd") or next((p for p in ("/opt/homebrew/bin/zstd", "/usr/local/bin/zstd")
                                         if os.access(p, os.X_OK)), None)


def zstd_to_tar(src, target):
    """Decompress SRC into TARGET: the zstd command (fleet Macs have Homebrew's), else Python 3.14's compression.zstd."""
    exe = _zstd_exe()
    if exe:
        run_bounded([exe, "-q", "-d", "-f", str(src), "-o", str(target)], check=True, capture_output=True,
                       timeout=FLEET_DOWNLOAD_SECONDS)
        return
    try:
        from compression import zstd
    except ImportError:
        raise OSError("no zstd command or module")
    with zstd.open(src, "rb") as res, open(target, "wb") as out:
        shutil.copyfileobj(res, out)


def unpack_zstd_stream(src, dest, *, rooted=False, rel_prefix=None):
    """Stream zstd decompression directly into tar unpack + in-flight SHA-256, avoiding a ~250 MiB temp .tar."""
    exe = _zstd_exe()
    if exe:
        proc = subprocess.Popen(
            [exe, "-q", "-d", "-c", str(src)],
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            stdin=subprocess.DEVNULL,
            start_new_session=True,
        )
        ok = False
        try:
            assert proc.stdout is not None and proc.stderr is not None
            files = _unpack_stream(proc.stdout, dest, rooted=rooted, rel_prefix=rel_prefix)
            proc.stdout.close()
            try:
                err = proc.stderr.read(4096)
                rc = proc.wait(timeout=FLEET_DOWNLOAD_SECONDS)
            except subprocess.TimeoutExpired:
                terminate(proc)
                raise TimeoutError("zstd decompression timed out")
            if rc != 0:
                detail = err.decode("utf-8", "replace").strip()[:200]
                raise OSError("zstd failed (exit %d)%s" % (rc, ": " + detail if detail else ""))
            ok = True
            return files
        finally:
            if not ok:
                for pipe in (proc.stdout, proc.stderr):
                    if pipe is not None:
                        with contextlib.suppress(OSError):
                            pipe.close()
                terminate(proc)
            elif proc.stderr is not None:
                with contextlib.suppress(OSError):
                    proc.stderr.close()
    try:
        from compression import zstd
    except ImportError:
        raise OSError("no zstd command or module")
    with zstd.open(src, "rb") as stream:
        return _unpack_stream(stream, dest, rooted=rooted, rel_prefix=rel_prefix)


def seed_fetch(root, cache, key):
    """Install the R2 seed of ROOT's FFI inputs as the local entry for KEY; a description on success, else ""."""
    base = os.environ.get("CMUX_IOS_FFI_SEED_URL", SEED_URL)
    if remote_off() or not base:
        return ""
    started = time.monotonic()
    narrow, why = seed_key(root)
    if narrow is None:
        print("ios-ffi cache: no R2 seed key (%s)" % why)
        return ""
    import urllib.error
    url = base.rstrip("/") + "/" + SEED_PREFIX + narrow + ".tar.zst"
    cache.mkdir(parents=True, exist_ok=True)
    tmp = pathlib.Path(tempfile.mkdtemp(prefix=".tmp.", dir=cache))
    try:
        total = 0
        deadline = time.monotonic() + FLEET_DOWNLOAD_SECONDS
        with _open(url, 30, FLEET_DOWNLOAD_SECONDS) as res, open(tmp / "seed.tar.zst", "wb") as out:
            while True:
                if time.monotonic() > deadline:
                    raise TimeoutError("took longer than %d s; building is faster" % FLEET_DOWNLOAD_SECONDS)
                chunk = res.read(1 << 20)
                if not chunk:
                    break
                total += len(chunk)
                if total > FLEET_MAX_FILE:
                    raise ValueError("larger than %d bytes" % FLEET_MAX_FILE)
                out.write(chunk)
        payload = tmp / "payload"
        xcf_parent = pathlib.PurePosixPath(XCFRAMEWORK).parent
        files = unpack_zstd_stream(
            tmp / "seed.tar.zst",
            payload / xcf_parent,
            rooted=True,
            rel_prefix=xcf_parent.as_posix(),
        )
        (tmp / "seed.tar.zst").unlink()
        if not (payload / XCFRAMEWORK / "Info.plist").is_file():
            raise ValueError("the seed has no Info.plist")
        # Copy and hash the checked-in bindings in one pass (in the seed's key, clean per seed_key).
        files[SWIFT] = _copy_file_hashed(root / SWIFT, payload / SWIFT)
        manifest = {"schema": SCHEMA, "key": key, "inputs": {}, "landed": False, "trusted": None,
                    "seed": {"key": narrow, "url": url}, "files": files, "created_at": int(time.time())}
        (tmp / "manifest.json").write_text(json.dumps(manifest, indent=1, sort_keys=True) + "\n")
        try:
            os.rename(tmp, cache / key)
        except OSError:
            shutil.rmtree(tmp, ignore_errors=True)  # another step installed the key first; restore verifies it
    except urllib.error.HTTPError as e:
        shutil.rmtree(tmp, ignore_errors=True)
        print("ios-ffi cache: no R2 seed %s (%d)" % (narrow[:12], e.code))
        return ""
    except Exception as e:  # never fatal: a miss builds
        shutil.rmtree(tmp, ignore_errors=True)
        print("ios-ffi cache: R2 seed %s not used (%s: %s)" % (narrow[:12], type(e).__name__, e))
        return ""
    return "R2 seed %s, %d MiB in %.1f s" % (narrow[:12], total >> 20, time.monotonic() - started)


# Build claims (2026-11-28, cmux#13742). With the fleet tier live, 5 of the 6 repeat builds in 8.6 h were steps that
# missed one key at the same time on different workers and each built it. On a miss a step now claims the key at the
# controller (hq components_claim.go; the claim takes the proofs of the write it announces: the step's worker node,
# a running simulator step, input trees of its commit). The first claim builds; a step that finds the key claimed
# waits for its entry, at most CLAIM_WAIT_SECONDS (CMUX_IOS_FFI_CLAIM_WAIT), and builds it too past that or when
# the holder ends without one. Only a step whose worker publishes a marked build while the step runs claims
# (CMUX_CI_COMPONENT_EARLY=1 with CMUX_CI_JOB_ID, hq components_ready.go): another worker's entry would come only
# after the step's tests. Any other step still waits. Every failure to read or claim builds, as before.

def _claim(method, key, body=None, wait=0):
    """One claim call; the controller's answer ({"state": free|mine|claimed|present, ...}) or None."""
    import urllib.error
    import urllib.request
    url = "%s/v1/components/%s/%s/%s/claim" % (controller_base(), FLEET_NAMESPACE, COMPONENT, key)
    if wait:
        url += "?wait=%d" % wait
    data = json.dumps(body).encode() if body is not None else None
    req = urllib.request.Request(url, data=data, method=method,
                                 headers={"User-Agent": "cmux-ios-ffi-cache", "Content-Type": "application/json"})
    try:
        # A claim reads the step's commit at the controller (a cold fetch takes up to ~45 s); a waiting read
        # answers by its wait. Any other answer than 200 or 409 (an older controller's 400/405, a 503) builds.
        _, raw, _ = _deadline_http().request(req, wait + 15 if method == "GET" else 50, max_bytes=64 << 10,
                                             raise_errors=True)
        answer = json.loads(raw)
    except urllib.error.HTTPError as e:
        if e.code != 409:
            print("ios-ffi cache: claim %s answered %d (%s)" % (key[:12], e.code, e.read(300).decode("utf-8", "replace").strip()))
            return None
        try:
            answer = json.loads(e.read(64 << 10))
        except ValueError:
            return None
    except (OSError, ValueError, http.client.HTTPException) as e:
        print("ios-ffi cache: claim %s unavailable (%s)" % (key[:12], e))
        return None
    return answer if isinstance(answer, dict) and isinstance(answer.get("state"), str) else None


def claim_job():
    """The step's job id when its worker lets it claim, else ""."""
    job = os.environ.get("CMUX_CI_JOB_ID", "")
    ok = os.environ.get("CMUX_CI_COMPONENT_EARLY") == "1" and os.environ.get("CI_JOB_DIR") and 0 < len(job) <= 64
    return job if ok else ""


def claim_file(key):
    return pathlib.Path(os.environ["CI_JOB_DIR"]) / EXPORT_DIR / COMPONENT / (key + CLAIM_SUFFIX)


def claimed(key):
    """Whether this step holds the claim of KEY."""
    try:
        return claim_file(key).is_file()
    except KeyError:
        return False


def release_claim(key, manifest):
    """Drop this step's claim of KEY (its build was not exported), so a waiting step builds it now."""
    if not claimed(key) or not isinstance(manifest, str):
        return
    try:
        claim_file(key).unlink()
    except OSError:
        pass
    answer = _claim("DELETE", key, {"manifest": manifest, "job": claim_job()})
    if answer is not None:
        print("ios-ffi cache: released the claim of %s" % key[:12])


def coalesce(cache, key, manifest):
    """On a miss: claim KEY (return "": build it), or wait for the step that claimed it and install its entry
    (a description of the entry), or give up waiting ("": build it too)."""
    if remote_off() or not isinstance(manifest, str) or hashlib.sha256(manifest.encode()).hexdigest() != key:
        return ""
    job = claim_job()
    body = {"manifest": manifest, "job": job}

    def take():
        return _claim("POST", key, body) if job else _claim("GET", key)

    try:
        budget = float(os.environ.get("CMUX_IOS_FFI_CLAIM_WAIT", CLAIM_WAIT_SECONDS))
    except ValueError:
        budget = CLAIM_WAIT_SECONDS
    started = time.monotonic()
    answer, holder = take(), None
    reads = int(budget / CLAIM_READ_SECONDS) * 4 + 8  # a controller that answers a waiting read at once is no wait
    while answer is not None:
        state = answer["state"]
        if state == "mine":
            try:
                claim_file(key).parent.mkdir(parents=True, exist_ok=True)
                claim_file(key).write_bytes(b"")
            except OSError as e:
                print("ios-ffi cache: claim of %s not recorded (%s)" % (key[:12], e))
            print("ios-ffi cache: claimed %s; steps that miss it now wait for this build" % key[:12])
            return ""
        if state == "present":
            waited = time.monotonic() - started
            fleet = fleet_fetch(cache, key)
            if fleet and holder:
                return "%s, after waiting %.0f s for its build" % (fleet, waited)
            return fleet
        if state != "claimed":
            return ""  # free and this step may not claim: build
        left = budget - (time.monotonic() - started)
        who = "step %s on %s" % (str(answer.get("job", "?"))[:32], str(answer.get("worker", "?"))[:64])
        if holder is None:
            holder = who
            print("ios-ffi cache: %s is being built by %s; waiting for it (at most %d s)" % (key[:12], who, budget),
                  flush=True)
        reads -= 1
        if left <= 0 or reads < 0:
            print("ios-ffi cache: waited %.0f s for %s of %s; building it too" % (time.monotonic() - started, who, key[:12]))
            return ""
        answer = _claim("GET", key, wait=max(1, min(CLAIM_READ_SECONDS, int(left + 0.999))))
        if answer is not None and answer["state"] == "free":
            print("ios-ffi cache: %s ended without an entry for %s" % (who, key[:12]))
            answer = take()
    return ""


def write_tar(src, target):
    """SRC (a directory) as an uncompressed archive whose bytes depend only on the files: sorted, no owner, mtime 0."""
    import tarfile

    def clean(info):
        info.uid = info.gid = 0
        info.uname = info.gname = ""
        info.mtime = 0
        info.mode = 0o755 if info.isdir() or info.mode & 0o111 else 0o644
        return info

    with tarfile.open(target, "w", format=tarfile.PAX_FORMAT) as tar:
        tar.add(src, arcname=src.name, recursive=False, filter=clean)
        for dirpath, dirnames, filenames in os.walk(src):
            dirnames.sort()
            for name in dirnames + sorted(filenames):
                p = pathlib.Path(dirpath) / name
                if p.is_symlink():
                    raise ValueError("link in the xcframework: %s" % p)
                tar.add(p, arcname=str(pathlib.PurePosixPath(src.name) / p.relative_to(src).as_posix()),
                        recursive=False, filter=clean)


def export(entry, key, manifest):
    """Leave ENTRY (a build this step published locally) for the worker to publish to the fleet store. Never fatal."""
    job = os.environ.get("CI_JOB_DIR", "")
    if not job or remote_off() or not isinstance(manifest, str):
        return False
    if hashlib.sha256(manifest.encode()).hexdigest() != key or len(manifest.encode()) > FLEET_MAX_MANIFEST:
        print("ios-ffi cache: %s not exported for the fleet store (manifest is not its key or too large)" % key[:12])
        return False
    out = pathlib.Path(job) / EXPORT_DIR / COMPONENT / key
    if out.exists():
        return True
    try:
        out.parent.mkdir(parents=True, exist_ok=True)
        staging = pathlib.Path(tempfile.mkdtemp(prefix=".incoming.", dir=out.parent))
        try:
            write_tar(entry / "payload" / XCFRAMEWORK, staging / XCF_TAR)
            shutil.copyfile(entry / "payload" / SWIFT, staging / SWIFT_FILE)
            (staging / "manifest.json").write_bytes(manifest.encode())
            os.rename(staging, out)
        finally:
            shutil.rmtree(staging, ignore_errors=True)
        # Last, beside the finished output: a worker that publishes while the step runs takes only a marked one
        # (hq components_ready.go), so steps waiting on this step's claim get the entry minutes before the step ends.
        (out.parent / (key + ".ready")).write_bytes(b"")
    except (OSError, ValueError) as e:
        print("ios-ffi cache: %s not exported for the fleet store (%s)" % (key[:12], e))
        return False
    print("ios-ffi cache: %s left for the fleet store" % key[:12])
    return True


def last_use(entry):
    """When an entry was last restored or written (its `used` file, else its manifest)."""
    for name in ("used", "manifest.json"):
        try:
            return (entry / name).stat().st_mtime
        except OSError:
            pass
    try:
        return entry.stat().st_mtime
    except OSError:
        return 0.0


def prune(cache, now=None):
    """Keep at most KEEP_ENTRIES entries, none unused for MAX_AGE_SECONDS; never a busy one.
    Runs under the exclusive lock, so no restore is copying; skipped when another step holds it."""
    now = time.time() if now is None else now
    removed = []
    with cache_lock(cache, exclusive=True, wait=False) as held:
        if not held:
            return removed
        entries = sorted((p for p in cache.iterdir() if p.is_dir() and valid_key(p.name)),
                         key=last_use, reverse=True)
        for i, entry in enumerate(entries):
            idle = now - last_use(entry)
            if idle < BUSY_SECONDS:
                continue
            if i >= KEEP_ENTRIES or idle >= MAX_AGE_SECONDS:
                shutil.rmtree(entry, ignore_errors=True)
                removed.append(entry.name)
    # Temp dirs a killed step left behind (a day old: no build takes that long).
    for stale in cache.glob(".tmp.*"):
        try:
            if now - stale.lstat().st_mtime > 86400:
                shutil.rmtree(stale, ignore_errors=True)
        except OSError:
            pass
    return removed


def store(root, inputs_file, tip_file):
    cache = cache_root()
    if cache is None:
        return 0
    recorded = json.loads(pathlib.Path(inputs_file).read_text())
    key, want = recorded["key"], recorded["trees"]
    if not valid_key(key):
        return 0
    exported = False
    try:
        if (cache / key).is_dir():
            # Another step on this worker stored the key first: the steps waiting on this step's claim still get it.
            if claimed(key) and verify(cache / key, key)[0]:
                exported = export(cache / key, key, recorded.get("manifest"))
            return 0
        exported = store_build(root, cache, key, want, recorded, tip_file)
        return 0
    finally:
        if not exported:
            release_claim(key, recorded.get("manifest"))


def store_build(root, cache, key, want, recorded, tip_file):
    """Publish ROOT's build of KEY in the local cache and export it; whether it was exported for the fleet store."""
    try:
        tip = json.loads(pathlib.Path(tip_file).read_text())
    except (OSError, ValueError):
        tip = {}
    # The checkout still holds the inputs the key names (the build changed none of them).
    paths = sorted(want)
    dirty = git(root, "status", "--porcelain", "--untracked-files=all", "--", *paths).stdout.strip()
    if dirty or trees(root, "HEAD", paths) != want:
        print("ios-ffi cache: not stored, the FFI inputs changed during the build")
        return False
    # Landed or a branch's: either is stored under its own key (see the module doc).
    landed = tip.get("trees") == want
    if not tip:
        how = "branch build, no %s tip to compare with" % TRUSTED_BRANCH
    elif landed:
        how = "inputs as on %s %s" % (TRUSTED_BRANCH, str(tip.get("sha", ""))[:12])
    else:
        changed = sorted(p for p in want if tip.get("trees", {}).get(p) != want[p])
        how = "branch build, inputs differ from %s %s (%s)" % (
            TRUSTED_BRANCH, str(tip.get("sha", ""))[:12], ", ".join(changed))
    for out in OUTPUTS:
        if not (root / out).exists():
            print("ios-ffi cache: not stored, no " + out)
            return False
    if (root / XCFRAMEWORK / SIMULATOR_ONLY).exists():
        print("ios-ffi cache: not stored, a simulator-only build (build-xcframework.sh --simulator-only) is not the "
              "framework its key names")
        return False
    cache.mkdir(parents=True, exist_ok=True)
    tmp = pathlib.Path(tempfile.mkdtemp(prefix=".tmp.", dir=cache))
    try:
        for out in OUTPUTS:
            install(root / out, tmp / "payload" / out)
        manifest = {"schema": SCHEMA, "key": key, "inputs": want, "landed": landed,
                    "trusted": {k: tip.get(k) for k in ("branch", "sha")} if landed else None,
                    "files": listing(tmp / "payload"), "created_at": int(time.time())}
        (tmp / "manifest.json").write_text(json.dumps(manifest, indent=1, sort_keys=True) + "\n")
        try:
            os.rename(tmp, cache / key)
        except OSError as e:
            shutil.rmtree(tmp, ignore_errors=True)
            if verify(cache / key, key)[0]:
                # Another step published the key first; either build serves (and goes to the store if claimed).
                return export(cache / key, key, recorded.get("manifest")) if claimed(key) else False
            raise RuntimeError("could not publish %s: %s" % (key[:12], e))
    except BaseException:
        shutil.rmtree(tmp, ignore_errors=True)
        raise
    print("ios-ffi cache: stored %s (%s)" % (key[:12], how))
    _prism_store(cache / key, key)
    exported = export(cache / key, key, recorded.get("manifest"))
    removed = prune(cache)
    if removed:
        print("ios-ffi cache: pruned %d old entries (%s)" % (len(removed), ", ".join(k[:12] for k in removed)))
    return exported


def tree_bytes(base):
    total = 0
    stack = [os.fspath(base)]
    while stack:
        cur = stack.pop()
        try:
            with os.scandir(cur) as entries:
                for entry in entries:
                    try:
                        if entry.is_dir(follow_symlinks=False):
                            stack.append(entry.path)
                        else:
                            total += entry.stat(follow_symlinks=False).st_size
                    except OSError:
                        pass
        except OSError:
            pass
    return total


def crate_of(entry):
    """The crate an artifact under deps/, .fingerprint/, build/ or incremental/ belongs to,
    '-' as '_' (libcmux_wg-0123abcd.rlib, cmux-wg-0123abcd -> cmux_wg); "" for other names."""
    name = entry.split(".", 1)[0] if not entry.startswith(".") else ""
    if name.startswith("lib"):
        name = name[3:]
    if "-" not in name:
        return ""
    return name.rsplit("-", 1)[0].replace("-", "_")


def local_crates(root):
    """The names of the path packages the FFI workspace builds ('-' as '_')."""
    names = set()
    for d in path_packages(root):
        try:
            text = (root / d / "Cargo.toml").read_text()
        except OSError:
            continue
        section = ""
        for line in text.splitlines():
            line = line.strip()
            if line.startswith("["):
                section = line
            elif section == "[package]" and line.startswith("name") and "=" in line:
                names.add(line.split("=", 1)[1].strip().strip('"\'').replace("-", "_"))
                break
    return names


def trim_target(slot, root, started):
    """Remove the path crates' artifacts this build superseded: every step's checkout is a new
    path, so cargo builds them under a new hash each step and the old ones are never used again.
    Registry crates' artifacts stay (that is the point of the slot). Then empty a slot past
    TARGET_CAP_BYTES. Returns (files removed, slot bytes after)."""
    names = local_crates(root)
    removed = 0
    stack = [os.fspath(slot)]
    while stack:
        dirpath = stack.pop()
        if os.path.basename(dirpath) in TARGET_ARTIFACT_DIRS:
            entries = []
            try:
                with os.scandir(dirpath) as scan:
                    for entry in scan:
                        crate = crate_of(entry.name)
                        if crate in names:
                            try:
                                entries.append((crate, entry.path, entry.stat(follow_symlinks=False).st_mtime,
                                                entry.is_dir(follow_symlinks=False)))
                            except OSError:
                                pass
            except OSError:
                continue
            fresh = {crate for crate, _, mtime, _ in entries if mtime >= started}
            for crate, p, mtime, is_dir in entries:
                if crate in fresh and mtime < started:
                    if is_dir:
                        shutil.rmtree(p, ignore_errors=True)
                    else:
                        with contextlib.suppress(OSError):
                            os.unlink(p)
                    removed += 1
            continue
        try:
            with os.scandir(dirpath) as scan:
                for entry in scan:
                    if entry.is_dir(follow_symlinks=False):
                        stack.append(entry.path)
        except OSError:
            continue
    size = tree_bytes(slot)
    if size > TARGET_CAP_BYTES:
        for child in list(slot.iterdir()):
            if child.is_dir() and not child.is_symlink():
                shutil.rmtree(child, ignore_errors=True)
            elif child.name != "toolchain.txt":
                with contextlib.suppress(OSError):
                    child.unlink()
        print("ios-ffi target: emptied %s (%d GiB, past %d GiB)" % (slot.name, size >> 30, TARGET_CAP_BYTES >> 30))
        size = 0
    return removed, size


def run_build(argv, rc_file, env=None):
    """Run the build and record its exit code at once, before anything else can fail."""
    rc = subprocess.call(argv, env=env)
    pathlib.Path(rc_file).write_text("%d\n" % rc)
    return rc


def build(root, rc_file, argv):
    """Run the FFI build ARGV with CARGO_TARGET_DIR in a free warm slot (see the module doc)."""
    base = os.environ.get("CMUX_CI_CACHE_DIR")
    if not base:
        return run_build(argv, rc_file)
    slots = pathlib.Path(base) / "ios-ffi-target"
    slots.mkdir(parents=True, exist_ok=True)
    for n in range(TARGET_SLOTS):
        with open(slots / ("%d.lock" % n), "a") as lock:
            try:
                fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError:
                continue
            slot = slots / str(n)
            slot.mkdir(exist_ok=True)
            # cargo's fingerprints name rustc but not Xcode or the SDKs the C code builds against.
            try:
                tools = toolchain(root)
            except ToolFailed as e:
                print("ios-ffi target: no toolchain (%s), building in the checkout" % e, flush=True)
                return run_build(argv, rc_file)
            stamp = slot / "toolchain.txt"
            try:
                same = stamp.read_text() == tools
            except OSError:
                same = False
            if not same:
                for child in list(slot.iterdir()):
                    if child.is_dir() and not child.is_symlink():
                        shutil.rmtree(child, ignore_errors=True)
                    else:
                        child.unlink()
                stamp.write_text(tools)
            warm = any(c.name != "toolchain.txt" for c in slot.iterdir())
            print("ios-ffi target: slot %d (%s)" % (n, "warm" if warm else "cold"), flush=True)
            started = time.time() - 2  # mtime granularity
            rc = run_build(argv, rc_file, env=dict(os.environ, CARGO_TARGET_DIR=str(slot)))
            try:
                removed, size = trim_target(slot, root, started)
                print("ios-ffi target: slot %d holds %.1f GiB after removing %d superseded artifacts"
                      % (n, size / (1 << 30), removed))
            except Exception as e:  # trimming only bounds the slot; never fail the build for it
                print("ios-ffi target: trim failed: %s: %s" % (type(e).__name__, e))
            return rc
    print("ios-ffi target: every slot busy, building in the checkout", flush=True)
    return run_build(argv, rc_file)


USAGE = """usage: ios_ffi_cache.py key ROOT INPUTS | restore ROOT KEY [INPUTS] | probe INPUTS TIP | store ROOT INPUTS TIP
       | build ROOT RC CMD..."""


def main(argv):
    arity = {"key": 3, "restore": 3, "probe": 3, "store": 4}
    if argv and argv[0] == "build" and len(argv) >= 4:
        return build(pathlib.Path(argv[1]).resolve(), argv[2], argv[3:])
    if argv and argv[0] == "restore" and len(argv) == 4:
        try:
            return restore(pathlib.Path(argv[1]).resolve(), argv[2], argv[3])
        except Exception as e:  # never fatal for the step: exit 5 warns and builds
            print("ios-ffi cache: restore failed: %s: %s" % (type(e).__name__, e), file=sys.stderr)
            return 5
    if not argv or arity.get(argv[0]) != len(argv):
        print(USAGE, file=sys.stderr)
        return 2
    try:
        if argv[0] == "key":
            if cache_root() is None:
                print("ios-ffi cache: off (no CMUX_CI_CACHE_DIR)", file=sys.stderr)
                return 3
            key, data, blob = compute_key(pathlib.Path(argv[1]).resolve())
            pathlib.Path(argv[2]).write_text(
                json.dumps({"key": key, "trees": data["trees"], "manifest": blob}, sort_keys=True) + "\n")
            print(key)
            return 0
        if argv[0] == "restore":
            return restore(pathlib.Path(argv[1]).resolve(), argv[2])
        if argv[0] == "probe":
            return probe(argv[1], argv[2])
        return store(pathlib.Path(argv[1]).resolve(), argv[2], argv[3])
    except NoKey as e:
        print("ios-ffi cache: no key (%s)" % e, file=sys.stderr)
        return 3
    except ToolFailed as e:
        print("ios-ffi cache: no key, a command failed (%s)" % e, file=sys.stderr)
        return 4
    except Exception as e:  # a bug: never a silent miss (an uncaught exception exits 1, a miss)
        print("ios-ffi cache: %s failed: %s: %s" % (argv[0], type(e).__name__, e), file=sys.stderr)
        return 5


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
