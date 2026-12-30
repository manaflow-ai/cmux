#!/usr/bin/env python3
"""Seed SwiftPM's binary-artifact cache with curl before a `swift build|test` (Linux, and owned Macs).

Linux SwiftPM (Swift 6.2 and 6.3) downloads a package's binary targets with FoundationNetworking, which
crashes (signal 4, `try!` in EasyHandle.swift:312, libcurl code 43) when several redirected downloads run at
once: swiftlang/swift-corelibs-foundation#5445. GitHub release URLs always redirect, and
Packages/macOS/CmuxNext pulls 12 of them, so every Linux `swift test` of it died in "Downloading binary
artifact" before compiling anything.

SwiftPM copies an artifact from its shared cache when the cache holds a file named after the URL
(`<cache>/artifacts/<url mangled to a C99 identifier>`, Workspace+BinaryArtifacts.swift) and checks that
copy against the manifest's checksum as it would a download. This script finds every zip binary target the
package graph declares, downloads each once with curl (which follows redirects fine) into a store keyed by
its SHA-256 checksum, checks the checksum, and links the file in at SwiftPM's cache name. SwiftPM then
downloads nothing.

Which artifacts: the package's own manifest and every local path dependency, evaluated with `swift package
dump-package` (manifests build URLs at evaluation time, so a text scan would miss them), plus every remote pin
in the root Package.resolved, whose manifests are read at the pinned revision with a one-commit, blob-less git
fetch if they aren't already in the Xcode checkout given by CMUX_SWIFTPM_PIN_CHECKOUTS. A pin's result is kept
in the store by location and revision (a revision never changes), so a warm run does not touch the network.

Trust: `dump-package` evaluates the snapshot's own manifests, which the command evaluates a moment later in
the same job anyway (contents: read, no secrets), so this adds no reach; the store only ever serves a file
whose SHA-256 matches the manifest that asks for it.

Owned Macs (glaeda runners): every runner slot on a mini runs as one user, so all share one SwiftPM cache
(~/Library/Caches/org.swift.swiftpm). On a cache miss SwiftPM downloads the artifact and copies it in at its
cache name, and a second SwiftPM that missed the same URL at the same moment fails with "failed downloading
'<url>' ... /artifacts/<name> already exists in file system" (cmux#43892's daemon test, six artifacts new to
a fleet mini, 2026-11-15). Seeded first, SwiftPM only reads the cache ("Fetching binary artifact ...
from cache"): each file goes in with an atomic rename, and an exclusive lock on the store (.seed.lock) makes
jobs starting together download each artifact once, the later ones waiting and then linking the store's
copy. The cache stays the host's own and warm; nothing is per runner. The Mac store defaults to MAC_STORE,
on the cache's volume, so a cache entry is a hard link to it.

GitHub 403 (11-26): GitHub answers anonymous github.com downloads and git from the office Macs' shared address
with 403. With GH_TOKEN (or GITHUB_TOKEN) set, a github.com release asset is downloaded through the API with
the token, and the pin manifest fetches send it too (github_fetch_auth.py); without one, nothing changes.

Fails soft: a manifest that does not evaluate, or an artifact that does not download, is reported with a
::warning:: and left for SwiftPM to fetch itself. A checksum that does not match the manifest is never cached.

    swiftpm_prefetch_binary_artifacts.py [--store DIR] (--package-path PATH | --command CMD [--directory DIR])

--store is required on Linux; on macOS it defaults to MAC_STORE.

--command takes the shell command fast checks runs: it seeds only for `swift build|test` (or swift-build,
swift-test), at its --package-path (else --directory), and does nothing for any other command.
"""

from __future__ import annotations

import argparse
import concurrent.futures
import contextlib
import fcntl
import hashlib
import importlib.util
import json
import os
import pwd
import re
import shlex
import shutil
import socket
import stat
import subprocess
import sys
import tempfile
import threading
import time
from pathlib import Path
from urllib.parse import unquote
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))  # this script's siblings, under `python3 -I` too
from ci_process_tree import run_bounded  # noqa: E402

_HAS_FILE_DIGEST = hasattr(hashlib, "file_digest")
_ORIG_RUN_BOUNDED = run_bounded

SWIFTPM_VERBS = ("build", "test")
SWIFTPM_TOOLS = ("swift-build", "swift-test")
COMMAND_PREFIXES = ("env", "exec", "time", "command", "nice")
SWIFTPM_INFO = ("-h", "-help", "--version", "--show-bin-path")
CHECKSUM = re.compile(r"[0-9a-f]{64}")
MANIFEST = re.compile(r"Package(@swift-[0-9.]+)?\.swift")
PIN_CACHE_VERSION = 2
MAC_STORE = Path(pwd.getpwuid(os.getuid()).pw_dir) / "Library/Caches/cmux-swiftpm-artifact-store"
SEED_LOCK = ".seed.lock"
# How long a seed waits for another job's seed on the host before going on without the lock (still safe:
# every write is an atomic rename). Above a cold download of every artifact on a mini (about 2 GB).
SEED_LOCK_WAIT_SECONDS = 900
# How many artifacts a seed downloads at once (each its own checksum-keyed partial file, atomic rename).
SEED_DOWNLOAD_WORKERS = 8
# A slow GitHub response must end and be retried instead of holding a worker for the full transfer timeout.
# Keep these aligned with the nightly network helpers: a healthy release asset can be large, but a transfer
# below 1 KB/s for two minutes is a stalled upstream, not useful progress.
DOWNLOAD_LOW_SPEED_BYTES = "1000"
GIT_HTTP_LOW_SPEED_TIME = "120"
# A GitHub route that crawls is a failed route, not a slow success. On 2026-12-14 (cmux run 49372187640): the
# golden compile pulled the 49 MB CCmuxAppFFI zip through api.github.com above the 1 KB/s stall floor for 1800 s
# and the job timed out, while a fresh connection or another route would have taken under a minute. Each GitHub
# try below this floor (1 MB/s for 30 s) ends, reconnects, then moves on to the next route; the last route keeps
# the stall floor alone, so a link that is slow but working still finishes.
DOWNLOAD_FLOOR_BYTES = os.environ.get("CMUX_SWIFTPM_DOWNLOAD_FLOOR_BYTES") or str(1 << 20)
DOWNLOAD_FLOOR_SECONDS = os.environ.get("CMUX_SWIFTPM_DOWNLOAD_FLOOR_SECONDS") or "30"
# The optional controller release proxy is on the fleet network and GitHub is the immediate fallback.
# Fail over quickly when the proxy cannot connect or stalls instead of burning 30-71 s retrying it.
PROXY_CONNECT_TIMEOUT = os.environ.get("CMUX_SWIFTPM_PROXY_CONNECT_TIMEOUT") or "5"
PROXY_SPEED_TIME = os.environ.get("CMUX_SWIFTPM_PROXY_SPEED_TIME") or "10"
# Every try ends well inside the job that runs it, so a retry and the next route still run. The golden compile's
# job has 1800 s (run 49372187640); the stall-bound last try and the release-proxy try each allowed 1800 s (curl
# --max-time and the process timeout), so one crawl above the 1 KB/s stall floor used up the job and nothing else
# ran. All routes of one artifact share DOWNLOAD_BUDGET_SECONDS (half the job), and no one curl call runs past
# TRY_MAX_SECONDS: its --max-time, --retry-max-time and process timeout (bounded_try). The lint in
# tests/test_nightly_next_network_bounds.py (over_the_job) refuses a try bound at or over its job here.
JOB_TIMEOUT_SECONDS = 1800
DOWNLOAD_BUDGET_SECONDS = int(os.environ.get("CMUX_SWIFTPM_DOWNLOAD_BUDGET_SECONDS") or JOB_TIMEOUT_SECONDS // 2)
TRY_MAX_SECONDS = 300
# A git fetch ends only on no byte at all: while GitHub builds a pack it sends only keepalives, and a 1 KB/s floor
# kills a fetch that is working (hq#29032).
GIT_HTTP_LOW_SPEED_LIMIT = "1"
# Re-touch verified store blobs for LRU eviction at most once per hour so warm
# runs preserve mtime_ns and hit the .stat verification fast path without re-hashing
# hundreds of megabytes of .xcframework.zip archives on every Swift CI step.
_STORE_TOUCH_INTERVAL_S = 3600
_STORE_STAT_SCHEMA = 1


def warn(message: str) -> None:
    print(f"::warning::swiftpm prefetch: {message}", flush=True)


def say(message: str) -> None:
    print(f"swiftpm prefetch: {message}", flush=True)


def report_timing(phase: str, started: float) -> None:
    # Download workers can finish together. Emit each record with one write.
    sys.stdout.write(f"swiftpm prefetch: timing phase={phase} elapsed_seconds={time.monotonic() - started:.3f}\n")
    sys.stdout.flush()


def command_env(command: str) -> dict[str, str]:
    """The NAME=VALUE assignments before the SwiftPM word of `command` (after an optional `env`): a manifest
    that reads one (CMUX_TERMINAL_CLIENT_MODEL_ONLY) is evaluated as the command will evaluate it."""
    try:
        words = shlex.split(command)
    except ValueError:
        return {}
    found = {}
    for word in words:
        if word in COMMAND_PREFIXES:
            continue
        match = re.fullmatch(r"([A-Za-z_][A-Za-z0-9_]*)=(.*)", word)
        if not match:
            break
        found[match.group(1)] = match.group(2)
    return found


def command_cache_path(command: str, directory: str = ".") -> str | None:
    """The --cache-path a `swift build|test` command passes, resolved against `directory`, or None."""
    try:
        words = shlex.split(command)
    except ValueError:
        return None
    if "--" in words:
        words = words[:words.index("--")]
    found = None
    for j, word in enumerate(words):
        if word == "--cache-path" and j + 1 < len(words):
            found = words[j + 1]
        elif word.startswith("--cache-path="):
            found = word.split("=", 1)[1]
    if found is None:
        return None
    found = os.path.expanduser(found)
    return found if os.path.isabs(found) else os.path.abspath(os.path.join(directory or ".", found))


def package_paths(command: str, directory: str = ".") -> list[str]:
    """The package directories `command` builds when it is `swift build|test` (or swift-build|swift-test),
    possibly after env assignments or a wrapper word; [] for anything else, or a command shlex cannot read.
    Only the first command of a `&&`/`;` chain is read."""
    try:
        words = shlex.split(command)
    except ValueError:
        return []
    for stop, word in enumerate(words):
        if word in ("&&", "||", ";", "|"):
            words = words[:stop]
            break
    i = 0
    while i < len(words) and (words[i] in COMMAND_PREFIXES or re.fullmatch(r"[A-Za-z_][A-Za-z0-9_]*=.*", words[i])):
        i += 1
    if i >= len(words):
        return []
    name, rest = os.path.basename(words[i]), words[i + 1:]
    if name == "swift" and rest and rest[0] in SWIFTPM_VERBS:
        rest = rest[1:]
    elif name not in SWIFTPM_TOOLS:
        return []
    options = rest[: rest.index("--")] if "--" in rest else rest
    if any(option in SWIFTPM_INFO or option.startswith("--help") for option in options):
        return []
    package = "."
    for j, option in enumerate(options):
        if option == "--package-path" and j + 1 < len(options):
            package = options[j + 1]
        elif option.startswith("--package-path="):
            package = option.split("=", 1)[1]
    return [os.path.normpath(os.path.join(directory or ".", package))]


def swiftpm_cache_key(url: str) -> str:
    """The file name SwiftPM's shared artifact cache gives `url`: TSCUtility's
    String.spm_mangledToC99ExtendedIdentifier, which keeps A-Z, a-z, 0-9 and `_`, writes `_` for every other
    ASCII character, and writes `_` over a leading digit. Its non-ASCII table is long, and release URLs are
    ASCII (percent-encoded), so a non-ASCII URL is refused rather than guessed."""
    if not url.isascii():
        raise ValueError(f"{url} is not ASCII")
    mangled = "".join(char if char == "_" or char.isalnum() else "_" for char in url)
    return "_" + mangled[1:] if mangled[:1].isdigit() else mangled


def swiftpm_artifact_cache(env=os.environ, cache_path: str | None = None, platform: str = sys.platform) -> Path:
    """SwiftPM's shared binary-artifact cache: <--cache-path>/artifacts when the command passes one, else
    FileManager's caches directory / org.swift.swiftpm / artifacts: the account's ~/Library/Caches on macOS
    (Foundation reads the account's home there, not $HOME), $XDG_CACHE_HOME else ~/.cache on Linux."""
    if cache_path:
        return Path(os.path.expanduser(cache_path)) / "artifacts"
    if platform == "darwin":
        return Path(pwd.getpwuid(os.getuid()).pw_dir) / "Library" / "Caches" / "org.swift.swiftpm" / "artifacts"
    caches = env.get("XDG_CACHE_HOME") or os.path.join(env.get("HOME") or os.path.expanduser("~"), ".cache")
    return Path(caches) / "org.swift.swiftpm" / "artifacts"


def binary_artifacts(dump: dict) -> list[tuple[str, str]]:
    """(url, checksum) of each remote zip binary target in a dump-package JSON."""
    found = []
    for target in dump.get("targets") or []:
        if target.get("type") != "binary":
            continue
        url, checksum = target.get("url"), (target.get("checksum") or "").lower()
        if url and url.lower().endswith(".zip") and CHECKSUM.fullmatch(checksum):
            found.append((url, checksum))
    return found


def _pin_identity(location: str) -> str:
    """SwiftPM package identity derived from a remote repository URL or path (lowercased, sans .git)."""
    tail = location.rstrip("/").rsplit("/", 1)[-1]
    if tail.lower().endswith(".git"):
        tail = tail[:-4]
    return tail.lower()


def _source_control_url_identities(dump: dict) -> dict[str, set[str]]:
    """Map declared remote dependency identity (lowercased) -> set of canonical pin identities from its URL."""
    aliases: dict[str, set[str]] = {}
    for dependency in dump.get("dependencies") or []:
        if not isinstance(dependency, dict):
            continue
        entries = dependency.get("sourceControl")
        if not isinstance(entries, list):
            entries = [dependency] if dependency.get("kind") == "sourceControl" else []
        for entry in entries:
            if not isinstance(entry, dict):
                continue
            ident = entry.get("identity")
            loc = entry.get("location")
            urls: list[str] = []
            if isinstance(loc, dict):
                remote = loc.get("remote")
                if isinstance(remote, list):
                    for item in remote:
                        if isinstance(item, dict) and isinstance(item.get("urlString"), str):
                            urls.append(item["urlString"])
                        elif isinstance(item, str):
                            urls.append(item)
                elif isinstance(loc.get("urlString"), str):
                    urls.append(loc["urlString"])
            elif isinstance(loc, str):
                urls.append(loc)
            if isinstance(ident, str) and ident:
                bucket = aliases.setdefault(ident.lower(), set())
                bucket.add(ident.lower())
                for url in urls:
                    pin_id = _pin_identity(url)
                    if pin_id:
                        bucket.add(pin_id)
    return aliases


def _root_allowed_platforms(root_dump: dict, env: dict[str, str] | None = None) -> frozenset[str] | None:
    """Platforms the root package targets, or None when unconstrained (conservative fallback).

    When CMUX_SWIFTPM_TARGET_LINUX=1, Linux builds only resolve Linux dependencies.
    Otherwise, if the root manifest declares explicit `platforms` entries (e.g.
    `Packages/macOS/CmuxNext` declares only `.macOS(.v14)`), return those lowercased
    platform names so `.when(platforms: [.iOS])` dependencies in shared local packages
    (such as `CmuxSentryTelemetry`'s static `Sentry` iOS product) are not prefetched.
    Missing, empty, or unrecognized `platforms` returns None so nothing is ever dropped.
    """
    if (env or {}).get("CMUX_SWIFTPM_TARGET_LINUX") == "1":
        return frozenset({"linux"})
    platforms = root_dump.get("platforms")
    if not isinstance(platforms, list) or not platforms:
        return None
    names: set[str] = set()
    for entry in platforms:
        if not isinstance(entry, dict):
            return None
        name = entry.get("platformName")
        if not isinstance(name, str) or not name.strip():
            return None
        names.add(name.strip().lower())
    return frozenset(names) if names else None


def _condition_matches_platforms(condition: object, allowed_platforms: frozenset[str] | None) -> bool:
    """Whether a SwiftPM TargetDependencyCondition can be active for `allowed_platforms`.

    Fails open (returns True) on absent, empty, or unrecognized condition shapes so no
    needed binary artifact is ever skipped.
    """
    if allowed_platforms is None or condition is None:
        return True
    if not isinstance(condition, dict):
        return True
    platform_names = condition.get("platformNames")
    if not isinstance(platform_names, list) or not platform_names:
        return True
    cond_set: set[str] = set()
    for pname in platform_names:
        if not isinstance(pname, str) or not pname.strip():
            return True
        cond_set.add(pname.strip().lower())
    return bool(cond_set & allowed_platforms)


def _referenced_remote_products(
    dump: dict,
    *,
    allowed_platforms: frozenset[str] | None = None,
) -> tuple[dict[str, set[str]], set[str], bool, set[str]]:
    """Extract remote product references from a dump-package JSON.

    Returns (by_package, by_name, opaque, platform_filtered_pkgs):
    - by_package: lowercased pin/package identity -> set of referenced product names
    - by_name: unscoped `byName` target dependency names that are not local targets in `dump`
    - opaque: True if any target dependency has an unrecognized shape (caller must fall back to all artifacts)
    - platform_filtered_pkgs: lowercased pin/package identities whose product dependency was explicitly
      excluded because its `.when(platforms:)` condition is disjoint from `allowed_platforms`
    """
    local_targets = {
        t["name"]
        for t in (dump.get("targets") or [])
        if isinstance(t, dict) and isinstance(t.get("name"), str)
    }
    aliases = _source_control_url_identities(dump)
    by_package: dict[str, set[str]] = {}
    by_name: set[str] = set()
    platform_filtered_pkgs: set[str] = set()
    opaque = False
    for target in dump.get("targets") or []:
        if not isinstance(target, dict):
            continue
        for dep in target.get("dependencies") or []:
            if not isinstance(dep, dict):
                opaque = True
                continue
            if "product" in dep:
                prod = dep["product"]
                prod_name = pkg_name = None
                cond = None
                if isinstance(prod, list) and len(prod) >= 2:
                    prod_name, pkg_name = prod[0], prod[1]
                    cond = prod[3] if len(prod) >= 4 else None
                elif isinstance(prod, dict):
                    prod_name, pkg_name = prod.get("name"), prod.get("package")
                    cond = prod.get("condition")
                if isinstance(prod_name, str) and prod_name and isinstance(pkg_name, str) and pkg_name:
                    key = pkg_name.lower()
                    if not _condition_matches_platforms(cond, allowed_platforms):
                        for target_id in aliases.get(key, {key}):
                            platform_filtered_pkgs.add(target_id)
                        continue
                    for target_id in aliases.get(key, {key}):
                        by_package.setdefault(target_id, set()).add(prod_name)
                else:
                    opaque = True
            elif "target" in dep:
                continue
            elif "byName" in dep:
                bn = dep["byName"]
                name = None
                cond = None
                if isinstance(bn, list) and bn:
                    name = bn[0]
                    cond = bn[1] if len(bn) >= 2 else None
                elif isinstance(bn, dict):
                    name = bn.get("name")
                    cond = bn.get("condition")
                if isinstance(name, str) and name:
                    if not _condition_matches_platforms(cond, allowed_platforms):
                        continue
                    if name not in local_targets:
                        by_name.add(name)
                else:
                    opaque = True
            else:
                opaque = True
    return by_package, by_name, opaque, platform_filtered_pkgs


def product_binary_artifacts(dump: dict) -> tuple[dict[str, list[tuple[str, str]]], bool]:
    """Map each product name in `dump` to the remote zip binary targets transitively reachable from it.

    Returns (product_map, opaque). If any target dependency inside `dump` has an unrecognized shape,
    `opaque` is True so callers conservatively fall back to all binary targets of the package.
    """
    targets_by_name: dict[str, dict] = {}
    binary_by_name: dict[str, tuple[str, str]] = {}
    for target in dump.get("targets") or []:
        if not isinstance(target, dict):
            continue
        name = target.get("name")
        if not isinstance(name, str) or not name:
            continue
        targets_by_name[name] = target
        if target.get("type") == "binary":
            url, checksum = target.get("url"), (target.get("checksum") or "").lower()
            if url and url.lower().endswith(".zip") and CHECKSUM.fullmatch(checksum):
                binary_by_name[name] = (url, checksum)

    opaque = False
    product_map: dict[str, list[tuple[str, str]]] = {}
    for product in dump.get("products") or []:
        if not isinstance(product, dict):
            continue
        prod_name = product.get("name")
        if not isinstance(prod_name, str) or not prod_name:
            continue
        seen_targets: set[str] = set()
        queue = [t for t in (product.get("targets") or []) if isinstance(t, str)]
        bins: dict[str, str] = {}
        while queue:
            tname = queue.pop()
            if tname in seen_targets:
                continue
            seen_targets.add(tname)
            if tname in binary_by_name:
                url, checksum = binary_by_name[tname]
                bins[url] = checksum
            target = targets_by_name.get(tname)
            if not target:
                continue
            for dep in target.get("dependencies") or []:
                if not isinstance(dep, dict):
                    opaque = True
                    continue
                if "target" in dep:
                    td = dep["target"]
                    dname = td[0] if isinstance(td, list) and td else (td.get("name") if isinstance(td, dict) else None)
                    if isinstance(dname, str) and dname in targets_by_name:
                        queue.append(dname)
                elif "byName" in dep:
                    bn = dep["byName"]
                    dname = bn[0] if isinstance(bn, list) and bn else (bn.get("name") if isinstance(bn, dict) else None)
                    if isinstance(dname, str) and dname in targets_by_name:
                        queue.append(dname)
                elif "product" in dep:
                    continue
                else:
                    opaque = True
        product_map[prod_name] = sorted(bins.items())
    return product_map, opaque


def local_dependencies(dump: dict, package: Path) -> list[Path]:
    """The path dependencies a dump-package JSON declares, as absolute directories. Swift 6.2's dump-package
    writes `{"fileSystem": [{"identity": ..., "path": ...}]}` (PackageDependency's enum coding; run
    41076235054 seeded WebRTC and GhosttyNextKit, which only local packages declare); a flat
    `{"kind": "fileSystem", "location"|"path": ...}` is read too, should a later SwiftPM write that."""
    found = []
    for dependency in dump.get("dependencies") or []:
        if not isinstance(dependency, dict):
            continue
        entries = dependency.get("fileSystem")
        if not isinstance(entries, list):
            entries = [dependency] if dependency.get("kind") == "fileSystem" else []
        for entry in entries:
            path = (entry.get("path") or entry.get("location")) if isinstance(entry, dict) else None
            if isinstance(path, str) and path:
                found.append((package / path).resolve())
    return found


def remote_pins(package: Path) -> list[tuple[str, str]]:
    """(location, revision) of each remote source-control pin in the package's Package.resolved."""
    resolved = package / "Package.resolved"
    if not resolved.is_file():
        return []
    data = json.loads(resolved.read_text())
    pins = data.get("pins") or (data.get("object") or {}).get("pins") or []
    found = []
    for pin in pins:
        location = pin.get("location") or pin.get("repositoryURL")
        revision = (pin.get("state") or {}).get("revision")
        if location and revision and pin.get("kind", "remoteSourceControl") == "remoteSourceControl":
            found.append((location, revision))
    return found


# Non-manifest metadata files in package roots that Package.swift does not read (e.g. ci-target-graph.json
# is generated for CI routing). Skipping them unless a manifest mentions the filename prevents target-graph
# edits from busting memo_graph_artifacts and memo_dump_package on CmuxNext (10-26 s per miss).
NON_MANIFEST_METADATA_FILES = frozenset({"ci-target-graph.json", ".DS_Store"})

# Volatile per-job CI variables that vary every run and bust SwiftPM's ~/Library/Caches/org.swift.swiftpm/
# manifests/manifest.db (which keys on the whole process environment). Stripped during dump-package unless
# explicitly passed in `env` or referenced by a manifest in `path`.
_VOLATILE_DUMP_ENV_PREFIXES = (
    "GITHUB_",
    "ACTIONS_",
    "RUNNER_",
    "BLACKSMITH_",
    "CMUX_CI_STEP_",
    "CI_STEP_",
    "CI_RUN_",
    "CI_INFRA_",
)
_VOLATILE_DUMP_ENV_EXACT = frozenset({"CI_TOOLS", "SHLVL", "OLDPWD"})


def _manifest_referenced_env(package: Path) -> set[str] | None:
    """Literal env names read by Package*.swift in `package`, or None if any manifest uses a dynamic env lookup."""
    names: set[str] = set()
    try:
        entries = list(os.scandir(package))
    except OSError:
        return None
    for entry in entries:
        if not MANIFEST.fullmatch(entry.name) or not entry.is_file(follow_symlinks=True):
            continue
        try:
            body = Path(entry.path).read_text(encoding="utf-8", errors="replace")
        except OSError:
            return None
        literal = [a or b for a, b in ENV_READ.findall(body)]
        if len(literal) != len(ENV_ANY.findall(body)):
            return None
        names.update(literal)
    return names


def _dump_package_env(path: Path, env: dict[str, str] | None = None) -> dict[str, str]:
    merged = {**os.environ, **(env or {})}
    explicit = set(env or ())
    referenced = _manifest_referenced_env(path)
    if referenced is None:
        return merged
    keep = explicit | referenced
    return {
        k: v for k, v in merged.items()
        if k in keep or (k not in _VOLATILE_DUMP_ENV_EXACT and not k.startswith(_VOLATILE_DUMP_ENV_PREFIXES))
    }


def dump_package(path: Path, swift: str = "swift", env: dict[str, str] | None = None) -> dict:
    done = run_bounded([swift, "package", "dump-package", "--package-path", str(path)],
                          capture_output=True, text=True, timeout=600, env=_dump_package_env(path, env))
    if done.returncode != 0:
        raise RuntimeError(f"dump-package {path} exited {done.returncode}: {done.stderr.strip()[-400:]}")
    return json.loads(done.stdout)


def pin_manifest_blobs(git: list[str], ref: str, env: dict[str, str], *, local_timeout: int = 0) -> dict[str, bytes]:
    names = run_bounded(git + ["ls-tree", "--name-only", ref], check=True, env=env, timeout=local_timeout or 120,
                           capture_output=True, text=True).stdout.split()
    manifests = [name for name in names if MANIFEST.fullmatch(name)]
    if "Package.swift" not in manifests:
        raise ValueError(f"{ref} has no Package.swift")
    if len(manifests) > 1 and run_bounded is _ORIG_RUN_BOUNDED:
        specs = [f"{ref}:{name}" for name in manifests]
        payload = ("\n".join(specs) + "\n").encode("utf-8")
        res = run_bounded(
            git + ["cat-file", "--batch"],
            input=payload,
            check=True,
            env=env,
            timeout=local_timeout or 300,
            capture_output=True,
        )
        raw = res.stdout
        out: dict[str, bytes] = {}
        pos = 0
        for name in manifests:
            nl = raw.find(b"\n", pos)
            if nl < 0:
                raise ValueError(f"truncated git cat-file --batch output for {ref}:{name}")
            header = raw[pos:nl].split()
            pos = nl + 1
            if len(header) != 3 or header[1] != b"blob":
                raise ValueError(f"unexpected git cat-file --batch header for {ref}:{name}: {header!r}")
            size = int(header[2])
            out[name] = raw[pos:pos + size]
            pos += size + 1
        return out
    return {name: run_bounded(git + ["show", f"{ref}:{name}"], check=True, env=env, timeout=local_timeout or 300,
                                 capture_output=True).stdout for name in manifests}


def checkout_pin_manifest_blobs(location: str, revision: str) -> dict[str, bytes] | None:
    checkouts = os.environ.get("CMUX_SWIFTPM_PIN_CHECKOUTS")
    name = location.rstrip("/").rsplit("/", 1)[-1].removesuffix(".git")
    if not checkouts or name in ("", ".", "..") or not re.fullmatch(r"[0-9a-f]{40}|[0-9a-f]{64}", revision):
        return None
    checkout = Path(checkouts) / name
    if not (checkout / ".git").exists():
        return None
    # Read immutable objects, even when the checkout is dirty or at a different commit. A partial
    # checkout with a missing object takes the same authenticated fetch as a missing checkout.
    env = dict(os.environ, GIT_NO_LAZY_FETCH="1", GIT_NO_REPLACE_OBJECTS="1", GIT_TERMINAL_PROMPT="0")
    try:
        return pin_manifest_blobs(["git", "-C", str(checkout)], revision, env, local_timeout=5)
    except (OSError, ValueError, subprocess.SubprocessError):
        return None


def pin_manifests(location: str, revision: str, into: Path) -> None:
    """Write the exact pin's root Package*.swift files into `into`."""
    blobs = checkout_pin_manifest_blobs(location, revision)
    if blobs is None:
        git = ["git", "-C", str(into)]
        env = dict(os.environ, GIT_TERMINAL_PROMPT="0",
                   GIT_HTTP_LOW_SPEED_LIMIT=os.environ.get("GIT_HTTP_LOW_SPEED_LIMIT", GIT_HTTP_LOW_SPEED_LIMIT),
                   GIT_HTTP_LOW_SPEED_TIME=os.environ.get("GIT_HTTP_LOW_SPEED_TIME", GIT_HTTP_LOW_SPEED_TIME))
        run_bounded(git + ["init", "-q"], check=True, env=env, timeout=60)
        run_bounded(git + ["fetch", "-q", "--depth=1", "--filter=blob:none", "--no-tags", location, revision],
                       check=True, env=env, timeout=600, capture_output=True)
        blobs = pin_manifest_blobs(git, "FETCH_HEAD", env)
    for name, body in blobs.items():
        (into / name).write_bytes(body)


def pin_metadata(location: str, revision: str, store: Path, swift: str = "swift") -> dict:
    """The pin's binary artifacts and product->binary map, cached in the store by location@revision."""
    record = store / "pins" / f"{hashlib.sha256(f'{PIN_CACHE_VERSION} {location} {revision}'.encode()).hexdigest()}.json"
    if record.is_file():
        try:
            kept = json.loads(record.read_text())
            if isinstance(kept.get("artifacts"), list) and isinstance(kept.get("product_artifacts"), dict):
                return kept
        except (OSError, ValueError, KeyError, TypeError):
            pass
    with tempfile.TemporaryDirectory(prefix="swiftpm-pin-") as scratch:
        pin_manifests(location, revision, Path(scratch))
        dump = dump_package(Path(scratch), swift)
        found = binary_artifacts(dump)
        prod_map, prod_opaque = product_binary_artifacts(dump)
        ref_by_pkg, ref_by_name, ref_opaque, _ = _referenced_remote_products(dump)
    meta = {
        "location": location,
        "revision": revision,
        "artifacts": found,
        "product_artifacts": prod_map,
        "referenced_products": {pkg: sorted(prods) for pkg, prods in ref_by_pkg.items()},
        "referenced_by_name": sorted(ref_by_name),
        "opaque": bool(prod_opaque or ref_opaque),
    }
    record.parent.mkdir(parents=True, exist_ok=True)
    tmp = record.with_suffix(f".{os.getpid()}.{threading.get_ident()}.tmp")
    tmp.write_text(json.dumps(meta))
    tmp.replace(record)
    return meta


def pin_artifacts(location: str, revision: str, store: Path, swift: str = "swift") -> list[tuple[str, str]]:
    """The pin's binary artifacts, from the store when an earlier run evaluated this location@revision."""
    return [tuple(item) for item in pin_metadata(location, revision, store, swift)["artifacts"]]


_DEFAULT_PIN_ARTIFACTS = pin_artifacts


def _select_pin_artifacts(location: str, meta: dict, referenced_by_pkg: dict[str, set[str]],
                          referenced_by_name: set[str], fallback_all: bool,
                          platform_filtered_pkgs: set[str] | None = None) -> list[tuple[str, str]]:
    """Return only the pin's binary artifacts reachable from products referenced by the package graph.

    Falls back conservatively to all binary artifacts of the pin whenever product references are
    absent, ambiguous, or missing from the pin's product map, guaranteeing zero false negatives.
    When every reference to `location` was explicitly filtered out by a disjoint `.when(platforms:)`
    condition (and `fallback_all` is False), returns [] rather than fetching other platforms' archives.
    """
    all_artifacts = [tuple(item) for item in meta.get("artifacts") or []]
    if fallback_all or not all_artifacts or meta.get("opaque"):
        return all_artifacts
    prod_map = meta.get("product_artifacts")
    if not isinstance(prod_map, dict) or not prod_map:
        return all_artifacts
    ident = _pin_identity(location)
    requested = set(referenced_by_pkg.get(ident, ()))
    for name in referenced_by_name:
        if name in prod_map:
            requested.add(name)
    if not requested:
        if platform_filtered_pkgs and ident in platform_filtered_pkgs:
            return []
        return all_artifacts
    selected: dict[str, str] = {}
    for prod_name in requested:
        if prod_name not in prod_map:
            return all_artifacts
        for url, checksum in prod_map[prod_name]:
            selected[url] = checksum
    return sorted(selected.items())


def graph_artifacts(root: Path, store: Path, swift: str = "swift", env: dict[str, str] | None = None,
                    jobs: int = 8, visited: list[Path] | None = None,
                    problems: list[str] | None = None, identity: str | None = None) -> list[tuple[str, str]]:
    """Every remote zip binary target of root's package graph: its local packages and its pins. Pins are
    evaluated without `env`: a dependency's manifest at a fixed revision does not read cmux's variables.
    `visited` gets every local package evaluated, `problems` every package or pin skipped. With the toolchain's
    `identity`, each local package's dump is kept in the store by its own inputs (memo_dump_package).

    For remote pins that publish multiple binary-target variants (e.g. sentry-cocoa), only binary targets
    reachable from products actually referenced by the resolved package graph (and matching the root
    package's declared platforms when present) are returned; any unknown dependency shape or unmapped
    product falls back to all binary targets of the pin."""
    found: dict[str, str] = {}
    seen: set[Path] = set()
    problems = problems if problems is not None else []
    root_resolved = root.resolve()
    frontier = [root_resolved]
    merged_env = {**os.environ, **(env or {})}
    allowed_platforms: frozenset[str] | None = None
    referenced_by_pkg: dict[str, set[str]] = {}
    referenced_by_name: set[str] = set()
    platform_filtered_pkgs: set[str] = set()
    any_opaque = False
    try:
        resolved = remote_pins(root)
    except (OSError, ValueError, AttributeError) as error:
        warn(f"skipped {root}/Package.resolved: {error}")
        resolved = []
    use_pin_meta = pin_artifacts is _DEFAULT_PIN_ARTIFACTS
    with concurrent.futures.ThreadPoolExecutor(max_workers=jobs) as pool:
        if use_pin_meta:
            pins = {pool.submit(pin_metadata, location, revision, store, swift): location
                    for location, revision in resolved}
        else:
            pins = {pool.submit(pin_artifacts, location, revision, store, swift): location
                    for location, revision in resolved}
        while frontier:
            batch = [path for path in dict.fromkeys(frontier) if path not in seen]
            seen.update(batch)
            frontier = []
            for path, future in [(path, pool.submit(memo_dump_package, path, store, swift, env, identity))
                                 for path in batch]:
                try:
                    dump = future.result()
                except Exception as error:  # noqa: BLE001 - reported, and SwiftPM fetches what is missed
                    warn(f"skipped {path}: {error}")
                    problems.append(str(path))
                    continue
                if path == root_resolved:
                    allowed_platforms = _root_allowed_platforms(dump, merged_env)
                found.update(binary_artifacts(dump))
                ref_pkg, ref_name, opaque, filtered_pkgs = _referenced_remote_products(
                    dump, allowed_platforms=allowed_platforms
                )
                for pkg, prods in ref_pkg.items():
                    referenced_by_pkg.setdefault(pkg, set()).update(prods)
                referenced_by_name.update(ref_name)
                platform_filtered_pkgs.update(filtered_pkgs)
                if opaque:
                    any_opaque = True
                frontier.extend(local_dependencies(dump, path))
        pin_results: list[tuple[str, dict]] = []
        for future, location in pins.items():
            try:
                result = future.result()
            except Exception as error:  # noqa: BLE001
                warn(f"skipped pin {location}: {error}")
                problems.append(location)
                continue
            if use_pin_meta:
                pin_results.append((location, result))
                for pkg, prods in (result.get("referenced_products") or {}).items():
                    referenced_by_pkg.setdefault(pkg, set()).update(prods)
                referenced_by_name.update(result.get("referenced_by_name") or ())
                if result.get("opaque"):
                    any_opaque = True
            else:
                found.update(result)
        fallback_all = bool(any_opaque or problems)
        for location, meta in pin_results:
            found.update(_select_pin_artifacts(
                location, meta, referenced_by_pkg, referenced_by_name, fallback_all,
                platform_filtered_pkgs=platform_filtered_pkgs,
            ))
    if visited is not None:
        visited.extend(sorted(seen))
    return sorted(found.items())


# The graph walk above runs `swift package dump-package` on every local package and reads each pin's manifests on
# every seed (the NIGHTLY Release build step seeds before each build), for an answer that changes only when a
# manifest or a pin file does.
# memo_graph_artifacts keeps the answer in the store, keyed by everything the walk reads: the bytes of every file at
# the top of each visited package (its manifests, Package.resolved, and the pins they decode, such as CmuxNext's
# app-ffi-pin.json, which names the CCmuxAppFFI zip), the variables the manifests read, and the toolchain.
# tests/test_ci_swiftpm_prefetch_shared_cache.py holds every manifest in the repository to reading only such files.
GRAPH_CACHE_VERSION = "4"
ENV_READ = re.compile(r'environment\[\s*"([A-Za-z_][A-Za-z0-9_]*)"\s*\]|getenv\(\s*"([A-Za-z_][A-Za-z0-9_]*)"\s*\)')
ENV_ANY = re.compile(r"environment\s*\[|getenv\s*\(")


def graph_digest(packages: list[Path], env: dict[str, str], *, base: Path | None = None) -> str | None:
    """The digest of what the walk read from `packages`, or None when a manifest reads a variable by a name this
    cannot see (then the walk runs every time). When `base` is given, each package is labeled by its path relative
    to `base` so identical checkouts in different job directories or warm slots share the same digest."""
    digest = hashlib.sha256(GRAPH_CACHE_VERSION.encode())
    names: set[str] = set()
    base_str = str(base.resolve()) if base is not None else None
    for package in packages:
        label = os.path.relpath(str(package.resolve()), base_str) if base_str is not None else str(package)
        digest.update(f"\0package {label}".encode())
        files: list[tuple[str, str]] = []
        with os.scandir(package) as it:
            for entry in it:
                if entry.is_file(follow_symlinks=True):
                    files.append((entry.name, entry.path))
        files.sort(key=lambda item: item[0])
        manifest_bodies: dict[str, bytes] = {}
        manifest_text_parts: list[str] = []
        for fname, fpath in files:
            if MANIFEST.fullmatch(fname):
                with open(fpath, "rb") as fh:
                    body = fh.read()
                manifest_bodies[fname] = body
                manifest_text_parts.append(body.decode("utf-8", "replace"))
        manifest_text = "\n".join(manifest_text_parts)
        for fname, fpath in files:
            if fname not in manifest_bodies and (
                fname in NON_MANIFEST_METADATA_FILES or fname.lower().endswith(".md")
            ):
                if fname not in manifest_text:
                    continue
            body = manifest_bodies.get(fname)
            if body is None:
                with open(fpath, "rb") as fh:
                    body = fh.read()
            digest.update(f"\0{fname} {len(body)}\0".encode())
            digest.update(body)
            if fname in manifest_bodies:
                text = body.decode("utf-8", "replace")
                literal = [a or b for a, b in ENV_READ.findall(text)]
                if len(literal) != len(ENV_ANY.findall(text)):
                    return None
                names.update(literal)
    if env.get("CMUX_SWIFTPM_TARGET_LINUX") == "1":
        names.add("CMUX_SWIFTPM_TARGET_LINUX")
    for name in sorted(names):
        digest.update(f"\0env {name}={env.get(name)!r}".encode())
    return digest.hexdigest()


def _relativize_dump_paths(dump: dict, package: Path) -> dict:
    """Normalize absolute fileSystem dependency paths in a dump-package JSON relative to `package` so cached dumps
    are reusable across ephemeral job directories and warm slots."""
    deps = dump.get("dependencies")
    if not isinstance(deps, list):
        return dump
    pkg_str = str(package.resolve())
    changed = False
    new_deps = []
    for dep in deps:
        if not isinstance(dep, dict):
            new_deps.append(dep)
            continue
        entries = dep.get("fileSystem")
        if isinstance(entries, list):
            new_entries = []
            entries_changed = False
            for entry in entries:
                if isinstance(entry, dict):
                    updated = dict(entry)
                    entry_changed = False
                    for key in ("path", "location"):
                        val = updated.get(key)
                        if isinstance(val, str) and os.path.isabs(val):
                            updated[key] = os.path.relpath(val, pkg_str)
                            entry_changed = True
                    if entry_changed:
                        entries_changed = True
                        new_entries.append(updated)
                    else:
                        new_entries.append(entry)
                else:
                    new_entries.append(entry)
            if entries_changed:
                changed = True
                new_dep = dict(dep)
                new_dep["fileSystem"] = new_entries
                new_deps.append(new_dep)
            else:
                new_deps.append(dep)
        elif dep.get("kind") == "fileSystem":
            updated = dict(dep)
            dep_changed = False
            for key in ("path", "location"):
                val = updated.get(key)
                if isinstance(val, str) and os.path.isabs(val):
                    updated[key] = os.path.relpath(val, pkg_str)
                    dep_changed = True
            if dep_changed:
                changed = True
                new_deps.append(updated)
            else:
                new_deps.append(dep)
        else:
            new_deps.append(dep)
    if not changed:
        return dump
    out = dict(dump)
    out["dependencies"] = new_deps
    return out


# A miss of the whole-graph memo re-ran `swift package dump-package` on every local package, 43 s on the NIGHTLY
# publisher (run 48701561068) when one pin file of one package changed. Each package's dump is kept too, keyed by
# what that dump reads (path-relative graph_digest of the one package), so a miss re-evaluates only the packages
# that changed, even across ephemeral job directories and warm slots.
DUMP_CACHE_VERSION = "2"


def memo_dump_package(path: Path, store: Path, swift: str = "swift", env: dict[str, str] | None = None,
                      identity: str | None = None) -> dict:
    """dump_package, answered from the store when none of the package's top-level files, the variables its
    manifests read, or the toolchain changed since a dump of it."""
    if identity is None:
        return dump_package(path, swift, env)
    resolved_path = path.resolve()
    try:
        digest = graph_digest([resolved_path], {**os.environ, **(env or {})}, base=resolved_path)
    except OSError:
        digest = None
    if digest is None:
        return dump_package(path, swift, env)
    key = hashlib.sha256(f"{DUMP_CACHE_VERSION}\0{identity}\0{digest}".encode()).hexdigest()
    record = store / "dumps" / f"{key}.json"
    try:
        return json.loads(record.read_text())
    except (OSError, ValueError):
        pass
    dump = _relativize_dump_paths(dump_package(path, swift, env), resolved_path)
    try:
        record.parent.mkdir(parents=True, exist_ok=True)
        tmp = record.with_suffix(f".{os.getpid()}.{threading.get_ident()}.tmp")
        tmp.write_text(json.dumps(dump))
        tmp.replace(record)
    except OSError as error:
        warn(f"could not keep the dump of {path}: {error}")
    return dump


def toolchain_identity(swift: str) -> str:
    found = shutil.which(swift)
    version = run_bounded([swift, "--version"], capture_output=True, text=True, timeout=120).stdout
    return f"{os.path.realpath(found) if found else swift} {os.environ.get('DEVELOPER_DIR', '')} {version.strip()}"


def memo_graph_artifacts(root: Path, store: Path, swift: str = "swift", env: dict[str, str] | None = None,
                         collect=graph_artifacts) -> list[tuple[str, str]]:
    """graph_artifacts, answered from the store when no input of the last walk of `root` changed.
    Keyed by `root`'s own content digest and relative visited package paths so identical checkouts across
    ephemeral job directories and warm slots reuse the cached walk without re-running `dump-package`."""
    merged = {**os.environ, **(env or {})}
    try:
        identity = toolchain_identity(swift)
    except (OSError, subprocess.SubprocessError):
        return collect(root, store, swift, env)
    root_resolved = root.resolve()
    try:
        root_digest = graph_digest([root_resolved], merged, base=root_resolved)
    except OSError:
        root_digest = None
    if root_digest is not None:
        graph_key = hashlib.sha256(f"{GRAPH_CACHE_VERSION}\0{root_digest}\0{identity}".encode()).hexdigest()
        record = store / "graphs" / f"{graph_key}.json"
    else:
        record = None
    if record is not None:
        try:
            kept = json.loads(record.read_text())
            rel_packages = kept["rel_packages"]
            packages = [(root_resolved / rel).resolve() for rel in rel_packages]
            if packages and graph_digest(packages, merged, base=root_resolved) == kept["digest"]:
                say(f"package graph of {root} unchanged since its last walk: {len(kept['artifacts'])} binary artifacts")
                return [tuple(item) for item in kept["artifacts"]]
        except (OSError, ValueError, KeyError, TypeError):
            pass
    visited: list[Path] = []
    problems: list[str] = []
    if collect is graph_artifacts:
        found = collect(root, store, swift, env, visited=visited, problems=problems, identity=identity)
    else:
        found = collect(root, store, swift, env, visited=visited, problems=problems)
    if record is not None:
        try:
            resolved_visited = [path.resolve() for path in visited]
            digest = graph_digest(resolved_visited, merged, base=root_resolved) if resolved_visited and not problems else None
            if digest:
                rel_packages = [os.path.relpath(str(path), str(root_resolved)) for path in resolved_visited]
                record.parent.mkdir(parents=True, exist_ok=True)
                tmp = record.with_suffix(f".{os.getpid()}.tmp")
                tmp.write_text(json.dumps({"rel_packages": rel_packages, "digest": digest, "artifacts": found}))
                tmp.replace(record)
        except OSError as error:
            warn(f"could not keep the package graph of {root}: {error}")
    return found


def sha256(path: Path) -> str:
    if _HAS_FILE_DIGEST:
        with path.open("rb") as handle:
            return hashlib.file_digest(handle, "sha256").hexdigest()
    digest = hashlib.sha256()
    buf = bytearray(256 << 10)
    view = memoryview(buf)
    with path.open("rb") as handle:
        while True:
            n = handle.readinto(buf)
            if not n:
                break
            digest.update(view[:n])
    return digest.hexdigest()


GITHUB_RELEASE_URL = re.compile(r"^https://github\.com/([^/]+/[^/]+)/releases/download/([^/]+/[^/]+)$")


def fleet_release_proxy(environ=os.environ) -> str:
    """The release route of the controller this host names privately (environment, worker env, fleet client,
    registry), or "": never the public listener, so a host outside the fleet goes straight to GitHub."""
    with contextlib.suppress(Exception):
        import fleet_config
        controller = (fleet_config.from_env(environ) or fleet_config.from_worker_env()
                      or fleet_config.from_client(environ) or fleet_config.from_registry(environ)).rstrip("/")
        if controller:
            return f"{controller}/v1/github-release"
    return ""


def release_proxy_url(url: str, environ=os.environ) -> str | None:
    """The fleet controller's copy of a GitHub release asset, or None.

    While GitHub refuses a fleet Mac's address (403 to every anonymous request from the office, 2026-11-26),
    its worker sets CMUX_CI_GITHUB_RELEASE_PROXY to the controller's release route, which downloads
    https://github.com/OWNER/NAME/releases/download/TAG/FILE once with its own read token and caches it
    (cmuxterm-hq build-fleet/cmd/controller/github_release_proxy.go). The checksum is still checked here.
    A step that leaves the variable unset (the nightly's Release build) reads the same route from the fleet
    controller its host already names (fleet_config.py), so a new CCmuxAppFFI zip comes from that cache before
    GitHub: a slow GitHub download held the nightly's compile for minutes. GitHub stays the fallback.
    """
    named = environ.get("CMUX_CI_GITHUB_RELEASE_PROXY")  # set but empty, or "off": no proxy
    proxy = fleet_release_proxy(environ) if named is None else named.strip().rstrip("/")
    proxy = "" if proxy == "off" else proxy
    match = GITHUB_RELEASE_URL.match(url)
    if not proxy or not match:
        return None
    return f"{proxy}/{match.group(1)}/{match.group(2)}"


CURL_ARGS = ["curl", "--fail", "--location", "--silent", "--show-error", "--retry", "4",
             "--retry-all-errors", "--connect-timeout", "30", "--max-time", str(TRY_MAX_SECONDS),
             "--speed-limit", DOWNLOAD_LOW_SPEED_BYTES, "--speed-time", GIT_HTTP_LOW_SPEED_TIME]
FLOOR_CURL_ARGS = ["curl", "--fail", "--location", "--silent", "--show-error", "--retry", "2",
                   "--retry-all-errors", "--connect-timeout", "15", "--max-time", str(TRY_MAX_SECONDS),
                   "--speed-limit", DOWNLOAD_FLOOR_BYTES, "--speed-time", DOWNLOAD_FLOOR_SECONDS]
PROXY_CURL_ARGS = ["curl", "--fail", "--location", "--silent", "--show-error", "--retry", "0",
                   "--connect-timeout", PROXY_CONNECT_TIMEOUT, "--max-time", str(TRY_MAX_SECONDS),
                   "--speed-limit", DOWNLOAD_FLOOR_BYTES, "--speed-time", PROXY_SPEED_TIME]


def bounded_try(args: list[str], deadline: float) -> tuple[list[str], float]:
    """`args` bounded for one try, and its process timeout: the lesser of TRY_MAX_SECONDS and what is left of the
    artifact's budget, as curl's --max-time (each attempt) and --retry-max-time (no retry starts past it), with the
    process killed at it. TimeoutExpired, without running anything, when the budget is spent."""
    left = deadline - time.monotonic()
    if left < 1:
        raise subprocess.TimeoutExpired(args, 0)
    bound = int(min(TRY_MAX_SECONDS, left))
    out = list(args)
    at = out.index("--max-time")
    out[at + 1:at + 2] = [str(bound), "--retry-max-time", str(bound)]
    return out, min(bound + 5, left)


def floor_try(run, source: str, destination: Path, config: str | None = None, proxy: str | None = None,
              deadline: float | None = None) -> bool:
    """One route under the throughput floor: True when it downloaded, False on any failure, crawl or timeout."""
    args = FLOOR_CURL_ARGS + (["--proxy", proxy] if proxy else []) + (["--config", "-"] if config else []) \
        + ["--output", str(destination), source]
    try:
        args, timeout = bounded_try(args, time.monotonic() + DOWNLOAD_BUDGET_SECONDS if deadline is None else deadline)
        done = run(args, **({"input": config, "text": True} if config else {}), timeout=timeout)
    except (subprocess.CalledProcessError, subprocess.TimeoutExpired, OSError):
        return False
    return done.returncode == 0


def egress_fronts(environ, connect=None) -> list[str]:
    """The host's egress front (tools/vm_egress.py in cmux-infra: a CONNECT proxy that carries GitHub over the
    fleet's kept pipes when the direct path stalls), when it accepts a connection now. The choice is measured,
    not listed: a direct route that crawls falls to the front; no address is named here.
    CMUX_CI_EGRESS_FRONT names another front, or "off" for none."""
    front = (environ.get("CMUX_CI_EGRESS_FRONT") or "http://127.0.0.1:18430").strip()
    match = re.match(r"https?://([^/:]+):(\d+)/?$", front)
    if front == "off" or not match:
        return []
    try:
        (connect or socket.create_connection)((match.group(1), int(match.group(2))), timeout=2).close()
    except OSError:
        return []
    return [front]


GITHUB_RELEASE = re.compile(r"https://github\.com/([^/]+)/([^/]+)/releases/download/([^/]+)/([^/?#]+)$")


def _github_release_assets_map(owner: str, repo: str, tag: str, token: str, run=subprocess.run,
                               release_cache: dict | None = None,
                               release_lock: threading.Lock | None = None) -> dict[str, str] | None:
    cache_key = None
    if release_cache is not None:
        token_fp = hashlib.sha256(token.encode("utf-8")).hexdigest()[:16]
        cache_key = (owner, repo, tag, token_fp)
        if release_lock is not None:
            with release_lock:
                if cache_key in release_cache:
                    return release_cache[cache_key]
        elif cache_key in release_cache:
            return release_cache[cache_key]
    api = f"https://api.github.com/repos/{owner}/{repo}/releases/tags/{tag}"
    # The token goes to curl on stdin (a config file), never argv.
    done = run(["curl", "--fail", "--silent", "--show-error", "--connect-timeout", "30", "--max-time", "120",
                "--config", "-", api],
               input=f'header = "Authorization: Bearer {token}"\nheader = "Accept: application/vnd.github+json"\n',
               capture_output=True, text=True, timeout=180)
    if done.returncode != 0:
        return None
    mapping: dict[str, str] = {}
    for asset in json.loads(done.stdout).get("assets") or []:
        aname = asset.get("name")
        aurl = asset.get("url")
        if isinstance(aname, str) and aname and isinstance(aurl, str) and aurl:
            mapping[aname] = aurl
    if release_cache is not None and cache_key is not None:
        if release_lock is not None:
            with release_lock:
                release_cache[cache_key] = mapping
        else:
            release_cache[cache_key] = mapping
    return mapping


def github_release_asset_url(url: str, token: str, run=subprocess.run, *,
                             release_cache: dict | None = None,
                             release_lock: threading.Lock | None = None) -> str | None:
    """The API URL of a github.com release asset, read with the job's token. GitHub answers anonymous
    github.com downloads from the office Macs' shared address with 403 (11-26); api.github.com with a token
    is counted against the token. None when `url` is not a release download or the API does not list it."""
    match = GITHUB_RELEASE.match(url)
    if not match or not token:
        return None
    owner, repo, tag, name = match.groups()
    mapping = _github_release_assets_map(owner, repo, tag, token, run,
                                         release_cache=release_cache, release_lock=release_lock)
    if mapping is None:
        return None
    return mapping.get(unquote(name))


def github_download(url: str, destination: Path, environ=os.environ, run=subprocess.run,
                    deadline: float | None = None, *,
                    release_cache: dict | None = None,
                    release_lock: threading.Lock | None = None) -> None:
    """Download `url`. A github.com release asset is fetched through the API with the job's token
    (GH_TOKEN or GITHUB_TOKEN) first; curl drops the Authorization header on the redirect to GitHub's asset
    host. Anything else, or an authenticated try that fails, is the anonymous download it always was. Every
    try ends by `deadline` (the artifact's DOWNLOAD_BUDGET_SECONDS from now when None)."""
    if deadline is None:
        deadline = time.monotonic() + DOWNLOAD_BUDGET_SECONDS
    token = (environ.get("GH_TOKEN") or environ.get("GITHUB_TOKEN") or "").strip()
    try:
        asset = github_release_asset_url(url, token, run, release_cache=release_cache, release_lock=release_lock)
    except (OSError, ValueError, subprocess.SubprocessError) as error:
        warn(f"could not look up {url} through the API: {error}")
        asset = None
    auth = f'header = "Authorization: Bearer {token}"\nheader = "Accept: application/octet-stream"\n'
    for proxy in [None] + egress_fronts(environ):
        via = f" through {proxy}" if proxy else ""
        if asset:
            if floor_try(run, asset, destination, auth, proxy, deadline):
                return
            warn(f"authenticated download of {url}{via} failed or ran under {DOWNLOAD_FLOOR_BYTES} B/s for "
                 f"{DOWNLOAD_FLOOR_SECONDS} s; trying it anonymously")
        if floor_try(run, url, destination, None, proxy, deadline):
            return
        warn(f"anonymous download of {url}{via} failed or ran under the floor")
    warn(f"every route to {url} failed or crawled; last try with the stall bound alone")
    if asset:
        try:
            args, timeout = bounded_try(CURL_ARGS + ["--config", "-", "--output", str(destination), asset], deadline)
            if run(args, input=auth, text=True, timeout=timeout).returncode == 0:
                return
        except (subprocess.TimeoutExpired, OSError) as error:
            warn(f"authenticated last try of {url} ended: {error}")
    args, timeout = bounded_try(CURL_ARGS + ["--output", str(destination), url], deadline)
    run(args, check=True, timeout=timeout)


def _proxy_origin(proxied_url: str) -> str:
    match = re.match(r"^(https?://[^/]+)", proxied_url)
    return match.group(1) if match else proxied_url


def curl_download(url: str, destination: Path, environ=os.environ, run=subprocess.run,
                  fetch=github_download, *,
                  failed_proxies: set[str] | None = None,
                  proxy_lock: threading.Lock | None = None,
                  release_cache: dict | None = None,
                  release_lock: threading.Lock | None = None) -> None:
    """Download `url`, through the controller's release proxy first when the worker names one; then GitHub
    (the job's token through the API when it has one, else anonymously)."""
    started = time.monotonic()
    deadline = started + DOWNLOAD_BUDGET_SECONDS
    try:
        proxied = release_proxy_url(url, environ)
        if proxied:
            origin = _proxy_origin(proxied)
            skip_proxy = False
            if failed_proxies is not None:
                if proxy_lock is not None:
                    with proxy_lock:
                        skip_proxy = origin in failed_proxies
                else:
                    skip_proxy = origin in failed_proxies
            if not skip_proxy:
                try:
                    # Use a tight connect/throughput bound with no retry for the optional release proxy:
                    # GitHub is the immediate fallback, so a dead or crawling proxy must not burn 30-71 s
                    # before failing over.
                    args, timeout = bounded_try(PROXY_CURL_ARGS + ["--output", str(destination), proxied], deadline)
                    run(args, check=True, timeout=timeout)
                    return
                except (subprocess.CalledProcessError, subprocess.TimeoutExpired, OSError) as error:
                    if failed_proxies is not None:
                        if proxy_lock is not None:
                            with proxy_lock:
                                failed_proxies.add(origin)
                        else:
                            failed_proxies.add(origin)
                    warn(f"the controller's release proxy failed for {url} ({error}); trying GitHub")
        if fetch is github_download:
            fetch(url, destination, environ, run, deadline,
                  release_cache=release_cache, release_lock=release_lock)
        else:
            fetch(url, destination, environ, run, deadline)
    finally:
        # Record transport and retries when this worker finishes, before the checksum and cache install.
        report_timing("archive_download", started)


def _verified_stat_path(blob: Path) -> Path:
    return blob.with_name(blob.name + ".stat")


def _blob_matches_verified_stat(blob: Path, checksum: str) -> os.stat_result | None:
    """Return blob's lstat result when it is a regular file matching its verified .stat sidecar, else None."""
    try:
        st = os.lstat(blob)
    except OSError:
        return None
    if not stat.S_ISREG(st.st_mode):
        return None
    try:
        meta = json.loads(_verified_stat_path(blob).read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return None
    if not isinstance(meta, dict) or meta.get("v") != _STORE_STAT_SCHEMA:
        return None
    if (
        meta.get("sha256") == checksum
        and meta.get("dev") == st.st_dev
        and meta.get("ino") == st.st_ino
        and meta.get("size") == st.st_size
        and meta.get("mtime_ns") == st.st_mtime_ns
    ):
        return st
    return None


def _write_verified_stat(blob: Path, checksum: str) -> None:
    try:
        st = os.lstat(blob)
        if not stat.S_ISREG(st.st_mode):
            return
        payload = json.dumps({
            "v": _STORE_STAT_SCHEMA,
            "sha256": checksum,
            "dev": st.st_dev,
            "ino": st.st_ino,
            "size": st.st_size,
            "mtime_ns": st.st_mtime_ns,
        }, separators=(",", ":"))
        stat_path = _verified_stat_path(blob)
        tmp = stat_path.with_name(f".{stat_path.name}.{os.getpid()}.{threading.get_ident()}.tmp")
        try:
            tmp.write_text(payload, encoding="utf-8")
            tmp.replace(stat_path)
        finally:
            tmp.unlink(missing_ok=True)
    except OSError:
        pass


def _load_prism_cache():
    script_dir = str(Path(__file__).resolve().parent)
    if script_dir not in sys.path:
        sys.path.insert(0, script_dir)
    try:
        import swiftpm_binary_artifacts_prism_cache  # noqa: E402
        return swiftpm_binary_artifacts_prism_cache
    except Exception:
        return None


def stored_artifact(
    url: str,
    checksum: str,
    store: Path,
    download=curl_download,
    *,
    use_prism: bool | None = None,
) -> Path:
    """The store's file for `checksum`, restored from Prism CAS or downloaded from `url` when missing; ValueError on a mismatch."""
    blob = store / "sha256" / f"{checksum}.zip"
    if blob.is_file():
        verified_st = _blob_matches_verified_stat(blob, checksum)
        if verified_st is not None:
            now = time.time()
            if isinstance(now, (int, float)) and (now - verified_st.st_mtime) > _STORE_TOUCH_INTERVAL_S:
                with contextlib.suppress(OSError):
                    os.utime(blob)
                    _write_verified_stat(blob, checksum)
            return blob
        if sha256(blob) == checksum:
            # The disk registry (cmux-ci config/disk-registry.toml swiftpm-artifact-store) evicts this store least
            # recently used first under a byte cap; a use is a touch, since a read need not move the access time.
            with contextlib.suppress(OSError):
                os.utime(blob)
            _write_verified_stat(blob, checksum)
            return blob
        with contextlib.suppress(OSError):
            _verified_stat_path(blob).unlink(missing_ok=True)
        blob.unlink()
    blob.parent.mkdir(parents=True, exist_ok=True)

    prism_enabled = (download is curl_download) if use_prism is None else bool(use_prism)
    prism = _load_prism_cache() if prism_enabled else None
    if prism is not None and not prism.is_cache_disabled():
        try:
            restored = prism.restore_artifact(
                checksum=checksum,
                dest_blob=blob,
                swiftpm_store=store,
            )
            if restored.get("hit") and blob.is_file():
                _write_verified_stat(blob, checksum)
                cutoff_note = ", early_cutoff=true" if restored.get("early_cutoff") else ""
                say(
                    f"restored {checksum[:12]} from Prism CAS "
                    f"({restored['source']}{cutoff_note}, {restored.get('elapsed_ms', 0.0):.1f}ms)"
                )
                return blob
        except Exception:
            pass

    partial = blob.with_name(f".{checksum}.{os.getpid()}.partial")
    try:
        download(url, partial)
        actual = sha256(partial)
        if actual != checksum:
            raise ValueError(f"{url} has checksum {actual}, the manifest says {checksum}")
        partial.replace(blob)
        _write_verified_stat(blob, checksum)
    finally:
        partial.unlink(missing_ok=True)
    if prism is not None and not prism.is_cache_disabled():
        with contextlib.suppress(Exception):
            prism.store_artifact(
                checksum=checksum,
                src_blob=blob,
                swiftpm_store=store,
            )
    return blob


def install_built_zip(url: str, blob: Path, checksum: str, cache: Path, store: Path | None = None) -> Path:
    """Put a zip this build compiled at SwiftPM's cache name for `url`, and in the checksum-keyed STORE.

    `link_into_cache` treats an existing entry as this artifact only when its hash equals the blob's stem, so
    the file it links is named `<checksum>.zip`. A checksum that is not the zip's hash fails the caller.

    The store copy is how every other SwiftPM cache on the host gets the zip: a URL with no release behind it
    (nightly-app-ffi-tip-pin.sh's from-source CCmuxAppFFI) can come from nowhere else. The nightly Release build
    resolves with -packageCachePath BUILD_ROOT/.spm-cache/.package-cache, whose artifacts/ is not SwiftPM's default
    cache, so a zip seeded only into the default cache was never read and SwiftPM fetched the release URL: 404
    (nightly-next run 47487073551, a fleet mini, 2026-12-05). `seed` reads the store before it downloads anything.
    """
    if not re.fullmatch(r"[0-9a-f]{64}", checksum):
        raise ValueError(f"checksum is not 64 hex chars: {checksum}")
    actual = sha256(blob)
    if actual != checksum:
        raise ValueError(f"{blob} hashes to {actual}, not {checksum}")
    if store is not None:
        stored = store / "sha256" / f"{checksum}.zip"
        if not (stored.is_file() and sha256(stored) == checksum):
            stored.parent.mkdir(parents=True, exist_ok=True)
            partial = stored.with_name(f".{checksum}.{os.getpid()}.partial")
            try:
                shutil.copyfile(blob, partial)
                partial.replace(stored)
            finally:
                partial.unlink(missing_ok=True)
        prism = _load_prism_cache()
        if prism is not None and not prism.is_cache_disabled():
            with contextlib.suppress(Exception):
                prism.store_artifact(
                    checksum=checksum,
                    src_blob=stored,
                    swiftpm_store=store,
                )
    named = blob.with_name(f"{checksum}.zip")
    if named != blob:
        # A shared toolchain-store entry (read only to this user: the NIGHTLY publisher is not its owner) already
        # carries `<checksum>.zip`; unlinking or rewriting it died with Errno 13 and failed every publish 2026-12-11.
        # Use a matching file as it is; else write beside the blob; else in a directory this user owns.
        if named.is_file() and sha256(named) == checksum:
            blob = named
        else:
            try:
                if named.exists():
                    named.unlink()
                shutil.copyfile(blob, named)
                blob = named
            except OSError:
                own = cache.parent / ".built-zips"
                own.mkdir(parents=True, exist_ok=True)
                shutil.copyfile(blob, own / f"{checksum}.zip")
                blob = own / f"{checksum}.zip"
    return link_into_cache(blob, cache, url)


def install_built_cli(argv: list[str]) -> int:
    """`--install-built URL ZIP CHECKSUM [--cache DIR] [--store DIR]` seeds one locally built zip into the cache and
    into the store (default CMUX_SWIFTPM_ARTIFACT_STORE, else MAC_STORE on macOS, else none), so a later `seed` of
    any other cache (the nightly build root's -packageCachePath) has it; fails on a bad checksum."""
    parser = argparse.ArgumentParser(description="Seed SwiftPM's cache with a zip this checkout just built.")
    parser.add_argument("--install-built", nargs=3, metavar=("URL", "ZIP", "CHECKSUM"))
    parser.add_argument("--cache", type=Path, help="SwiftPM artifacts directory (default: SwiftPM's own)")
    env_store = os.environ.get("CMUX_SWIFTPM_ARTIFACT_STORE")
    parser.add_argument("--store", type=Path,
                        default=Path(env_store) if env_store else (MAC_STORE if sys.platform == "darwin" else None),
                        help="checksum-keyed store other caches are seeded from (default: the host's)")
    args = parser.parse_args(argv)
    url, zip_path, checksum = args.install_built
    cache = args.cache if args.cache is not None else swiftpm_artifact_cache()
    try:
        entry = install_built_zip(url, Path(zip_path), checksum, cache, args.store)
    except (OSError, ValueError) as error:
        print(f"error: {error}", file=sys.stderr)
        return 1
    print(entry)
    return 0


def link_into_cache(blob: Path, cache: Path, url: str) -> Path:
    """Put `blob` at SwiftPM's cache name for `url` (a hard link when the store shares its file system)."""
    cache.mkdir(parents=True, exist_ok=True)
    entry = cache / swiftpm_cache_key(url)
    try:
        st_entry = os.lstat(entry)
    except OSError:
        st_entry = None
    if st_entry is not None and stat.S_ISREG(st_entry.st_mode):
        st_blob = os.stat(blob)
        if st_entry.st_size == st_blob.st_size and (
            (st_entry.st_dev == st_blob.st_dev and st_entry.st_ino == st_blob.st_ino)
            or sha256(entry) == blob.stem
        ):
            return entry  # already the right file (SwiftPM's own download of it, too): never swapped under a reader
    tmp = entry.with_name(f".{entry.name}.{os.getpid()}.tmp")
    tmp.unlink(missing_ok=True)
    try:
        os.link(blob, tmp)
    except OSError:
        shutil.copyfile(blob, tmp)
    tmp.replace(entry)
    return entry


def prepare_app_ffi(package: Path, source_packages: Path, store: Path, download=None) -> None:
    """Prepare the golden workspace to resolve the current CCmuxAppFFI pin with checksum verification."""
    pin_path = package / "app-ffi-pin.json"
    pin_text = pin_path.read_text(encoding="utf-8")
    spec = importlib.util.spec_from_file_location("app_ffi_pin", Path(__file__).with_name("app_ffi_pin.py"))
    pin = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(pin)
    _, checksum = pin.read(pin_text)
    pin.check_manifest((package / "Package.swift").read_text(encoding="utf-8"), checksum)
    url = json.loads(pin_text)["url"]

    cache = source_packages / ".package-cache" / "artifacts"
    entry = cache / swiftpm_cache_key(url)
    if not entry.is_file() or entry.is_symlink() or sha256(entry) != checksum:
        # The checksum-keyed store also holds a locally built zip while its release is still unpublished.
        # curl_download: the controller's release proxy first when the worker names one, then GitHub's routes.
        link_into_cache(stored_artifact(url, checksum, store, download or curl_download), cache, url)
    say(f"verified {pin.TARGET} archive ({checksum[:12]}) in the golden package cache")

    # A local build can seed the same URL as its later release, with different bytes. SwiftPM rejects
    # changes to an existing URL's checksum before reading the verified archive. Drop only that superseded
    # artifact record after verifying the new archive; SwiftPM will hash and extract the zip normally.
    state_file = source_packages / "workspace-state.json"
    try:
        state = json.loads(state_file.read_text(encoding="utf-8"))
    except FileNotFoundError:
        return
    artifacts = (state.get("object") or {}).get("artifacts") or []
    keep = [artifact for artifact in artifacts if not (
        artifact.get("targetName") == pin.TARGET
        and artifact.get("source", {}).get("url") == url
        and artifact["source"].get("checksum") != checksum
    )]
    if len(keep) == len(artifacts):
        return
    state["object"]["artifacts"] = keep
    with tempfile.NamedTemporaryFile(mode="w", encoding="utf-8", dir=source_packages, delete=False) as handle:
        pending = Path(handle.name)
        try:
            json.dump(state, handle)
            handle.close()
            pending.replace(state_file)
        finally:
            pending.unlink(missing_ok=True)
    say(f"cleared superseded {pin.TARGET} workspace state for {url}")


@contextlib.contextmanager
def seed_lock(store: Path, wait: float = SEED_LOCK_WAIT_SECONDS):
    """The host's seed lock on `store`, held exclusively; after `wait` seconds of another holder, go on without."""
    store.mkdir(parents=True, exist_ok=True)
    with open(store / SEED_LOCK, "a") as handle:
        deadline = time.monotonic() + wait
        said = False
        while True:
            try:
                fcntl.flock(handle, fcntl.LOCK_EX | fcntl.LOCK_NB)
                break
            except BlockingIOError:
                if time.monotonic() >= deadline:
                    warn(f"another job held {store / SEED_LOCK} for {wait:.0f}s; seeding without it")
                    break
                if not said:
                    say(f"waiting for another job's seed ({store / SEED_LOCK})")
                    said = True
                time.sleep(1)
        yield  # closing the file releases the lock


def seed(packages: list[Path], store: Path, cache: Path, swift: str = "swift", download=curl_download,
         collect=memo_graph_artifacts, env: dict[str, str] | None = None) -> int:
    """Seed the cache for every package; returns how many artifacts did not make it (warned, not fatal)."""
    started = time.monotonic()
    artifacts: dict[str, str] = {}
    for package in packages:
        if not (package / "Package.swift").is_file():
            say(f"{package} has no Package.swift; nothing to seed")
            continue
        try:
            artifacts.update(collect(package, store, swift, env))
        except Exception as error:  # noqa: BLE001 - SwiftPM fetches whatever is not seeded
            warn(f"could not list {package}'s binary artifacts: {error}")
    report_timing("manifest_lookup", started)
    missed = 0
    started = time.monotonic()
    with seed_lock(store):
        report_timing("seed_lock", started)
        # Every missing artifact downloads at once (curl, not SwiftPM, so the parallel-download crash above
        # does not apply). One after another, a cold store on an office Mac took 33 min for 11 zips at GitHub's
        # per-connection speed and held the NIGHTLY slot (nightly-next run 47727630581, 2026-12-07).
        # Leo, 2026-12-06: "bro it's been like 30 minutes ... but still no nightly!"
        items = sorted(artifacts.items())
        started = time.monotonic()
        worker_download = download
        if download is curl_download:
            failed_proxies: set[str] = set()
            proxy_lock = threading.Lock()
            release_cache: dict = {}
            release_lock = threading.Lock()

            def _batch_download(u: str, dest: Path) -> None:
                curl_download(
                    u,
                    dest,
                    failed_proxies=failed_proxies,
                    proxy_lock=proxy_lock,
                    release_cache=release_cache,
                    release_lock=release_lock,
                )

            worker_download = _batch_download
        seed_use_prism = download is curl_download
        with concurrent.futures.ThreadPoolExecutor(max_workers=max(1, min(SEED_DOWNLOAD_WORKERS, len(items)))) as pool:
            futures = [
                pool.submit(stored_artifact, url, checksum, store, worker_download, use_prism=seed_use_prism)
                for url, checksum in items
            ]
        report_timing("archive_store", started)
        started = time.monotonic()
        for (url, checksum), future in zip(items, futures):
            try:
                entry = link_into_cache(future.result(), cache, url)
                say(f"cached {url} ({checksum[:12]}) at {entry}")
            except Exception as error:  # noqa: BLE001 - SwiftPM downloads it as before
                missed += 1
                warn(f"left {url} for SwiftPM to download: {error}")
        report_timing("cache_install", started)
    say(f"{len(artifacts) - missed} of {len(artifacts)} binary artifacts are in {cache}")
    return missed


def authenticate_pin_fetches(environ, packages: list[Path]) -> None:
    """Give this process's pin fetches the job token (github_fetch_auth.py's per-repository extraheaders), so
    reading a pin's manifests does not meet the anonymous 403 either. No token, nothing changes."""
    if environ.get("CMUX_GITHUB_FETCH_AUTH") or not (environ.get("GH_TOKEN") or environ.get("GITHUB_TOKEN")):
        return
    try:
        spec = importlib.util.spec_from_file_location("github_fetch_auth", Path(__file__).with_name("github_fetch_auth.py"))
        auth = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(auth)
        repos = auth.pinned_repos([package / "Package.resolved" for package in packages])
        for line in auth.env_lines(auth.config_entries(repos, auth.token_from(environ)), environ):
            key, _, value = line.partition("=")
            environ[key] = value
    except Exception as error:  # noqa: BLE001 - anonymous fetches as before
        warn(f"pin fetches stay anonymous: {error}")


def main(argv=None) -> int:
    argv = list(sys.argv[1:] if argv is None else argv)
    if "--install-built" in argv:
        return install_built_cli(argv)
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    darwin = sys.platform == "darwin"
    env_store = os.environ.get("CMUX_SWIFTPM_ARTIFACT_STORE")
    parser.add_argument("--store", type=Path, required=not (darwin or env_store),
                        default=Path(env_store) if env_store else (MAC_STORE if darwin else None),
                        help=f"persistent store (checksum-keyed); macOS default {MAC_STORE}")
    parser.add_argument("--package-path", action="append", default=[])
    parser.add_argument("--prepare-app-ffi", nargs=2, type=Path, metavar=("PACKAGE", "SOURCE_PACKAGES"),
                        help="verify the golden workspace's app FFI cache against its current pin")
    parser.add_argument("--command", help="the shell command about to run; seeds only for swift build|test")
    parser.add_argument("--directory", default=".", help="the directory --command runs in")
    parser.add_argument("--cache", type=Path, help="SwiftPM artifact cache (default: SwiftPM's own)")
    parser.add_argument("--swift", default=os.environ.get("SWIFT", "swift"))
    args = parser.parse_args(argv)
    if args.prepare_app_ffi:
        try:
            prepare_app_ffi(*args.prepare_app_ffi, args.store)
        except (OSError, ValueError, subprocess.SubprocessError) as error:
            print(f"error: could not prepare app FFI cache: {error}", file=sys.stderr)
            return 1
        return 0
    paths = list(args.package_path)
    env: dict[str, str] = {}
    cache_path = None
    if args.command is not None:
        paths += package_paths(args.command, args.directory)
        env = command_env(args.command)
        cache_path = command_cache_path(args.command, args.directory)
    if not paths:
        return 0
    authenticate_pin_fetches(os.environ, [Path(path) for path in paths])
    if shutil.which(args.swift) is None:
        warn(f"{args.swift} is not on PATH; nothing seeded")
        return 0
    try:
        # The cache SwiftPM will read: the command's own HOME/XDG_CACHE_HOME assignments and --cache-path win.
        cache = args.cache or swiftpm_artifact_cache({**os.environ, **env}, cache_path)
        seed([Path(path) for path in paths], args.store, cache, args.swift, env=env)
    except Exception as error:  # noqa: BLE001 - never fail the run: SwiftPM downloads what is missing
        warn(f"stopped early: {error}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
