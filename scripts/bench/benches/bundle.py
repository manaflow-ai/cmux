"""bundle: an app bundle's size by component, cmux's and other apps' side by side.

Sources (one run may hold several; each app's rows carry labels app=<name>):
  --arg app=PATH           an .app on disk (stat only: never opens, launches or changes it). On a Mac
                           with --host local-readonly this reads an installed NIGHTLY in place.
  --compare-zip URL        another app's release zip, read from its central directory with HTTP range
                           requests (only the directory bytes are fetched, nothing is written). Repeatable
                           as --compare-zip URL1,URL2. --arg zip_name=NAME names it (default: the file name).
  --host fleet             cmux's DMG for --build (the newest NIGHTLY by default), mounted read-only on a fleet
                           Mac by scripts/measure/bundle-size.sh, which prints the same listing.
  --arg unpack=1           the newest NIGHTLY (or --arg dmg=PATH, a DMG on disk) decoded and unpacked on this
                           machine, Linux included, by scripts/cmux-next/fetch-nightly-dmg.py (needs 7-Zip 20+),
                           then attributed by scripts/cmux-next/bundle-size.py tree. Needs no Mac: run it through
                           `cmux-ci test -- scripts/bench/cmux-bench bundle --host anywhere --arg unpack=1`.

Rows: total_uncompressed (MB), download (MB, when known), file_count, and one `component` row per
direct child of Contents/<dir>/ (frameworks, helpers, resources, the main binary) of at least 1 MB.
With unpack, also one `kind` row per kind of bytes of at least 1 MB (localizations, licenses, Mach-O
code, unwind tables, symbols...) and `duplicate_extra` (MB in byte-identical extra copies).
"""
from __future__ import annotations

import collections
import json
import os
import struct
import subprocess
import sys
from pathlib import Path, PurePosixPath

from benchlib.bench import REPO_ROOT, Bench, BenchError, Context
from benchlib.net import Session, open_url

MIN_COMPONENT = 1_000_000
_ORIG_OS_WALK = os.walk
_ORIG_OPEN_URL = open_url


def _os_walk_is_real() -> bool:
    fn = os.walk
    return (
        fn is _ORIG_OS_WALK
        and getattr(fn, "__module__", None) == "os"
        and getattr(fn, "__qualname__", None) == "walk"
    )
FETCH = REPO_ROOT / "scripts/cmux-next/fetch-nightly-dmg.py"
TREE = REPO_ROOT / "scripts/cmux-next/bundle-size.py"


def _range(url: str, start: int, end: int, *, session: Session | None = None) -> bytes:
    if session is not None and open_url is _ORIG_OPEN_URL:
        cm = open_url(url, headers={"Range": f"bytes={start}-{end}"}, timeout=60, session=session)
    else:
        cm = open_url(url, headers={"Range": f"bytes={start}-{end}"}, timeout=60)
    with cm as resp:
        if resp.status != 206:
            raise BenchError(f"{url}: the server ignores range requests (HTTP {resp.status})")
        return resp.read()


def zip_listing(url: str) -> tuple[list[tuple[str, int]], int]:
    """[(path, uncompressed bytes)] and the zip's own size, from the central directory alone."""
    use_session = open_url is _ORIG_OPEN_URL
    with Session() as sess:
        s = sess if use_session else None
        head_cm = open_url(url, method="HEAD", timeout=60, session=s) if s is not None else open_url(url, method="HEAD", timeout=60)
        with head_cm as head:
            size = int(head.headers["Content-Length"])
            url = head.geturl()  # range reads go to the redirect's target
        tail_len = min(size, 4 * 1024 * 1024)
        tail = _range(url, size - tail_len, size - 1, session=s)
        base = size - len(tail)
        i = tail.rfind(b"PK\x05\x06")
        if i < 0:
            raise BenchError(f"{url}: no zip end-of-directory record in the last {tail_len} bytes")
        cd_size, cd_off = struct.unpack("<II", tail[i + 12:i + 20])
        if cd_off == 0xFFFFFFFF or cd_size == 0xFFFFFFFF:  # zip64
            j = tail.rfind(b"PK\x06\x07")
            z64 = struct.unpack("<Q", tail[j + 8:j + 16])[0]
            rec = tail[z64 - base:] if z64 >= base else _range(url, z64, z64 + 56, session=s)
            cd_size, cd_off = struct.unpack("<QQ", rec[40:56])
        cd = tail[cd_off - base:cd_off - base + cd_size] if cd_off >= base else _range(url, cd_off, cd_off + cd_size - 1, session=s)
    p, files = 0, []
    while p + 46 <= len(cd) and cd[p:p + 4] == b"PK\x01\x02":
        usz = struct.unpack("<I", cd[p + 24:p + 28])[0]
        n, e, c = struct.unpack("<HHH", cd[p + 28:p + 34])
        name = cd[p + 46:p + 46 + n].decode("utf-8", "replace")
        extra = cd[p + 46 + n:p + 46 + n + e]
        q = 0
        while q + 4 <= len(extra):
            hid, hl = struct.unpack("<HH", extra[q:q + 4])
            if hid == 1 and usz == 0xFFFFFFFF:
                usz = struct.unpack("<Q", extra[q + 4:q + 12])[0]
            q += 4 + hl
        if not name.endswith("/") and "__MACOSX/" not in name:
            files.append((name, usz))
        p += 46 + n + e + c
    return files, size


def tree_listing(app: Path) -> list[tuple[str, int]]:
    if not _os_walk_is_real():
        files = []
        for root, _dirs, names in os.walk(app):
            for name in names:
                path = Path(root) / name
                if path.is_symlink():
                    continue
                files.append((f"{app.name}/{path.relative_to(app).as_posix()}", path.stat().st_size))
        return files
    files: list[tuple[str, int]] = []
    stack: list[tuple[str, str]] = [(str(app), app.name)]
    while stack:
        cur_dir, prefix = stack.pop()
        try:
            with os.scandir(cur_dir) as it:
                for entry in it:
                    if entry.is_symlink():
                        continue
                    if entry.is_dir(follow_symlinks=False):
                        stack.append((entry.path, f"{prefix}/{entry.name}"))
                    else:
                        files.append((f"{prefix}/{entry.name}", entry.stat(follow_symlinks=False).st_size))
        except OSError:
            continue
    return files


def components(files: list[tuple[str, int]]) -> dict[str, int]:
    """Bytes per Contents/<dir>/<child> (or Contents/<file>), with paths taken from the first *.app/."""
    agg: dict[str, int] = {}
    for name, size in files:
        if "//" not in name and not name.startswith("/") and not name.endswith("/") and "/./" not in name and not name.startswith("./"):
            parts = name.split("/")
        else:
            parts = PurePosixPath(name).parts
        at = -1
        for i, part in enumerate(parts):
            if part.endswith(".app"):
                at = i
                break
        if at < 0:
            key = parts[0]
        else:
            rel = parts[at + 1:]
            if len(rel) >= 3 and rel[0] == "Contents":
                key = f"{rel[0]}/{rel[1]}/{rel[2]}"
            elif len(rel) >= 2:
                key = f"{rel[0]}/{rel[1]}"
            elif len(rel) == 1:
                key = rel[0]
            else:
                key = parts[at]
        agg[key] = agg.get(key, 0) + size
    return agg


class Bundle(Bench):
    name = "bundle"
    summary = "App bundle size by component (frameworks, helpers, resources), vs other apps' release zips"
    units = "MB, count"
    owner = "size (CMUX-570)"
    hosts = ("anywhere", "local-readonly", "fleet")
    harness = "scripts/measure/bundle-size.sh"
    version = "1"
    thresholds = {"total_uncompressed": 3.0, "download": 3.0, "component": 5.0}
    floors = {"total_uncompressed": 0.5, "download": 0.5, "component": 0.5, "file_count": 0}
    nightly = True

    def _rows(self, ctx: Context, app: str, files: list[tuple[str, int]], download: int | None) -> None:
        labels = {"app": app}
        ctx.row("total_uncompressed", sum(s for _, s in files) / 1e6, "MB", labels=labels)
        ctx.row("file_count", len(files), "count", labels=labels)
        if download:
            ctx.row("download", download / 1e6, "MB", labels=labels)
        for comp, size in sorted(components(files).items(), key=lambda kv: -kv[1]):
            if size >= MIN_COMPONENT:
                ctx.row("component", size / 1e6, "MB", labels={**labels, "component": comp})

    def _unpack(self, ctx: Context) -> None:
        """fetch-nightly-dmg.py, then bundle-size.py tree; the tree JSON is kept in the workdir and ingested."""
        out = ctx.workdir / "nightly"
        cmd = [sys.executable, "-I", str(FETCH), str(out)]
        if ctx.arg("dmg"):
            cmd += ["--dmg", str(Path(ctx.arg("dmg")).expanduser())]
        got = subprocess.run(cmd, check=True, capture_output=True, text=True)
        fetched = json.loads(got.stdout.strip().splitlines()[-1])
        tree = ctx.workdir / "tree.json"
        subprocess.run([sys.executable, "-I", str(TREE), "tree", fetched["app"], "--dmg", fetched["dmg"],
                        "--json", str(tree)], check=True, stdout=sys.stderr)
        ctx.notes.append(f"nightly {fetched.get('version')}: tree JSON at {tree}")
        self._rows(ctx, "cmux", tree_listing(Path(fetched["app"])), fetched.get("dmg_bytes"))
        self.ingest(ctx, tree)

    def run(self, ctx: Context) -> None:
        did = False
        if ctx.arg("unpack"):
            self._unpack(ctx)
            did = True
        elif ctx.arg("app"):
            app = Path(ctx.arg("app")).expanduser()
            if not app.is_dir():
                raise BenchError(f"--arg app={app}: not an app bundle directory")
            self._rows(ctx, ctx.arg("app_name") or "cmux", tree_listing(app), None)
            did = True
        elif ctx.host_role == "fleet":
            build = ctx.build
            dmg = build.get("url") or ctx.arg("dmg")
            if not dmg:
                raise BenchError("bundle --host fleet: no DMG URL for this build (pass --arg dmg=URL)")
            res = ctx.fleet_step(self.harness, [f"dmg={dmg}"], "artifacts/bundle-size.json",
                                 step_class="exclusive", labels=("measure",), timeout=1800)
            if res.artifact_path:
                self.ingest(ctx, res.artifact_path)
            did = True
        for url in filter(None, (ctx.arg("compare_zip") or "").split(",")):
            files, size = zip_listing(url)
            name = ctx.arg("zip_name") or PurePosixPath(url.split("?")[0]).name.removesuffix(".zip")
            self._rows(ctx, name, files, size)
            did = True
        if not did:
            raise BenchError("bundle: pass --arg app=PATH, --arg unpack=1, --compare-zip URL, or --host fleet")

    def _tree_rows(self, ctx: Context, data: dict) -> None:
        """bundle-size.py tree's JSON: the bytes by kind and in identical extra copies."""
        labels = {"app": "cmux"}
        for k in data["kinds"]:
            if k["bytes"] >= MIN_COMPONENT:
                ctx.row("kind", k["bytes"] / 1e6, "MB", labels={**labels, "kind": k["kind"]})
        ctx.row("duplicate_extra", data["duplicates"]["extra_bytes"] / 1e6, "MB", labels=labels)

    def ingest(self, ctx: Context, path: Path) -> None:
        """bundle-size.sh's JSON ({app, download_bytes, files: [[path, bytes], ...]}), bundle-size.py tree's
        JSON (with its listing), or a .app directory."""
        if path.is_dir():
            self._rows(ctx, ctx.arg("app_name") or "cmux", tree_listing(path), None)
            return
        data = json.loads(path.read_text())
        if "kinds" in data:
            self._tree_rows(ctx, data)
            return
        self._rows(ctx, data.get("app", "cmux"), [(f, int(s)) for f, s in data["files"]], data.get("download_bytes"))


BENCH = Bundle()
