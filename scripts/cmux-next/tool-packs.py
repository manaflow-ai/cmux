#!/usr/bin/env python3
"""Tools few people use, downloaded on first use (CMUX-570, app size): split a signed tool out of
an app's Contents/Resources/bin into a pack the app fetches the first time it runs.

Usage (stdlib only; run with `python3 -I`):
  tool-packs.py split APP OUT --base-url https://files-next.cmux.com/tool-packs [--tool NAME ...]
  tool-packs.py measure APP [--tool NAME ...]

The default tool is cmux-mobile-host, the iPhone host: it runs only while Settings > Accounts >
iPhone > Allow iPhone Connections is on (off by default in NIGHTLY and stable) and an account is
signed in, so most installs never start it.
cmux-cloud-v2-bridge, the Cloud v2 bridge (cloud-ts/apps/cmux-bridge), is a `bun build --compile`
executable: about 85 MB installed, almost all of it Bun's runtime, 29 MB packed. It runs once
Cloud is used, so the first Cloud start downloads it (CMUX-570, Leo: "decreasing bundle size").

split takes each APP/Contents/Resources/bin/NAME (a regular file: it was signed by
scripts/sign-cmux-bundle.sh step 1, and its embedded signature travels with it), packs it
deterministically (one tar entry NAME, mode 0755, mtime 0, uid/gid 0; zstd -19 with no long window)
into OUT/NAME.tar.zst, and puts in its place a symlink to `cmux`, as bin/cmux-browser-host is. The
multicall `cmux` run under that name (cmux-tui/crates/cmux-tui-core/src/tool_packs.rs) downloads
the pack once, checks its size and SHA-256 and the tool's own SHA-256 against the pin, keeps it in
the user's cache and runs it as its child with the same arguments and streams (SIGTERM and SIGHUP
passed on, its exit status returned), so every caller (the app's IPhoneHostService, scripts) runs
bin/NAME as before. The pin, content addressed
(<base-url>/<sha256>/NAME.tar.zst), goes to APP/Contents/Resources/tool-packs.json and
OUT/tool-packs.json:
  {"version": 1, "tools": {"cmux-mobile-host": {"file_sha256": ..., "file_size": ...,
                                                "sha256": ..., "size": ..., "url": ...}}}
Run it after the app's inner code is signed and before the app itself is sealed
(scripts/sign-cmux-bundle.sh step 4c, CMUX_NEXT_TOOL_PACKS=1): the outer seal covers the pin.
scripts/cmux-next/publish-language-packs.sh uploads OUT (OUT is the language packs' OUT/tools) before
the appcast names the app.

measure packs the same tools without moving anything and prints the installed bytes a split
removes and the packed size.
"""
from __future__ import annotations

import argparse
from concurrent.futures import ThreadPoolExecutor
import hashlib
import io
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tarfile
import threading
import time

PIN_NAME = "tool-packs.json"
DEFAULT_TOOLS = ["cmux-mobile-host", "cmux-cloud-v2-bridge"]
# The multicall binary a split tool becomes a link to (cmux-tui/crates/cmux-tui/src/main.rs
# run_folded_host); it must know the name.
MULTICALL = "cmux"
KNOWN_TOOLS = {"cmux-mobile-host", "cmux-cloud-v2-bridge"}
ZSTD_LEVEL = 19
# Multi-threaded zstd with a fixed 4 MiB job size (-T0 -B4M) is ~2.1x faster on the 89 MB
# cmux-cloud-v2-bridge binary while staying byte-for-byte deterministic across thread counts
# and keeping the default decoder window (no --long).
ZSTD_MT_MIN_BYTES = 4 * 1024 * 1024
ZSTD_MT_BLOCK_SIZE = "4M"
NAME_RE = re.compile(r"[a-z][a-z0-9-]{1,63}")


def die(message: str) -> None:
    print(f"tool-packs: {message}", file=sys.stderr)
    sys.exit(1)


def tool_path(app: Path, name: str) -> Path:
    if not NAME_RE.fullmatch(name) or name not in KNOWN_TOOLS:
        die(f"{name!r} is not a tool bin/{MULTICALL} runs from a pack (known: {', '.join(sorted(KNOWN_TOOLS))})")
    path = app / "Contents" / "Resources" / "bin" / name
    if path.is_symlink() or not path.is_file():
        die(f"{path} is not a regular file")
    if not os.access(path, os.X_OK):
        die(f"{path} is not executable")
    return path


def tar_bytes(name: str, data: bytes) -> bytes:
    """A deterministic tar of one executable file."""
    buffer = io.BytesIO()
    with tarfile.open(fileobj=buffer, mode="w", format=tarfile.PAX_FORMAT) as tar:
        info = tarfile.TarInfo(name)
        info.mtime = 0
        info.uid = info.gid = 0
        info.uname = info.gname = ""
        info.type = tarfile.REGTYPE
        info.mode = 0o755
        info.size = len(data)
        tar.addfile(info, io.BytesIO(data))
    return buffer.getvalue()


ZSTD_MAGIC = b"\x28\xb5\x2f\xfd"
_ZSTD_BACKEND_LOCK = threading.Lock()
_ZSTD_BACKEND_INFO: tuple[str | None, str] | None = None


def _resolve_zstd_backend() -> tuple[str | None, str]:
    global _ZSTD_BACKEND_INFO
    cached = _ZSTD_BACKEND_INFO
    if cached is not None:
        return cached
    with _ZSTD_BACKEND_LOCK:
        if _ZSTD_BACKEND_INFO is not None:
            return _ZSTD_BACKEND_INFO
        cli = shutil.which("zstd") or next((p for p in ("/opt/homebrew/bin/zstd", "/usr/local/bin/zstd")
                                            if os.access(p, os.X_OK)), None)
        if cli:
            ver = subprocess.run([cli, "--version"], stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                                 text=True, check=False)
            ver_line = (ver.stdout or "").strip().splitlines()[0] if ver.returncode == 0 and (ver.stdout or "").strip() else cli
            info = (cli, f"cli:{ver_line}")
        else:
            info = (None, f"py:{sys.version_info[0]}.{sys.version_info[1]}.{sys.version_info[2]}")
        _ZSTD_BACKEND_INFO = info
        return info


def zstd_cache_dir() -> Path | None:
    """Content-addressed zstd -19 cache dir (disabled when CMUX_TOOL_PACKS_CACHE=0/off/false/none)."""
    raw = os.environ.get("CMUX_TOOL_PACKS_CACHE")
    if raw is not None:
        val = raw.strip()
        if not val or val.lower() in ("0", "off", "false", "none"):
            return None
        return Path(val)
    shared = os.environ.get("CI_SHARED_CACHE_DIR", "").strip() or os.environ.get("CMUX_CI_CACHE_DIR", "").strip()
    if shared:
        return Path(shared) / "tool-packs-zstd"
    if sys.platform == "darwin":
        return Path.home() / "Library" / "Caches" / "cmux-tool-packs-zstd"
    xdg = os.environ.get("XDG_CACHE_HOME", "").strip()
    return (Path(xdg) if xdg else Path.home() / ".cache") / "cmux-tool-packs-zstd"


def _zstd_cli_args(cli: str, payload_len: int) -> list[str]:
    if payload_len >= ZSTD_MT_MIN_BYTES:
        return [cli, f"-{ZSTD_LEVEL}", "-T0", f"-B{ZSTD_MT_BLOCK_SIZE}", "-q", "-c", "--no-progress"]
    return [cli, f"-{ZSTD_LEVEL}", "-q", "-c", "--no-progress"]


def zstd_compress(data: bytes) -> bytes:
    """zstd -19 (no --long: the decoder keeps its default window), with deterministic -T0 -B4M for >= 4 MiB."""
    cli, _ = _resolve_zstd_backend()
    if cli:
        cmd = _zstd_cli_args(cli, len(data))
        done = subprocess.run(cmd, input=data, stdout=subprocess.PIPE, check=False)
        if done.returncode != 0 and len(data) >= ZSTD_MT_MIN_BYTES:
            # Older zstd builds without multi-threading support fall back cleanly to single-threaded -19.
            done = subprocess.run([cli, f"-{ZSTD_LEVEL}", "-q", "-c", "--no-progress"], input=data,
                                  stdout=subprocess.PIPE, check=False)
        if done.returncode != 0:
            die(f"{cli} failed with status {done.returncode}")
        return done.stdout
    try:
        from compression import zstd  # Python 3.14+
    except ImportError:
        die("no zstd: install the zstd CLI (brew install zstd, apt-get install zstd) or run Python 3.14+")
    return zstd.compress(data, level=ZSTD_LEVEL)


def zstd_compress_cached(data: bytes, cache_dir: Path | None = None) -> tuple[bytes, bool]:
    """Content-addressed zstd -19 keyed by exact tar bytes SHA-256 + length + zstd backend version + level."""
    if cache_dir is None:
        return zstd_compress(data), False
    _, backend_id = _resolve_zstd_backend()
    tar_sha = hashlib.sha256(data).hexdigest()
    mt_tag = f"mt-B{ZSTD_MT_BLOCK_SIZE}" if len(data) >= ZSTD_MT_MIN_BYTES else "st"
    key = hashlib.sha256(f"v2\0{backend_id}\0{ZSTD_LEVEL}\0{mt_tag}\0{tar_sha}\0{len(data)}".encode("utf-8")).hexdigest()
    entry = cache_dir / key[:2] / f"{key}.tar.zst"
    try:
        cached = entry.read_bytes()
        if len(cached) >= len(ZSTD_MAGIC) and cached.startswith(ZSTD_MAGIC):
            return cached, True
    except OSError:
        pass
    compressed = zstd_compress(data)
    tmp = entry.parent / f".{key}.{os.getpid()}.{threading.get_ident()}.tmp"
    try:
        entry.parent.mkdir(parents=True, exist_ok=True)
        tmp.write_bytes(compressed)
        os.replace(tmp, entry)
    except OSError:
        try:
            tmp.unlink(missing_ok=True)
        except OSError:
            pass
    return compressed, False


def _pack_one_tool(name: str, path: Path, cache_dir: Path | None) -> tuple[bytes, bytes, str, str, float, bool]:
    started = time.monotonic()
    data = path.read_bytes()
    file_sha = hashlib.sha256(data).hexdigest()
    pack, hit = zstd_compress_cached(tar_bytes(name, data), cache_dir)
    pack_sha = hashlib.sha256(pack).hexdigest()
    return data, pack, file_sha, pack_sha, time.monotonic() - started, hit


def mb(size: int) -> str:
    return f"{size / 1_000_000:.2f} MB"


def check_base_url(url: str) -> str:
    if not (url.startswith("https://") or re.match(r"http://(localhost|127\.0\.0\.1)(:\d+)?(/|$)", url)):
        die(f"--base-url must be https (or http to localhost for tests): {url!r}")
    return url.rstrip("/")


def measure(args) -> None:
    app = Path(args.app)
    cache_dir = zstd_cache_dir()
    total = packed_total = 0
    for name in args.tool:
        data = tool_path(app, name).read_bytes()
        packed = len(zstd_compress_cached(tar_bytes(name, data), cache_dir)[0])
        print(f"{name}: {len(data)} bytes installed ({mb(len(data))}), pack {packed} bytes ({mb(packed)})")
        total += len(data)
        packed_total += packed
    print(f"{len(args.tool)} tools: {mb(total)} removed from the app, {mb(packed_total)} of packs")


def split(args) -> None:
    app = Path(args.app)
    out = Path(args.out)
    base_url = check_base_url(args.base_url)
    resources = app / "Contents" / "Resources"
    app_pin = resources / PIN_NAME
    if app_pin.exists():
        die(f"{app_pin} exists: this app was split already")
    multicall = resources / "bin" / MULTICALL
    if multicall.is_symlink() or not multicall.is_file():
        die(f"{multicall} is not a regular file: a split tool is a link to it")
    if out.exists() and any(out.iterdir()):
        die(f"{out} is not empty")
    work_items = [(name, tool_path(app, name)) for name in args.tool]
    out.mkdir(parents=True, exist_ok=True)
    cache_dir = zstd_cache_dir()
    if work_items:
        _resolve_zstd_backend()
    if len(work_items) > 1:
        with ThreadPoolExecutor(max_workers=min(len(work_items), max(1, os.cpu_count() or 2))) as pool:
            futures = [(name, path, pool.submit(_pack_one_tool, name, path, cache_dir))
                       for name, path in work_items]
            packed_results = [(name, path, fut.result()) for name, path, fut in futures]
    else:
        packed_results = [(name, path, _pack_one_tool(name, path, cache_dir))
                          for name, path in work_items]
    tools = {}
    removed = 0
    for name, path, (data, pack, file_sha, sha, elapsed, hit) in packed_results:
        (out / f"{name}.tar.zst").write_bytes(pack)
        tools[name] = {"file_sha256": file_sha, "file_size": len(data),
                       "sha256": sha, "size": len(pack), "url": f"{base_url}/{sha}/{name}.tar.zst"}
        path.unlink()
        os.symlink(MULTICALL, path)
        removed += len(data)
        note = " (cached)" if hit else ""
        print(f"==> {name}: {len(data)} bytes moved, pack {len(pack)} bytes ({sha[:12]}); "
              f"zstd {elapsed:.3f}s{note}; bin/{name} -> {MULTICALL}")
    pin = json.dumps({"version": 1, "tools": tools}, indent=2, sort_keys=True) + "\n"
    (out / PIN_NAME).write_text(pin)
    app_pin.write_text(pin)
    packed = sum(t["size"] for t in tools.values())
    print(f"==> {len(tools)} tool packs: {removed} bytes ({mb(removed)}) removed from the app, "
          f"{packed} bytes ({mb(packed)}) of packs; pin {app_pin}")


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    sub = parser.add_subparsers(dest="command", required=True)
    s = sub.add_parser("split")
    s.add_argument("app")
    s.add_argument("out")
    s.add_argument("--base-url", required=True)
    s.add_argument("--tool", nargs="+", default=DEFAULT_TOOLS, metavar="NAME")
    s.set_defaults(run=split)
    m = sub.add_parser("measure")
    m.add_argument("app")
    m.add_argument("--tool", nargs="+", default=DEFAULT_TOOLS, metavar="NAME")
    m.set_defaults(run=measure)
    args = parser.parse_args()
    args.run(args)


if __name__ == "__main__":
    main()
