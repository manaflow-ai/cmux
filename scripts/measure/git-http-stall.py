#!/usr/bin/env python3
"""Measure a Git HTTP advertisement that sends headers, then stalls.

Run on Linux: nice -n 19 python3 scripts/measure/git-http-stall.py
  --module-file MODULE.py --source-sha FULL_SHA --expect abort
cmux-ci run --os linux --measurement --script scripts/measure/git-http-stall.py --ref SHA
  -- --module-file MODULE.py --source-sha FULL_SHA --expect abort

MODULE must expose control_git(repository, *arguments, timeout=seconds).
Use --dependency-dir for its imports and --expect deadline for an unguarded base.
This measures the supplied module, not an installed application. Receipts bind its
bytes and the supplied source identity; import with cmux-bench git-http-stall.
"""
from __future__ import annotations

import argparse
import hashlib
import http.server
import importlib.util
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import threading
import time


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--module-file", type=Path, required=True)
    parser.add_argument("--dependency-dir", type=Path, action="append", default=[])
    parser.add_argument("--source-sha", required=True)
    parser.add_argument("--expect", choices=("abort", "deadline"), required=True)
    args = parser.parse_args()
    if not re.fullmatch(r"[0-9a-f]{40}", args.source_sha):
        parser.error("--source-sha requires the full commit")
    path = args.module_file.resolve()
    sys.path[:0] = [str(path.parent), *(str(p.resolve()) for p in args.dependency_dir)]
    spec = importlib.util.spec_from_file_location("measured_git_transport", path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    stop = threading.Event()
    requests = []

    class Handler(http.server.BaseHTTPRequestHandler):
        def do_GET(self):
            requests.append(self.path)
            self.send_response(200)
            self.send_header("Content-Type", "application/x-git-upload-pack-advertisement")
            self.send_header("Content-Length", "1024")
            self.end_headers()
            self.wfile.flush()
            stop.wait(80)

        def log_message(self, *_):
            pass

    server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    server.daemon_threads = True
    thread = threading.Thread(target=server.serve_forever, daemon=True)
    thread.start()
    receipt = {"source_sha": args.source_sha,
               "module_sha256": hashlib.sha256(path.read_bytes()).hexdigest(),
               "wall_seconds": 75, "expected": args.expect}
    # Child-process scope: prove that the module replaces an inherited disabled abort.
    os.environ.update(GIT_HTTP_LOW_SPEED_LIMIT="1000", GIT_HTTP_LOW_SPEED_TIME="0",
                      GIT_TERMINAL_PROMPT="0", LC_ALL="C")
    try:
        with tempfile.TemporaryDirectory(prefix="git-http-stall-") as temporary:
            repository = Path(temporary) / "repo.git"
            subprocess.run(["nice", "-n", "19", "git", "init", "--bare", "-q", str(repository)],
                           check=True, timeout=15)
            started = time.monotonic()
            try:
                result = module.control_git(
                    repository, "ls-remote", f"http://127.0.0.1:{server.server_port}/repo.git", timeout=75)
                receipt.update(outcome="git_exit", returncode=result.returncode,
                               low_speed_abort="Operation too slow" in result.stderr
                               and "1 bytes/sec" in result.stderr and "60 seconds" in result.stderr)
            except subprocess.TimeoutExpired:
                receipt.update(outcome="outer_deadline", low_speed_abort=False)
            receipt["seconds"] = round(time.monotonic() - started, 3)
    finally:
        stop.set()
        server.shutdown()
        server.server_close()
        thread.join(timeout=2)
    receipt["requests"] = len(requests)
    receipt["valid"] = bool(requests) and (
        receipt["outcome"] == "outer_deadline" if args.expect == "deadline" else
        receipt["outcome"] == "git_exit" and receipt["returncode"] != 0 and receipt["low_speed_abort"])
    print(json.dumps(receipt, sort_keys=True))
    return 0 if receipt["valid"] else 1


if __name__ == "__main__":
    raise SystemExit(main())
