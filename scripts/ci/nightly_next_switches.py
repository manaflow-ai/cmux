#!/usr/bin/env python3
"""Live publish switches for nightly-next, read from R2 before GitHub Actions variables.

RFD 0265 (GitHub Zero, step 3c): the nightly-next publish critical path must not
depend on api.github.com to read NIGHTLY_NEXT_WRITER or NIGHTLY_NEXT_DEV_RING.
An optional JSON document in the nightly-next R2 bucket,
`<NIGHTLY_NEXT_R2_PREFIX>config/switches.json` (e.g. `nightly-next/config/switches.json`),
carries the live values:

    {"writer": "mac", "dev_ring": "off"}

Usage:
    python3 scripts/ci/nightly_next_switches.py read <writer|dev_ring>

Exit codes:
    0   switch value found in R2 (printed trimmed to stdout)
    3   R2 env unconfigured, object absent (HTTP 404), or field absent/null
        (caller falls back to the GitHub Actions variable)
    1   guard refusal, malformed JSON/field, or non-404 R2 error after retries
"""
from __future__ import annotations

import argparse
import datetime as dt
import importlib.util
import json
import os
from pathlib import Path
import subprocess
import sys
import time
import urllib.error

HERE = Path(__file__).resolve().parent
UPLOADER = HERE / "upload-r2-object.py"
GUARD = HERE / "nightly-next-guard.py"
UNSET = 3
SWITCH_NAMES = ("writer", "dev_ring")


def _uploader_module():
    spec = importlib.util.spec_from_file_location("upload_r2_object", UPLOADER)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def _r2_config() -> tuple[str, str, str] | None:
    endpoint = os.environ.get("R2_ENDPOINT", "").strip()
    bucket = os.environ.get("NIGHTLY_NEXT_R2_BUCKET", "").strip()
    access = os.environ.get("AWS_ACCESS_KEY_ID", "").strip()
    secret = os.environ.get("AWS_SECRET_ACCESS_KEY", "").strip()
    if not (endpoint and bucket and access and secret) or endpoint.startswith("https://."):
        return None
    key = os.environ.get("NIGHTLY_NEXT_SWITCHES_KEY", "").strip()
    if not key:
        key = os.environ.get("NIGHTLY_NEXT_R2_PREFIX", "") + "config/switches.json"
    return endpoint, bucket, key


def _backoff_seconds() -> list[float]:
    raw = os.environ.get("NIGHTLY_NEXT_SWITCHES_BACKOFF_SECONDS", "2 5 10").split()
    return [float(x) for x in raw]


def read_switches(endpoint: str, bucket: str, key: str) -> bytes | None:
    try:
        guard = subprocess.run(
            [sys.executable, str(GUARD), "r2-key", bucket, key],
            capture_output=True, text=True, timeout=30,
        )
    except subprocess.TimeoutExpired as error:
        raise RuntimeError(f"nightly-next-guard timed out checking {bucket}/{key}") from error
    if guard.returncode != 0:
        raise RuntimeError(guard.stderr.strip() or f"nightly-next-guard refused {bucket}/{key}")
    module = _uploader_module()
    args = argparse.Namespace(
        endpoint_url=endpoint,
        bucket=bucket,
        key=key,
        cache_control="no-cache, no-store, must-revalidate",
        content_type="application/json",
    )
    delays: list[float | None] = [*_backoff_seconds(), None]
    last_error = "unknown error"
    for delay in delays:
        amz_date = dt.datetime.now(dt.timezone.utc).strftime("%Y%m%dT%H%M%SZ")
        request = module._build_signed_request(args, b"", amz_date, method="GET")
        try:
            with module._open_signed_request(request, timeout=30) as response:
                return response.read()
        except urllib.error.HTTPError as error:
            if error.code == 404:
                return None
            last_error = f"HTTP {error.code} {error.reason}"
            if delay is None or error.code in (400, 401, 403):
                break
        except (urllib.error.URLError, OSError, TimeoutError) as error:
            last_error = str(error)
            if delay is None:
                break
        time.sleep(delay)
    raise RuntimeError(f"s3://{bucket}/{key}: {last_error}")


def parse_switch(raw: bytes, name: str) -> str | None:
    try:
        doc = json.loads(raw.decode("utf-8"))
    except (UnicodeDecodeError, json.JSONDecodeError) as error:
        raise ValueError(f"switches.json is not valid JSON: {error}") from error
    if not isinstance(doc, dict):
        raise ValueError("switches.json must be a JSON object")
    if name not in doc or doc[name] is None:
        return None
    value = doc[name]
    if not isinstance(value, str):
        raise ValueError(f"switches.json field {name!r} must be a string, got {type(value).__name__}")
    return value.strip()


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = parser.add_subparsers(dest="command", required=True)
    read_cmd = sub.add_parser("read")
    read_cmd.add_argument("name", choices=SWITCH_NAMES)
    args = parser.parse_args(argv)

    cfg = _r2_config()
    if cfg is None:
        return UNSET
    endpoint, bucket, key = cfg
    try:
        raw = read_switches(endpoint, bucket, key)
    except Exception as error:  # noqa: BLE001
        print(f"nightly_next_switches: {error}", file=sys.stderr)
        return 1
    if raw is None:
        return UNSET
    try:
        value = parse_switch(raw, args.name)
    except ValueError as error:
        print(f"nightly_next_switches: {error}", file=sys.stderr)
        return 1
    if value is None:
        return UNSET
    print(value)
    return 0


if __name__ == "__main__":
    sys.exit(main())
