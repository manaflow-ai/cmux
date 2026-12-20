#!/usr/bin/env python3
"""Content-addressed R2 cache for the universal release Ghostty CLI helper.

Subcommands:
  key      Print the content-addressed helper key for a commit.
  inputs   Emit a candidate-bound input manifest from the pinned picker checkout.
  probe    Check R2 on Linux before scheduling a macOS build; writes GITHUB_OUTPUT.
           Never fails a release: any miss, corrupt manifest, or network error writes hit=false.
  download Download and verify the universal helper from R2 on a probe hit (fail-closed).
  publish  Upload a freshly built universal helper (binary first, manifest last, write-once) to R2.
"""
from __future__ import annotations

import argparse
import hashlib
import json
import os
import re
import struct
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.request
from pathlib import Path

DEFAULT_BASE_URL = "https://files.cmux.com/ghostty-cli-helper"
KEY_PREFIX = "ghostty-cli-helper/v1"
SCHEMA_KEY = "ghostty-cli-helper-release-v1"
MANIFEST_SCHEMA = 1
INPUT_FILES = ("scripts/build-ghostty-cli-helper.sh", "scripts/ghostty-zig-version.sh")
EXPECTED_ARCHS = ("arm64", "x86_64")
EXPECTED_FORMAT = "unstripped"
MAX_BYTES = 128 << 20
MAX_MANIFEST_BYTES = 64 << 10
SHA40_RE = re.compile(r"^[0-9a-f]{40}$")
SHA64_RE = re.compile(r"^[0-9a-f]{64}$")
CPU_TYPES = {0x0100000C: "arm64", 0x01000007: "x86_64"}


def input_key(sha: str = "HEAD", cwd: str | None = None) -> tuple[str, str]:
    """Return (sha256_key, ghostty_gitlink_sha) for the universal helper inputs at `sha`."""
    return _key_from_inputs(_git_inputs(sha, cwd))


def _git_inputs(sha: str, cwd: str | None = None) -> dict[str, str]:
    paths = ("ghostty", *INPUT_FILES)
    res = subprocess.run(
        ["git", "ls-tree", "-z", sha, "--", *paths],
        cwd=cwd,
        capture_output=True,
        text=True,
        timeout=30,
        check=False,
    )
    if res.returncode != 0:
        raise RuntimeError(f"git ls-tree failed for {sha}: {res.stderr.strip()}")
    entries: dict[str, tuple[str, str]] = {}
    for item in res.stdout.split("\0"):
        if not item:
            continue
        meta, _, path = item.partition("\t")
        parts = meta.split(" ")
        if len(parts) != 3:
            continue
        _mode, kind, oid = parts
        entries[path] = (kind, oid)

    ghostty = entries.get("ghostty")
    if not ghostty or ghostty[0] != "commit" or not SHA40_RE.fullmatch(ghostty[1]):
        raise RuntimeError(f"ghostty submodule gitlink missing at {sha}")
    inputs = {"ghostty": ghostty[1]}
    for path in INPUT_FILES:
        blob = entries.get(path)
        if not blob or blob[0] != "blob" or not SHA40_RE.fullmatch(blob[1]):
            raise RuntimeError(f"{path} blob missing at {sha}")
        inputs[path] = blob[1]
    return inputs


def _key_from_inputs(inputs: dict[str, str]) -> tuple[str, str]:
    paths = ("ghostty", *INPUT_FILES)
    if not isinstance(inputs, dict) or set(inputs) != set(paths) or not all(
        isinstance(oid, str) and SHA40_RE.fullmatch(oid) for oid in inputs.values()
    ):
        raise ValueError("invalid helper inputs")
    lines = [SCHEMA_KEY, *(f"{path}={inputs[path]}" for path in paths)]
    lines.append(f"archs={' '.join(EXPECTED_ARCHS)}")
    lines.append(f"format={EXPECTED_FORMAT}")
    digest = hashlib.sha256("\n".join(lines).encode("utf-8")).hexdigest()
    return digest, inputs["ghostty"]


def _input_manifest(sha: str, inputs: dict[str, str]) -> dict:
    if not SHA40_RE.fullmatch(sha):
        raise ValueError("expected full candidate SHA")
    key, _ = _key_from_inputs(inputs)
    return {"schema": SCHEMA_KEY, "candidate": sha, "inputs": inputs, "key": key}


def cmd_inputs(args: argparse.Namespace) -> int:
    print(json.dumps(_input_manifest(args.sha, _git_inputs(args.sha)), separators=(",", ":")))
    return 0


def _verified_key(sha: str, raw: str) -> tuple[str, str]:
    # Only accept the same run's picker output. Never take inputs from R2 or dispatch.
    receipt = json.loads(raw)
    if not isinstance(receipt, dict) or receipt != _input_manifest(sha, receipt.get("inputs")):
        raise ValueError("invalid candidate input manifest")
    return receipt["key"], receipt["inputs"]["ghostty"]


def macho_archs(data: bytes) -> set[str]:
    """Return the set of Mach-O CPU architectures in `data`, or empty set if invalid."""
    if len(data) < 8:
        return set()
    if data[:4] == b"\xca\xfe\xba\xbe":
        count = struct.unpack(">I", data[4:8])[0]
        if count == 0 or count > 4 or len(data) < 8 + 20 * count:
            return set()
        types = [struct.unpack(">I", data[8 + 20 * i : 12 + 20 * i])[0] for i in range(count)]
    elif data[:4] == b"\xcf\xfa\xed\xfe":
        types = [struct.unpack("<I", data[4:8])[0]]
    else:
        return set()
    if any(cpu not in CPU_TYPES for cpu in types) or len(set(types)) != len(types):
        return set()
    return {CPU_TYPES[cpu] for cpu in types}


def _fetch_bytes(url: str, *, max_bytes: int, timeout: float, retries: int) -> tuple[int, bytes]:
    last_err: Exception | None = None
    for attempt in range(1, retries + 1):
        req = urllib.request.Request(url, headers={"User-Agent": "cmux-release-ghostty-r2/1"})
        try:
            with urllib.request.urlopen(req, timeout=timeout) as resp:
                status = getattr(resp, "status", 200)
                chunks: list[bytes] = []
                total = 0
                while True:
                    chunk = resp.read(1 << 20)
                    if not chunk:
                        break
                    total += len(chunk)
                    if total > max_bytes:
                        raise ValueError(f"response from {url} exceeded {max_bytes} bytes")
                    chunks.append(chunk)
                return status, b"".join(chunks)
        except urllib.error.HTTPError as exc:
            if exc.code == 404:
                return 404, b""
            last_err = exc
            if exc.code < 500 or attempt == retries:
                raise
        except (urllib.error.URLError, TimeoutError, OSError) as exc:
            last_err = exc
            if attempt == retries:
                raise
        time.sleep(min(attempt * 2, 5))
    assert last_err is not None
    raise last_err


def _write_outputs(values: dict[str, str]) -> None:
    out_path = os.environ.get("GITHUB_OUTPUT")
    if not out_path:
        return
    with open(out_path, "a", encoding="utf-8") as handle:
        for name, value in values.items():
            handle.write(f"{name}={value}\n")


def _validate_manifest(manifest: object, expected_key: str, expected_ghostty: str) -> tuple[str, str, int]:
    if not isinstance(manifest, dict):
        raise ValueError("manifest is not a JSON object")
    if manifest.get("schema") != MANIFEST_SCHEMA:
        raise ValueError(f"unexpected manifest schema: {manifest.get('schema')!r}")
    if manifest.get("key") != expected_key:
        raise ValueError("manifest key mismatch")
    if manifest.get("ghostty_commit") != expected_ghostty:
        raise ValueError("manifest ghostty_commit mismatch")
    if manifest.get("archs") != list(EXPECTED_ARCHS):
        raise ValueError(f"manifest archs mismatch: {manifest.get('archs')!r}")
    if manifest.get("format") != EXPECTED_FORMAT:
        raise ValueError(f"manifest format mismatch: {manifest.get('format')!r}")
    sha256 = manifest.get("sha256")
    binary = manifest.get("binary")
    size = manifest.get("size")
    if not isinstance(sha256, str) or not SHA64_RE.fullmatch(sha256):
        raise ValueError("invalid manifest sha256")
    if binary != f"ghostty-{sha256}":
        raise ValueError(f"unexpected manifest binary name: {binary!r}")
    if not isinstance(size, int) or isinstance(size, bool) or size <= 0 or size > MAX_BYTES:
        raise ValueError(f"invalid manifest size: {size!r}")
    return binary, sha256, size


def cmd_key(args: argparse.Namespace) -> int:
    key, _ghostty = input_key(args.sha)
    print(key)
    return 0


def cmd_probe(args: argparse.Namespace) -> int:
    base = (args.base_url or os.environ.get("CMUX_GHOSTTY_HELPER_R2_BASE") or DEFAULT_BASE_URL).rstrip("/")
    outputs = {"hit": "false", "key": "", "sha256": "", "binary_url": "", "manifest_url": ""}
    try:
        if args.input_manifest is None:
            key, ghostty_sha = input_key(args.sha)
        else:
            key, ghostty_sha = _verified_key(args.sha, args.input_manifest)
        outputs["key"] = key
        manifest_url = f"{base}/v1/{key}/manifest.json"
        status, raw = _fetch_bytes(manifest_url, max_bytes=MAX_MANIFEST_BYTES, timeout=15.0, retries=2)
        if status != 200:
            print(f"ghostty-cli-helper R2 miss for key {key} (HTTP {status})")
            _write_outputs(outputs)
            return 0
        manifest = json.loads(raw.decode("utf-8"))
        binary_name, sha256, size = _validate_manifest(manifest, key, ghostty_sha)
        binary_url = f"{base}/v1/{key}/{binary_name}"
        b_status, data = _fetch_bytes(binary_url, max_bytes=MAX_BYTES, timeout=30.0, retries=2)
        if b_status != 200:
            raise ValueError(f"binary fetch returned HTTP {b_status}")
        if len(data) != size:
            raise ValueError(f"binary size {len(data)} != manifest size {size}")
        actual_sha = hashlib.sha256(data).hexdigest()
        if actual_sha != sha256:
            raise ValueError(f"binary sha256 {actual_sha} != manifest sha256 {sha256}")
        found_archs = macho_archs(data)
        if found_archs != set(EXPECTED_ARCHS):
            raise ValueError(f"binary slices {sorted(found_archs)} != {list(EXPECTED_ARCHS)}")
        outputs.update(
            hit="true",
            sha256=sha256,
            binary_url=binary_url,
            manifest_url=manifest_url,
        )
        print(f"ghostty-cli-helper R2 HIT for key {key} ({len(data)} bytes, sha256={sha256[:12]})")
    except Exception as exc:  # noqa: BLE001  probe must never fail a release; fallback builds on macOS
        print(f"ghostty-cli-helper R2 miss (fallback to macOS build): {type(exc).__name__}: {exc}")
    _write_outputs(outputs)
    return 0


def cmd_download(args: argparse.Namespace) -> int:
    if not SHA64_RE.fullmatch(args.key):
        raise SystemExit(f"invalid --key: {args.key!r}")
    if not SHA64_RE.fullmatch(args.sha256):
        raise SystemExit(f"invalid --sha256: {args.sha256!r}")
    base = (args.base_url or os.environ.get("CMUX_GHOSTTY_HELPER_R2_BASE") or DEFAULT_BASE_URL).rstrip("/")
    expected_url = f"{base}/v1/{args.key}/ghostty-{args.sha256}"
    if args.url != expected_url:
        raise SystemExit(f"refusing unexpected helper URL {args.url!r} (expected {expected_url!r})")

    status, data = _fetch_bytes(args.url, max_bytes=MAX_BYTES, timeout=30.0, retries=3)
    if status != 200:
        raise SystemExit(f"failed to download Ghostty CLI helper from R2 (HTTP {status})")
    actual_sha = hashlib.sha256(data).hexdigest()
    if actual_sha != args.sha256:
        raise SystemExit(f"Ghostty CLI helper sha256 mismatch: got {actual_sha}, expected {args.sha256}")
    found_archs = macho_archs(data)
    if found_archs != set(EXPECTED_ARCHS):
        raise SystemExit(f"Ghostty CLI helper slices {sorted(found_archs)} != {list(EXPECTED_ARCHS)}")

    out = Path(args.out)
    out.parent.mkdir(parents=True, exist_ok=True)
    fd, tmp_name = tempfile.mkstemp(prefix=".ghostty-r2-", dir=str(out.parent))
    try:
        with os.fdopen(fd, "wb") as handle:
            handle.write(data)
        os.chmod(tmp_name, 0o755)
        os.replace(tmp_name, out)
    except Exception:
        try:
            os.unlink(tmp_name)
        except OSError:
            pass
        raise
    print(f"Downloaded verified universal Ghostty CLI helper from R2 ({len(data)} bytes, sha256={actual_sha[:12]})")
    return 0


def _upload_write_once(
    uploader: Path,
    *,
    endpoint_url: str,
    bucket: str,
    file_path: Path,
    r2_key: str,
    content_type: str,
) -> None:
    res = subprocess.run(
        [
            sys.executable,
            str(uploader),
            "--write-once",
            "--endpoint-url",
            endpoint_url,
            "--bucket",
            bucket,
            "--cache-control",
            "public, max-age=31536000, immutable",
            "--file",
            str(file_path),
            "--key",
            r2_key,
            "--content-type",
            content_type,
        ],
        capture_output=True,
        text=True,
        timeout=120,
        check=False,
    )
    if res.returncode == 0:
        return
    if res.returncode == 3:
        print(f"R2 key {r2_key} already published (write-once kept existing object)")
        return
    raise SystemExit(f"R2 upload failed for {r2_key} (exit {res.returncode}): {res.stdout}{res.stderr}")


def cmd_publish(args: argparse.Namespace) -> int:
    access_key = os.environ.get("AWS_ACCESS_KEY_ID", "").strip()
    secret_key = os.environ.get("AWS_SECRET_ACCESS_KEY", "").strip()
    endpoint = (args.endpoint_url or "").strip()
    if not access_key or not secret_key or not endpoint:
        print("Skipping Ghostty CLI helper R2 publish: R2 credentials or endpoint not configured")
        return 0

    binary_path = Path(args.binary)
    if not binary_path.is_file() or binary_path.is_symlink():
        raise SystemExit(f"helper binary missing or symlink: {binary_path}")
    data = binary_path.read_bytes()
    if not data or len(data) > MAX_BYTES:
        raise SystemExit(f"invalid helper binary size: {len(data)}")
    found_archs = macho_archs(data)
    if found_archs != set(EXPECTED_ARCHS):
        raise SystemExit(f"refusing to publish helper with slices {sorted(found_archs)} != {list(EXPECTED_ARCHS)}")

    key, ghostty_sha = input_key(args.sha)
    sha256 = hashlib.sha256(data).hexdigest()
    binary_name = f"ghostty-{sha256}"
    manifest = {
        "schema": MANIFEST_SCHEMA,
        "key": key,
        "ghostty_commit": ghostty_sha,
        "archs": list(EXPECTED_ARCHS),
        "format": EXPECTED_FORMAT,
        "binary": binary_name,
        "sha256": sha256,
        "size": len(data),
        "source_commit": args.sha,
        "run_id": os.environ.get("GITHUB_RUN_ID", ""),
    }

    uploader = Path(args.uploader)
    if not uploader.is_file():
        raise SystemExit(f"R2 uploader script not found: {uploader}")

    # Upload binary first, then manifest last so readers never see a manifest without its binary.
    _upload_write_once(
        uploader,
        endpoint_url=endpoint,
        bucket=args.bucket,
        file_path=binary_path,
        r2_key=f"{KEY_PREFIX}/{key}/{binary_name}",
        content_type="application/octet-stream",
    )
    with tempfile.TemporaryDirectory() as tmp:
        manifest_path = Path(tmp) / "manifest.json"
        manifest_path.write_text(json.dumps(manifest, sort_keys=True, indent=2) + "\n", encoding="utf-8")
        _upload_write_once(
            uploader,
            endpoint_url=endpoint,
            bucket=args.bucket,
            file_path=manifest_path,
            r2_key=f"{KEY_PREFIX}/{key}/manifest.json",
            content_type="application/json",
        )
    print(f"Published universal Ghostty CLI helper to R2 ({KEY_PREFIX}/{key}, sha256={sha256[:12]})")
    return 0


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    sub = parser.add_subparsers(dest="command", required=True)

    p_key = sub.add_parser("key")
    p_key.add_argument("--sha", default="HEAD")
    p_key.set_defaults(func=cmd_key)

    p_inputs = sub.add_parser("inputs")
    p_inputs.add_argument("--sha", required=True)
    p_inputs.set_defaults(func=cmd_inputs)

    p_probe = sub.add_parser("probe")
    p_probe.add_argument("--input-manifest")
    p_probe.add_argument("--sha", default="HEAD")
    p_probe.add_argument("--base-url", default="")
    p_probe.set_defaults(func=cmd_probe)

    p_dl = sub.add_parser("download")
    p_dl.add_argument("--key", required=True)
    p_dl.add_argument("--sha256", required=True)
    p_dl.add_argument("--url", required=True)
    p_dl.add_argument("--out", required=True)
    p_dl.add_argument("--base-url", default="")
    p_dl.set_defaults(func=cmd_download)

    p_pub = sub.add_parser("publish")
    p_pub.add_argument("--binary", required=True)
    p_pub.add_argument("--sha", required=True)
    p_pub.add_argument("--endpoint-url", default="")
    p_pub.add_argument("--bucket", default="cmux-binaries")
    p_pub.add_argument("--uploader", default="scripts/ci/upload-r2-object.py")
    p_pub.set_defaults(func=cmd_publish)

    args = parser.parse_args(argv)
    return args.func(args)


if __name__ == "__main__":
    sys.exit(main())
