#!/usr/bin/env python3
"""The size and start time of every binary in a cmux-tui tree, against the tree the channel names now.

    tree_binary_sizes.py --assets-dir DIR --key KEY --commit SHA [--channel feat-cmux-next]
                         [--uploader upload-r2-object.py --endpoint-url URL] [--out FILE]

Why: no check saw a shipped binary's bytes per merge. From 2026-11-18 to 2026-12-01 the macOS `cmux`
grew from 143 to 208 MB, the Linux daemon from 162 to 199 MB and acpmux from 76 to 93 MB (8.7 MB of
it in one day), and the pull request size budget (bundle-size-pr.py) passed each change: it counts
committed files, web bundles and new crates, because a pull request cannot build the release binaries.
The tree publish has them, so this runs there, once per published tree.

It prints one row per binary (bytes now, bytes in the channel's tree, the difference, and for a binary
this runner can run the median wall time of `--version`), writes the same as JSON (--out, and
tree/<key>/sizes.json with --uploader, so the history is one small read per tree), and exits 1 when a
binary grew by more than the threshold in this one step of the channel, or starts slower than the
start budget. Exit 1 is a report: the publish step that runs this is continue-on-error and nothing
waits on it. Exit 2 is a broken check.

The old tree's sizes come from its sizes.json when it has one, else from a HEAD of each binary.
--channel-dir reads channels/ and tree/ from a folder instead of the CDN (tests).
"""
from __future__ import annotations

import argparse
import json
import os
from pathlib import Path
import platform
import shutil
import statistics
import subprocess
import sys
import tempfile
import time
import urllib.request

FILES = "https://files.cmux.com/cmux-tui"
# The CDN answers urllib's default User-Agent with 403.
USER_AGENT = "cmux-tree-binary-sizes"
# One step of the channel is one or a few merges: a megabyte or a percent in that is a new dependency,
# an embedded file or a profile change, not ordinary code growth (the daemon grew about 0.1 MB a merge).
GROW_BYTES = 1_000_000
GROW_PCT = 1.0
# Growth under this is never named, whatever its percent (a 400 KB helper gaining a function).
GROW_FLOOR = 64 * 1024
# `--version` of the 199 MB Linux daemon took 1.8 ms and acpmux 4.3 ms at the median on a loaded host
# (2026-12-01). 50 ms is work added before main answers, not noise.
START_MS = 50.0
START_RUNS = 21


def get(source: str, rel: str, head: bool = False):
    """The body of `rel` (bytes), or with `head` its size; None when it is not there."""
    if not source.startswith("https://"):
        path = Path(source) / rel
        if not path.is_file():
            return None
        return path.stat().st_size if head else path.read_bytes()
    req = urllib.request.Request(f"{source}/{rel}", method="HEAD" if head else "GET",
                                 headers={"User-Agent": USER_AGENT})
    try:
        with urllib.request.urlopen(req, timeout=30) as r:
            if head:
                length = r.headers.get("content-length")
                return int(length) if length and length.isdigit() else None
            return r.read()
    except Exception:  # noqa: BLE001
        return None


def binaries(assets: Path) -> list[str]:
    """The tree's programs: `cmux-tui*` files with no extension (not .sha256, .md, .json)."""
    return sorted(f.name for f in assets.iterdir()
                  if f.is_file() and f.name.startswith("cmux-tui") and "." not in f.name)


def runs_here(name: str) -> bool:
    """Whether `name` (…-<arch>-…-<os>-…) is built for this machine: no other binary is started."""
    arch = {"arm64": "aarch64", "amd64": "x86_64"}.get(platform.machine().lower(), platform.machine().lower())
    system = {"linux": "-linux-", "darwin": "-apple-darwin"}.get(platform.system().lower())
    return bool(system) and f"-{arch}-" in name and system in name + "-"


def start_ms(binary: Path) -> float | None:
    """Median wall time of `binary --version` in milliseconds; None when this runner cannot run it.
    A downloaded artifact has no executable bit: such a file is timed from a copy that has one."""
    with tempfile.TemporaryDirectory(prefix="tree-binary-sizes-") as home:
        if not os.access(binary, os.X_OK):
            copy = Path(home) / binary.name
            shutil.copyfile(binary, copy)
            copy.chmod(0o755)
            binary = copy
        env = {"PATH": os.environ.get("PATH", ""), "HOME": home, "XDG_CONFIG_HOME": f"{home}/c",
               "XDG_STATE_HOME": f"{home}/s", "XDG_DATA_HOME": f"{home}/d", "XDG_RUNTIME_DIR": home,
               "ACPMUX_SOCKET": f"{home}/no.sock"}
        times = []
        for _ in range(START_RUNS):
            t = time.perf_counter()
            try:
                r = subprocess.run([str(binary), "--version"], env=env, stdin=subprocess.DEVNULL,
                                   stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=20)
            except (OSError, subprocess.TimeoutExpired):
                return None
            if r.returncode != 0:
                return None
            times.append((time.perf_counter() - t) * 1000)
        return round(statistics.median(times), 2)


def old_tree(source: str, channel: str, key: str) -> tuple[str, str, dict]:
    """(key, commit, sizes.json's binaries) of the tree the channel names, when it is another tree."""
    try:
        feed = json.loads(get(source, f"channels/{channel}.json") or b"{}")
    except ValueError:
        feed = {}
    old_key = feed.get("key") or ""
    if not old_key or old_key == key:
        return "", "", {}
    try:
        recorded = json.loads(get(source, f"tree/{old_key}/sizes.json") or b"{}").get("binaries", {})
    except ValueError:
        recorded = {}
    return old_key, feed.get("commit") or "", recorded


def measure(args: argparse.Namespace) -> dict:
    source = args.channel_dir or FILES
    old_key, old_commit, recorded = old_tree(source, args.channel, args.key)
    rows = {}
    for name in binaries(args.assets_dir):
        path = args.assets_dir / name
        row = {"bytes": path.stat().st_size}
        if not args.no_start and (runs_here(name) or args.start_all):
            ms = start_ms(path)
            if ms is not None:
                row["start_ms"] = ms
        before = (recorded.get(name) or {}).get("bytes")
        if before is None and old_key:
            before = get(source, f"tree/{old_key}/{name}", head=True)
        if before:
            row["before_bytes"] = before
        rows[name] = row
    return {"schema": 1, "key": args.key, "commit": args.commit, "before_key": old_key,
            "before_commit": old_commit, "binaries": rows}


def judge(report: dict, grow_bytes: int, grow_pct: float, start_budget: float) -> list[str]:
    said = []
    span = f"{report['before_commit'][:12] or report['before_key'][:12]}..{report['commit'][:12]}"
    for name, row in report["binaries"].items():
        before = row.get("before_bytes")
        if before:
            grew = row["bytes"] - before
            pct = 100 * grew / before
            if grew > grow_bytes or (pct > grow_pct and grew > GROW_FLOOR):
                said.append(f"{name} grew {grew / 1e6:.2f} MB ({pct:.1f}%) in {span}: "
                            f"{before / 1e6:.1f} -> {row['bytes'] / 1e6:.1f} MB")
        if row.get("start_ms", 0) > start_budget:
            said.append(f"{name} --version took {row['start_ms']} ms at the median, over the {start_budget:g} ms budget")
    return said


def table(report: dict) -> str:
    against = (f"`{report['before_key'][:12]}` ({report['before_commit'][:12]}), the tree the channel named."
               if report["before_key"] else "nothing: the channel names this tree or none.")
    lines = ["### cmux-tui tree binaries: size and start time", "",
             f"Tree `{report['key'][:12]}` ({report['commit'][:12]}) against {against}", "",
             "| binary | MB | before | change | `--version` ms |", "|---|---|---|---|---|"]
    for name, row in report["binaries"].items():
        before = row.get("before_bytes")
        was = f"{before / 1e6:.1f}" if before else ""
        grew = row["bytes"] - before if before else 0
        change = f"{grew / 1e6:+.2f} MB ({100 * grew / before:+.1f}%)" if before else ""
        lines.append(f"| {name} | {row['bytes'] / 1e6:.1f} | {was} | {change} | {row.get('start_ms', '')} |")
    return "\n".join(lines) + "\n"


def upload(args: argparse.Namespace, text: str) -> None:
    with tempfile.TemporaryDirectory(prefix="tree-binary-sizes-") as t:
        file = Path(t) / "sizes.json"
        file.write_text(text)
        # Write-once: a second publication of the tree keeps the first record. 75: it is there.
        r = subprocess.run([sys.executable, str(args.uploader), "--write-once", "--conflict-exit-code", "75",
                            "--file", str(file), "--endpoint-url", args.endpoint_url, "--bucket", args.bucket,
                            "--key", f"cmux-tui/tree/{args.key}/sizes.json",
                            "--cache-control", "public, max-age=31536000, immutable"],
                           text=True, capture_output=True)
        if r.returncode not in (0, 75):
            print(f"::warning title=tree binary sizes::sizes.json not uploaded: {(r.stderr or r.stdout).strip()[-300:]}")


def main(argv: list[str] | None = None) -> int:
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--assets-dir", type=Path, required=True, help="the tree's binaries")
    p.add_argument("--key", required=True, help="the tree key the binaries are published as")
    p.add_argument("--commit", default="", help="the commit this tree was built from")
    p.add_argument("--channel", default="feat-cmux-next", help="the channel whose tree to compare with")
    p.add_argument("--channel-dir", help="read channels/ and tree/ from this folder, not the CDN")
    p.add_argument("--out", type=Path, help="write the report here")
    p.add_argument("--no-start", action="store_true", help="sizes only: run no binary")
    p.add_argument("--start-all", action="store_true", help="time every file, not only this machine's targets (tests)")
    p.add_argument("--grow-bytes", type=int, default=GROW_BYTES)
    p.add_argument("--grow-pct", type=float, default=GROW_PCT)
    p.add_argument("--start-ms", type=float, default=START_MS)
    p.add_argument("--uploader", type=Path)
    p.add_argument("--endpoint-url")
    p.add_argument("--bucket", default="cmux-binaries")
    args = p.parse_args(argv)
    if not args.assets_dir.is_dir():
        print(f"tree-binary-sizes: no folder {args.assets_dir}", file=sys.stderr)
        return 2
    report = measure(args)
    said = judge(report, args.grow_bytes, args.grow_pct, args.start_ms)
    report["over"] = said
    text = json.dumps(report, indent=1, sort_keys=True) + "\n"
    if args.out:
        args.out.write_text(text)
    if args.uploader:
        upload(args, text)
    summary = table(report)
    print(summary)
    if os.environ.get("GITHUB_STEP_SUMMARY"):
        with open(os.environ["GITHUB_STEP_SUMMARY"], "a") as s:
            s.write(summary)
            for line in said:
                s.write(f"\n**Over budget:** {line}\n")
    for line in said:
        print(f"::error title=binary over its size or start budget (report only)::{line}")
    return 1 if said else 0


if __name__ == "__main__":
    sys.exit(main())
