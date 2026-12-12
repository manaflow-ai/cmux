#!/usr/bin/env python3
"""Build cmux-tui's Rust test executables once; run them on any number of independent workers.

Today every Linux step that tests cmux-tui compiles the same crate graph again in its own process (and the steps
that share one target directory wait on cargo's build lock for each other). This is the build-once half that was
missing: one `cargo nextest archive` of a package/target selection, sealed with the provenance a worker needs to
know the executables are the ones its own checkout would build, then `cargo nextest run --archive-file` on each
worker, each in private writable state, each optionally running one partition (`--partition hash:K/N`).

  rust_test_archive.py build DIR [--] CARGO_SELECTION...
      In cmux-tui/: `cargo nextest archive --locked SELECTION` into DIR/tests.tar.zst, and DIR/provenance.json.
  rust_test_archive.py check DIR
      Exit 0 when DIR's archive is valid for this checkout and host (prints the reasons for a miss, exit 1).
  rust_test_archive.py run DIR [--partition SPEC] [--receipt FILE] [--] NEXTEST_RUN_ARGS...
      Runs the archive's tests. A miss (or CMUX_RUST_FRESH_BUILD=1) compiles fresh from the checkout with the
      archive's own selection instead, so a run never tests binaries it cannot vouch for; --require-archive makes
      a miss a failure.

Provenance: the archive is valid only for the exact cmux-tui tree (git tree id, and a clean work tree), the same
Cargo.lock, host triple and libc, the same build-env keys cargo's fingerprints do not see, the same ghostty-next
gitlink, the same checkout path, and the archive's own SHA-256. The builder's `rustc -vV` is recorded too.
Content keys only: no branch or run id.

Isolation: every run extracts into its own fresh directory and gets its own TMPDIR; HOME-like state is the
caller's (the step table already gives each step a home of its own); nothing is shared between workers but the
read-only archive.
"""
from __future__ import annotations

import argparse
import hashlib
import json
import os
import platform
import shlex
import shutil
import subprocess
import sys
import tempfile
import time
from pathlib import Path

SCHEMA = "cmux-rust-test-archive/v1"
ARCHIVE = "tests.tar.zst"
PROVENANCE = "provenance.json"
# Build env cargo's fingerprints do not see, or that changes what a test binary contains or links.
ENV_KEYS = ("RUSTFLAGS", "CARGO_ENCODED_RUSTFLAGS", "RUSTDOCFLAGS", "CARGO_BUILD_TARGET", "CARGO_PROFILE_DEV_OPT_LEVEL",
            "CARGO_PROFILE_DEV_DEBUG", "CARGO_PROFILE_TEST_OPT_LEVEL", "CC", "CXX", "CFLAGS", "CXXFLAGS", "LDFLAGS",
            "GHOSTTY_ZIG_SOURCE", "CMUX_GHOSTTY_SRC")
# What must equal on the worker for a hit. `built`, `rustc`, sizes and timings are information only.
KEYS = ("schema", "tree", "cargo_lock", "host", "libc", "env", "ghostty_next", "selection", "workspace")
# A worker that runs an archive needs no Rust toolchain; the builder's rustc is recorded as provenance, and a fresh
# build (a miss or the override) uses the checkout's own pinned toolchain.
FRESH_ENV = "CMUX_RUST_FRESH_BUILD"


def sh(args, cwd=None, check=True):
    return subprocess.run(args, cwd=cwd, check=check, text=True, capture_output=True).stdout.strip()


def repo_root():
    return Path(sh(["git", "rev-parse", "--show-toplevel"]))


def sha256(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def libc():
    name, version = platform.libc_ver()
    return f"{name}-{version}" if name else platform.system()


def host_triple():
    machine = platform.machine().replace("arm64", "aarch64")
    return f"{machine}-apple-darwin" if sys.platform == "darwin" else f"{machine}-unknown-linux-gnu"


def identity(repo, selection, env=os.environ, toolchain=False):
    """What the executables were (or would be) built from, on this host. `toolchain` adds `rustc -vV` (the builder)."""
    tui = repo / "cmux-tui"
    dirty = sh(["git", "status", "--porcelain", "--untracked-files=no", "--", "cmux-tui"], cwd=repo)
    try:
        ghostty = sh(["git", "rev-parse", "HEAD:ghostty-next"], cwd=repo)
    except subprocess.CalledProcessError:
        ghostty = ""
    record = {
        "schema": SCHEMA,
        "tree": sh(["git", "rev-parse", "HEAD:cmux-tui"], cwd=repo) + ("+dirty" if dirty else ""),
        "cargo_lock": sha256(tui / "Cargo.lock"),
        "host": host_triple(),
        "libc": libc(),
        "env": {k: env[k] for k in ENV_KEYS if k in env},
        "ghostty_next": ghostty,
        "selection": list(selection),
        # Test binaries hold their build's absolute source paths (file!(), env!("CARGO_MANIFEST_DIR"), include_*!):
        # a worker whose checkout sits elsewhere builds fresh rather than run tests that read the wrong files.
        "workspace": str(tui.resolve()),
    }
    if toolchain:
        record["rustc"] = sh(["rustc", "-vV"], cwd=tui)
    return record


def compare(recorded, current):
    """The reasons `recorded` does not vouch for `current`; empty for a hit."""
    reasons = []
    for key in KEYS:
        if recorded.get(key) != current.get(key):
            reasons.append(f"{key}: archive {json.dumps(recorded.get(key))[:200]} != here {json.dumps(current.get(key))[:200]}")
    if str(recorded.get("tree", "")).endswith("+dirty"):
        reasons.append("tree: the archive was built from a dirty cmux-tui work tree")
    return reasons


def load(directory):
    path = Path(directory) / PROVENANCE
    if not path.is_file():
        return None, [f"no {PROVENANCE} in {directory}"]
    record = json.loads(path.read_text())
    archive = Path(directory) / ARCHIVE
    if not archive.is_file():
        return record, [f"no {ARCHIVE} in {directory}"]
    if sha256(archive) != record.get("archive_sha256"):
        return record, ["archive_sha256: the archive's bytes are not the recorded ones"]
    return record, []


def check(directory, repo):
    record, reasons = load(directory)
    if record is not None and not reasons:
        reasons = compare(record, identity(repo, record.get("selection", [])))
    return record, reasons


def cmd_build(args):
    repo = repo_root()
    out = Path(args.dir)
    out.mkdir(parents=True, exist_ok=True)
    archive = out / ARCHIVE
    record = identity(repo, args.selection, toolchain=True)
    if record["tree"].endswith("+dirty") and not args.allow_dirty:
        print("rust-test-archive: cmux-tui has uncommitted changes; an archive must name one tree (--allow-dirty)",
              file=sys.stderr)
        return 2
    start = time.monotonic()
    rc = subprocess.run(["cargo", "nextest", "archive", "--locked", *args.selection, "--archive-file", str(archive)],
                        cwd=repo / "cmux-tui").returncode
    if rc != 0:
        return rc
    record.update(
        archive_sha256=sha256(archive),
        archive_bytes=archive.stat().st_size,
        build_seconds=round(time.monotonic() - start, 1),
        built={"host": platform.node(), "cpus": os.cpu_count(), "commit": sh(["git", "rev-parse", "HEAD"], cwd=repo)},
    )
    (out / PROVENANCE).write_text(json.dumps(record, indent=2, sort_keys=True) + "\n")
    print(f"rust-test-archive: {archive} {record['archive_bytes'] / 2**20:.0f} MiB, built in {record['build_seconds']} s")
    return 0


def cmd_check(args):
    _, reasons = check(args.dir, repo_root())
    for reason in reasons:
        print(f"rust-test-archive: miss: {reason}")
    if not reasons:
        print("rust-test-archive: hit")
    return 1 if reasons else 0


def run_commands(directory, record, reasons, tui, extract, partition, rest, fresh):
    """The nextest command a worker runs, and why: from the archive on a hit, else a fresh build of the selection."""
    part = ["--partition", partition] if partition else []
    if fresh or reasons:
        selection = (record or {}).get("selection") or ["--workspace"]
        return "fresh", ["cargo", "nextest", "run", "--locked", *selection, *part, *rest]
    return "archive", ["cargo", "nextest", "run", "--archive-file", str(Path(directory).resolve() / ARCHIVE),
                       "--workspace-remap", str(tui), "--extract-to", str(extract), *part, *rest]


def cmd_run(args):
    repo = repo_root()
    tui = repo / "cmux-tui"
    fresh = os.environ.get(FRESH_ENV) == "1"
    record, reasons = (load(args.dir)[0], []) if fresh else check(args.dir, repo)
    if fresh:
        print(f"rust-test-archive: {FRESH_ENV}=1: building fresh, the archive is not used")
    for reason in reasons:
        print(f"rust-test-archive: miss: {reason}")
    if reasons and args.require_archive:
        return 1
    # Private writable state: a fresh extraction directory and TMPDIR per run, removed after.
    scratch = Path(tempfile.mkdtemp(prefix="rust-test-archive."))
    (scratch / "extract").mkdir()
    (scratch / "tmp").mkdir()
    mode, command = run_commands(args.dir, record, reasons, tui, scratch / "extract", args.partition, args.rest, fresh)
    print("rust-test-archive: " + mode + ": " + shlex.join(command))
    env = dict(os.environ, TMPDIR=str(scratch / "tmp"))
    start = time.monotonic()
    try:
        rc = subprocess.run(command, cwd=tui, env=env).returncode
    finally:
        seconds = round(time.monotonic() - start, 1)
        shutil.rmtree(scratch, ignore_errors=True)
    if args.receipt:
        Path(args.receipt).write_text(json.dumps({
            "mode": mode, "misses": reasons, "fresh_override": fresh, "partition": args.partition,
            "seconds": seconds, "exit": rc, "archive_sha256": (record or {}).get("archive_sha256"),
            "host": platform.node(), "cpus": os.cpu_count(),
        }, indent=2, sort_keys=True) + "\n")
    return rc


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    sub = parser.add_subparsers(dest="command", required=True)
    b = sub.add_parser("build")
    b.add_argument("dir")
    b.add_argument("--allow-dirty", action="store_true")
    b.add_argument("selection", nargs=argparse.REMAINDER)
    c = sub.add_parser("check")
    c.add_argument("dir")
    r = sub.add_parser("run")
    r.add_argument("dir")
    r.add_argument("--partition")
    r.add_argument("--receipt")
    r.add_argument("--require-archive", action="store_true")
    r.add_argument("rest", nargs=argparse.REMAINDER)
    args = parser.parse_args(argv)
    for name in ("selection", "rest"):
        value = getattr(args, name, None)
        if value and value[0] == "--":
            setattr(args, name, value[1:])
    return {"build": cmd_build, "check": cmd_check, "run": cmd_run}[args.command](args)


if __name__ == "__main__":
    sys.exit(main())
