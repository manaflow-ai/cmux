#!/usr/bin/env python3
"""Measure: wire bytes, compress CPU and decode time of a published Linux cmux-tui build per zstd level.

The curve behind ZSTD_WIRE_LEVEL / ZSTD_WIRE_WINDOW_LOG in scripts/ci/publish-cmux-tui-tree.py: each Linux
binary of a tree also goes up as `<name>.zst`, which cmux-remote's ssh_artifacts downloads and decodes first.
Downloads the build from files.cmux.com (the commit in scripts/cmux-next/cmux-tui.pin by default), compresses it
at each level (single-threaded, so the CPU figure is the publisher's worst case), decodes it --repeat times,
and checks that the decode matches the raw SHA-256. `--load N` runs N busy processes during the decode, the
duress number. Needs the `zstandard` module (`uv run --with zstandard`).

Run: uv run --with zstandard python3 -I scripts/measure/linux-binary-zstd.py [--commit SHA]
     [--name cmux-tui-x86_64-unknown-linux-musl] [--levels 3:23,12:27,19:23,19:27,22:27] [--load 0] [--json]
     (or: cmux-ci test -- uv run --with zstandard python3 -I scripts/measure/linux-binary-zstd.py)
"""
from __future__ import annotations

import argparse
import hashlib
import io
import json
import multiprocessing
from pathlib import Path
import sys
import tempfile
import time
import urllib.request

BASE = "https://files.cmux.com/cmux-tui"
PIN = Path(__file__).resolve().parents[1] / "cmux-next" / "cmux-tui.pin"


def _pinned_commit() -> str:
    for line in PIN.read_text().splitlines():
        if line.startswith("commit="):
            return line.split("=", 1)[1].strip()
    raise SystemExit(f"no commit= in {PIN}")


def _spin(stop) -> None:
    while not stop.is_set():
        sum(range(10_000))


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--commit", default=None)
    parser.add_argument("--name", action="append", default=None)
    parser.add_argument("--levels", default="3:23,12:27,19:23,19:27,22:27", help="level:window_log,...")
    parser.add_argument("--repeat", type=int, default=3)
    parser.add_argument("--load", type=int, default=0, help="busy processes during the decode")
    parser.add_argument("--json", action="store_true")
    args = parser.parse_args(argv)
    import zstandard

    commit = args.commit or _pinned_commit()
    names = args.name or ["cmux-tui-x86_64-unknown-linux-musl", "cmux-tui-app-host-x86_64-unknown-linux-musl"]
    rows = []
    with tempfile.TemporaryDirectory(prefix="linux-binary-zstd-") as temporary:
        for name in names:
            path = Path(temporary) / name
            # files.cmux.com refuses urllib's default User-Agent (403).
            request = urllib.request.Request(f"{BASE}/{commit}/{name}", headers={"User-Agent": "cmux-measure"})
            with urllib.request.urlopen(request, timeout=300) as response:
                path.write_bytes(response.read())
            raw = path.read_bytes()
            digest = hashlib.sha256(raw).digest()
            for spec in args.levels.split(","):
                level, window_log = (int(part) for part in spec.split(":"))
                params = zstandard.ZstdCompressionParameters.from_level(
                    level, window_log=window_log, enable_ldm=window_log > 23)
                started = time.process_time()
                compressed = zstandard.ZstdCompressor(compression_params=params).compress(raw)
                cpu = time.process_time() - started
                stop = multiprocessing.Event()
                spinners = [multiprocessing.Process(target=_spin, args=(stop,)) for _ in range(args.load)]
                for spinner in spinners:
                    spinner.start()
                best = float("inf")
                try:
                    for _ in range(args.repeat):
                        started = time.perf_counter()
                        reader = zstandard.ZstdDecompressor(max_window_size=1 << 31).stream_reader(
                            io.BytesIO(compressed))
                        hasher = hashlib.sha256()
                        while chunk := reader.read(1 << 20):
                            hasher.update(chunk)
                        best = min(best, time.perf_counter() - started)
                finally:
                    stop.set()
                    for spinner in spinners:
                        spinner.join()
                if hasher.digest() != digest:
                    raise SystemExit(f"{name} level {level}: the decode does not match the raw SHA-256")
                rows.append({"name": name, "commit": commit, "level": level, "window_log": window_log,
                             "raw": len(raw), "zst": len(compressed), "ratio": round(len(compressed) / len(raw), 3),
                             "compress_cpu_s": round(cpu, 1), "decode_sha_ms": round(best * 1000),
                             "load": args.load})
    if args.json:
        print(json.dumps(rows, indent=1))
    else:
        for row in rows:
            print(f"{row['name']} L{row['level']} w{row['window_log']}: {row['raw']} -> {row['zst']} bytes "
                  f"({row['ratio']}), compress {row['compress_cpu_s']} s CPU, decode+sha256 "
                  f"{row['decode_sha_ms']} ms (load {row['load']})")
    return 0


if __name__ == "__main__":
    sys.exit(main())
