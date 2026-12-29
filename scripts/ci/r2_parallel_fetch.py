#!/usr/bin/env python3
"""Bounded parallel HTTP Range downloader for large R2 cache objects.

Used by scripts/ci/r2-cache.sh for large /objects/ archives (default >= 64 MiB),
matching multipart save's 6-way parallelism against per-stream R2 egress caps.
Exits 0 only when the full object has been written to DEST with verified byte
count and matching ETag; exits non-zero (removing DEST) on any miss, small
object, missing Accept-Ranges: bytes, HTTP 412, or transport error so the
caller falls back cleanly to single-stream curl.
"""

import concurrent.futures
import os
import signal
import subprocess
import sys
import threading


def _kill_proc_group(proc: subprocess.Popen) -> None:
    try:
        os.killpg(proc.pid, signal.SIGKILL)
    except OSError:
        try:
            proc.kill()
        except OSError:
            pass
    try:
        proc.wait(timeout=5)
    except Exception:
        pass


def main(argv: list) -> int:
    if len(argv) != 7:
        return 2
    _, url, dest, parts_s, min_s, chunk_s, stall_s = argv
    try:
        max_workers = max(2, min(int(parts_s), 16))
        min_bytes = max(1, int(min_s))
        chunk_bytes = max(65536, int(chunk_s))
        stall_sec = str(max(1, int(stall_s)))
    except ValueError:
        return 1

    head = subprocess.run(
        [
            "curl", "--fail", "--silent", "--location", "--head",
            "--connect-timeout", "10", "--max-time", "20", url,
        ],
        stdout=subprocess.PIPE,
        stderr=subprocess.DEVNULL,
        text=True,
        start_new_session=True,
        check=False,
    )
    if head.returncode != 0:
        return 1

    # Parse only the final HTTP response block (after any 3xx redirect).
    blocks = [
        b for b in head.stdout.replace("\r\n", "\n").split("\n\n")
        if b.strip().startswith("HTTP/")
    ]
    if not blocks:
        return 1
    headers = {}
    for line in blocks[-1].splitlines()[1:]:
        if ":" in line:
            k, v = line.split(":", 1)
            headers[k.strip().lower()] = v.strip()

    if "bytes" not in headers.get("accept-ranges", "").lower():
        return 1
    try:
        total = int(headers.get("content-length", "0"))
    except ValueError:
        return 1
    if total < min_bytes:
        return 1

    etag = headers.get("etag", "")
    step = min(chunk_bytes, max(65536, (total + max_workers - 1) // max_workers))
    ranges = []
    offset = 0
    while offset < total:
        end = min(offset + step - 1, total - 1)
        ranges.append((offset, end))
        offset = end + 1
    if len(ranges) < 2:
        return 1

    cancel = threading.Event()
    active_lock = threading.Lock()
    active_procs = set()

    def _on_signal(signum: int, _frame: object) -> None:
        cancel.set()
        with active_lock:
            procs = list(active_procs)
        for p in procs:
            _kill_proc_group(p)

    signal.signal(signal.SIGTERM, _on_signal)
    signal.signal(signal.SIGINT, _on_signal)

    fd = os.open(dest, os.O_CREAT | os.O_TRUNC | os.O_RDWR, 0o644)
    try:
        os.ftruncate(fd, total)

        def fetch_range(start: int, end: int) -> int:
            if cancel.is_set():
                raise RuntimeError("cancelled")
            expected = end - start + 1
            cmd = [
                "curl", "--fail", "--silent", "--show-error", "--location",
                "--retry", "3", "--retry-delay", "2",
                "--speed-limit", "262144", "--speed-time", stall_sec,
                "--connect-timeout", "15", "--max-time", "300",
                "--range", f"{start}-{end}",
            ]
            if etag:
                cmd.extend(["-H", f"If-Match: {etag}"])
            cmd.append(url)
            proc = subprocess.Popen(
                cmd,
                stdin=subprocess.DEVNULL,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                start_new_session=True,
            )
            with active_lock:
                active_procs.add(proc)
            written = 0
            try:
                assert proc.stdout is not None
                while True:
                    if cancel.is_set():
                        raise RuntimeError("cancelled")
                    buf = proc.stdout.read(262144)
                    if not buf:
                        break
                    if written + len(buf) > expected:
                        raise RuntimeError("range overflow")
                    os.pwrite(fd, buf, start + written)
                    written += len(buf)
                rc = proc.wait(timeout=15)
                if rc != 0 or written != expected:
                    raise RuntimeError(f"range {start}-{end} rc={rc} written={written}/{expected}")
                return written
            except BaseException:
                cancel.set()
                _kill_proc_group(proc)
                raise
            finally:
                with active_lock:
                    active_procs.discard(proc)

        with concurrent.futures.ThreadPoolExecutor(
            max_workers=min(max_workers, len(ranges))
        ) as pool:
            futs = [pool.submit(fetch_range, s, e) for s, e in ranges]
            done_bytes = 0
            for fut in concurrent.futures.as_completed(futs):
                try:
                    done_bytes += fut.result()
                except Exception:
                    cancel.set()
                    raise
            if done_bytes != total:
                raise RuntimeError(f"short parallel download {done_bytes}/{total}")
    except BaseException:
        try:
            os.close(fd)
        except OSError:
            pass
        try:
            os.unlink(dest)
        except OSError:
            pass
        return 1
    os.close(fd)
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))
