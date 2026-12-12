#!/usr/bin/env python3
"""Validate the optional installed execution adapter's public receipt contract."""
from __future__ import annotations

import json
import math
import os
from pathlib import Path
import secrets
import stat
import sys
import tempfile


def outside(path, root):
    return path != root and root not in path.parents


def main(args):
    operation, *args = args
    if operation == "output-identity":
        path = Path(args[0])
        def identity(info):
            return [info.st_dev, info.st_ino, info.st_mode, info.st_ctime_ns, info.st_mtime_ns]
        try:
            entry = path.lstat()
        except FileNotFoundError:
            print("missing")
            return 0
        target = None
        if stat.S_ISLNK(entry.st_mode):
            try:
                target = identity(path.stat())
            except FileNotFoundError:
                target = "missing"
        print(json.dumps([identity(entry), target]))
        return 0
    if operation == "capabilities":
        value = json.loads(args[0])
        if (not isinstance(value, dict) or type(value.get("protocol")) is not int
                or value["protocol"] != 2 or value.get("receipt") != "execution-v1"
                or not isinstance(value.get("operations"), list) or "run" not in value["operations"]):
            return 1
        return 0
    if operation == "prepare":
        source, output = map(Path, args[:2])
        timeout = float(args[2])
        if not source.is_absolute() or not output.is_absolute() or not math.isfinite(timeout) or timeout <= 0:
            return 1
        roots = (source.resolve(), output.resolve())
        candidates = (os.environ.get("RUNNER_TEMP"), os.environ.get("TMPDIR"), tempfile.gettempdir(), "/tmp")
        for candidate in candidates:
            if not candidate:
                continue
            base = Path(candidate).resolve()
            if not base.is_dir() or not all(outside(base, root) for root in roots):
                continue
            invocation = secrets.token_hex(16)
            try:
                directory = Path(tempfile.mkdtemp(prefix="cmux-compile-execution-", dir=base))
            except OSError:
                continue
            try:
                for name in ("ticket", "receipt"):
                    with (directory / name).open("xb"):
                        pass
            except BaseException:
                for name in ("ticket", "receipt"):
                    (directory / name).unlink(missing_ok=True)
                directory.rmdir()
                raise
            print(invocation + "\n" + str(directory))
            return 0
        return 1
    if operation == "receipt":
        path, invocation, status, output, required = args
        info = Path(path).lstat()
        if not stat.S_ISREG(info.st_mode) or info.st_size > 65536:
            return 1
        record = json.loads(Path(path).read_bytes())
        status = int(status)
        if (not isinstance(record, dict) or type(record.get("protocol")) is not int
                or record["protocol"] != 2 or record.get("invocation_id") != invocation):
            return 1
        if (record.get("state") == "unavailable" and record.get("producer_started") is False
                and type(record.get("exit_code")) is int and record["exit_code"] == status == 125):
            print("fallback")
            return 0
        if (record.get("state") != "complete" or type(record.get("exit_code")) is not int
                or not 0 <= record["exit_code"] <= 255 or record["exit_code"] != status):
            return 1
        if record.get("outcome") == "hit":
            products = Path(output)
            if (record.get("producer_started") is not False or status != 0
                    or record.get("producer_exit") is not None or not (products / required).exists()
                    or not any(products.iterdir())):
                return 1
        elif record.get("outcome") == "producer":
            if (record.get("producer_started") is not True or type(record.get("producer_exit")) is not int
                    or record["producer_exit"] != status):
                return 1
        else:
            return 1
        print("complete")
        return 0
    return 1


if __name__ == "__main__":
    try:
        sys.exit(main(sys.argv[1:]))
    except (OSError, ValueError, TypeError, KeyError):
        sys.exit(1)
