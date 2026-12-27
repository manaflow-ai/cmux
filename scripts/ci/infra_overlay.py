#!/usr/bin/env python3
"""Put cmux's CI scripts and guard tests into a job's checkout of manaflow-ai/cmux from the `ci-infra/stable` branch.

Leo, 2026-12-08: "man ok i want us to not need ot rely on this tho" (pin bumping) and "we should have better solutions
which dont require this sync ceremony". The branch is published from cmux-infra's `stable` by cmux/publish_stable.py
and travels in this repository as plain files (it is what cmux used to commit). The job's step clones the branch
anonymously (a public branch: fork PRs and hosted runners need no token) and runs this file from that clone:

  infra_overlay.py --src CLONE [--dest DIR] [--no-save]

Copies every file of CLONE (but .git and the sha marker) into DEST, adds them to DEST/.git/info/exclude so a clean-tree
check stays clean, writes DEST/.cmux-infra-sha and saves the clone as the host's last good copy (CACHE/last) for the
step's fallback when GitHub does not answer. This file is published inside the branch as scripts/ci/infra_overlay.py.
"""
from __future__ import annotations

import argparse
from concurrent.futures import ThreadPoolExecutor
import os
import shutil
import sys
from pathlib import Path

CACHE = Path(os.environ.get("CMUX_INFRA_CACHE", Path.home() / ".cache" / "cmux-infra-overlay"))
SHA_FILE = ".cmux-infra-sha"


def files(src: Path) -> list[str]:
    out: list[str] = []
    src_str = os.fspath(src)
    for dirpath, dirnames, filenames in os.walk(src_str, followlinks=False):
        dirnames[:] = sorted(d for d in dirnames if d not in (".git", "__pycache__"))
        rel_dir = os.path.relpath(dirpath, src_str)
        prefix = "" if rel_dir == "." else rel_dir + os.sep
        for name in sorted(filenames):
            rel = prefix + name
            if rel == SHA_FILE:
                continue
            out.append(rel)
    out.sort()
    return out


def exclude(dest: Path, paths: list[str]) -> None:
    gd = dest / ".git"
    if not gd.is_dir():
        return
    f = gd / "info" / "exclude"
    f.parent.mkdir(exist_ok=True)
    have = f.read_text().splitlines() if f.is_file() else []
    add = ["# cmux-infra overlay (scripts/ci/infra_overlay.py)", f"/{SHA_FILE}", "/scripts/ci/"]
    add += [f"/{p}" for p in paths if p.startswith("tests/")]
    new = [x for x in add if x not in have]
    if new:
        f.write_text("\n".join(have + new) + "\n")


def _copy_one(src: Path, dest: Path, rel: str) -> None:
    d, s = dest / rel, src / rel
    if d.is_symlink() or d.exists():
        d.unlink()
    if s.is_symlink():
        os.symlink(os.readlink(s), d)
    else:
        shutil.copy2(s, d)


def overlay(src: Path, dest: Path) -> int:
    paths = files(src)
    for parent in sorted({(dest / rel).parent for rel in paths}):
        parent.mkdir(parents=True, exist_ok=True)
    if len(paths) >= 16:
        workers = min(8, os.cpu_count() or 4)
        with ThreadPoolExecutor(max_workers=workers) as pool:
            list(pool.map(lambda rel: _copy_one(src, dest, rel), paths))
    else:
        for rel in paths:
            _copy_one(src, dest, rel)
    exclude(dest, paths)
    return len(paths)


def save_last(src: Path, sha: str) -> None:
    last = CACHE / "last"
    try:
        if (last / SHA_FILE).read_text().strip() == sha:
            return
    except OSError:
        pass
    tmp = CACHE / ".last.tmp"
    shutil.rmtree(tmp, ignore_errors=True)
    CACHE.mkdir(parents=True, exist_ok=True)
    shutil.copytree(src, tmp, symlinks=True, ignore=shutil.ignore_patterns(".git"))
    shutil.rmtree(last, ignore_errors=True)
    os.replace(tmp, last)


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("--src", required=True)
    ap.add_argument("--dest", default=".")
    ap.add_argument("--no-save", action="store_true")
    a = ap.parse_args(argv)
    src, dest = Path(a.src), Path(a.dest)
    marker = src / SHA_FILE
    if not marker.is_file():
        print(f"infra_overlay: {src} is not a ci-infra/stable checkout (no {SHA_FILE})", file=sys.stderr)
        return 2
    sha = marker.read_text().strip()
    try:
        same_destination = (dest / SHA_FILE).read_text().strip() == sha
    except OSError:
        same_destination = False
    n = 0 if same_destination else overlay(src, dest)
    if not same_destination:
        (dest / SHA_FILE).write_text(sha + "\n")
    if not a.no_save:
        try:
            save_last(src, sha)
        except OSError as error:
            print(f"infra_overlay: last-good copy not saved: {error}", file=sys.stderr)
    print(f"cmux-infra {sha}: {n} files into {dest}")
    s = os.environ.get("GITHUB_STEP_SUMMARY")
    if s:
        with open(s, "a") as f:
            f.write(f"cmux-infra `{sha}`\n")
    return 0


if __name__ == "__main__":
    sys.exit(main())
