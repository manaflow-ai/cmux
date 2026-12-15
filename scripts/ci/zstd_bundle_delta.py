#!/usr/bin/env python3
"""Deterministic zstd --patch-from binary delta packing and verified round-trip apply for app bundles.

Consecutive nightly-next unsigned app handoffs share >90% of their bytes (the ~270 MB Chromium
framework, bundled helpers, webviews, and unchanged frameworks). Packing a deterministic PAX tar
and compressing against the previous build's tar with `zstd --patch-from --long=31 -T0` cuts
transfer size >10x compared to reshipping a full `.tar.gz` while proving byte-for-byte integrity
via exact SHA-256 verification and `nightly_release_product_reuse.unpack()`'s safety checks.

Usage:
    zstd_bundle_delta.py create --old-tar OLD.tar --new-tar NEW.tar --out OUT.tar.zst.delta
    zstd_bundle_delta.py apply  --old-tar OLD.tar --delta DELTA --out NEW.tar [--expected-sha256 HEX]
    zstd_bundle_delta.py pack-products --old-products DIR --new-products DIR --out OUT.delta
    zstd_bundle_delta.py apply-products --old-products DIR --delta DELTA --out-products DIR [--expected-sha256 HEX]
"""
from __future__ import annotations

import argparse
from dataclasses import dataclass
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tarfile
import tempfile
import time

sys.path.insert(0, str(Path(__file__).resolve().parent))
import nightly_release_product_reuse as nightly  # noqa: E402

DEFAULT_LEVEL = 3
DEFAULT_LONG_WINDOW = 31  # 2 GiB sliding window covers an entire ~1.5 GB unsigned cmux.app + dSYMs tar
MAX_PATCH_OUTPUT_BYTES = nightly.MAX_EXPANDED_BYTES


class DeltaError(RuntimeError):
    """Raised when creating, applying, or verifying a zstd binary delta fails."""


@dataclass(frozen=True)
class DeltaResult:
    delta_path: Path
    old_bytes: int
    new_bytes: int
    delta_bytes: int
    old_sha256: str
    new_sha256: str
    delta_sha256: str
    elapsed_seconds: float


@dataclass(frozen=True)
class ApplyResult:
    output_path: Path
    output_bytes: int
    output_sha256: str
    elapsed_seconds: float


def sha256_file(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as stream:
        for block in iter(lambda: stream.read(1 << 20), b""):
            digest.update(block)
    return digest.hexdigest()


def find_zstd() -> str:
    zstd = shutil.which("zstd")
    if not zstd:
        for candidate in ("/opt/homebrew/bin/zstd", "/usr/local/bin/zstd", "/usr/bin/zstd"):
            if os.access(candidate, os.X_OK):
                return candidate
        raise DeltaError("zstd binary not found on PATH")
    return zstd


def _sorted_tar_add(archive: tarfile.TarFile, root: Path, member: str) -> None:
    """Add `root / member` in deterministic sorted order without following symlinks."""
    target = root / member
    info = archive.gettarinfo(str(target), arcname=member)
    if target.is_symlink() or not target.is_dir():
        if info.isfile():
            with target.open("rb") as handle:
                archive.addfile(info, handle)
        else:
            archive.addfile(info)
        return
    archive.addfile(info)
    for entry in sorted(os.listdir(target)):
        _sorted_tar_add(archive, root, f"{member}/{entry}")


def write_deterministic_tar(products: Path, out_tar: Path) -> str:
    """Pack `cmux.app` and sibling `*.dSYM` trees into an uncompressed deterministic PAX tar.

    Deterministic entry ordering keeps unchanged files aligned across consecutive builds so
    `zstd --patch-from` matches them with minimal overhead. Returns the tar's SHA-256 hex digest.
    """
    app = products / nightly.APP
    if not app.is_dir() or app.is_symlink():
        raise DeltaError(f"no {nightly.APP} directory in {products}")
    missing = [part for part in nightly.REQUIRED if not (app / part).exists()]
    if missing:
        raise DeltaError(f"the app lacks {', '.join(missing)}")
    members = nightly.product_members(products)
    out_tar.parent.mkdir(parents=True, exist_ok=True)
    partial = out_tar.with_name(f".{out_tar.name}.partial.{os.getpid()}")
    try:
        with tarfile.open(partial, "w", format=tarfile.PAX_FORMAT) as archive:
            archive.inodes = nightly._ForgetInodes()
            for member in members:
                _sorted_tar_add(archive, products, member)
        digest = sha256_file(partial)
        partial.replace(out_tar)
        return digest
    finally:
        partial.unlink(missing_ok=True)


def create_delta(
    old_tar: Path,
    new_tar: Path,
    out_delta: Path,
    *,
    level: int = DEFAULT_LEVEL,
    long_window: int = DEFAULT_LONG_WINDOW,
    threads: int = 0,
) -> DeltaResult:
    """Create a `zstd --patch-from` binary delta from `old_tar` to `new_tar`."""
    if not old_tar.is_file():
        raise DeltaError(f"base tar not found: {old_tar}")
    if not new_tar.is_file():
        raise DeltaError(f"target tar not found: {new_tar}")
    if not 1 <= level <= 19:
        raise DeltaError(f"invalid zstd level {level} (expected 1..19)")
    if not 10 <= long_window <= 31:
        raise DeltaError(f"invalid zstd long window {long_window} (expected 10..31)")
    zstd = find_zstd()
    out_delta.parent.mkdir(parents=True, exist_ok=True)
    partial = out_delta.with_name(f".{out_delta.name}.partial.{os.getpid()}")
    started = time.monotonic()
    try:
        cmd = [
            zstd,
            f"-{level}",
            f"-T{threads}",
            f"--long={long_window}",
            f"--patch-from={old_tar}",
            "--force",
            "-q",
            str(new_tar),
            "-o",
            str(partial),
        ]
        proc = subprocess.run(cmd, capture_output=True, text=True, check=False)
        if proc.returncode != 0:
            raise DeltaError(f"zstd --patch-from create failed (exit {proc.returncode}): {proc.stderr.strip()}")
        elapsed = time.monotonic() - started
        delta_sha = sha256_file(partial)
        delta_bytes = partial.stat().st_size
        partial.replace(out_delta)
        return DeltaResult(
            delta_path=out_delta,
            old_bytes=old_tar.stat().st_size,
            new_bytes=new_tar.stat().st_size,
            delta_bytes=delta_bytes,
            old_sha256=sha256_file(old_tar),
            new_sha256=sha256_file(new_tar),
            delta_sha256=delta_sha,
            elapsed_seconds=elapsed,
        )
    finally:
        partial.unlink(missing_ok=True)


def apply_delta(
    old_tar: Path,
    delta: Path,
    out_tar: Path,
    *,
    expected_sha256: str | None = None,
    long_window: int = DEFAULT_LONG_WINDOW,
    threads: int = 0,
    max_output_bytes: int = MAX_PATCH_OUTPUT_BYTES,
) -> ApplyResult:
    """Reconstruct `out_tar` from `old_tar` + `delta` via `zstd -d --patch-from`, verifying SHA-256."""
    if not old_tar.is_file():
        raise DeltaError(f"base tar not found: {old_tar}")
    if not delta.is_file():
        raise DeltaError(f"delta not found: {delta}")
    zstd = find_zstd()
    out_tar.parent.mkdir(parents=True, exist_ok=True)
    partial = out_tar.with_name(f".{out_tar.name}.partial.{os.getpid()}")
    started = time.monotonic()
    try:
        cmd = [
            zstd,
            "-d",
            f"-T{threads}",
            f"--long={long_window}",
            f"--patch-from={old_tar}",
            "--force",
            "-q",
            str(delta),
            "-o",
            str(partial),
        ]
        proc = subprocess.run(cmd, capture_output=True, text=True, check=False)
        if proc.returncode != 0:
            raise DeltaError(f"zstd --patch-from apply failed (exit {proc.returncode}): {proc.stderr.strip()}")
        size = partial.stat().st_size
        if size > max_output_bytes:
            raise DeltaError(f"reconstructed tar is {size} bytes, exceeding bound {max_output_bytes}")
        actual_sha = sha256_file(partial)
        if expected_sha256 is not None and actual_sha != expected_sha256.lower():
            raise DeltaError(
                f"reconstructed tar sha256 {actual_sha} does not match expected {expected_sha256.lower()}"
            )
        elapsed = time.monotonic() - started
        partial.replace(out_tar)
        return ApplyResult(
            output_path=out_tar,
            output_bytes=size,
            output_sha256=actual_sha,
            elapsed_seconds=elapsed,
        )
    finally:
        partial.unlink(missing_ok=True)


def pack_products_delta(
    old_products: Path,
    new_products: Path,
    out_delta: Path,
    *,
    level: int = DEFAULT_LEVEL,
    long_window: int = DEFAULT_LONG_WINDOW,
) -> DeltaResult:
    """Build deterministic tars for old/new product directories and emit a `zstd --patch-from` delta."""
    with tempfile.TemporaryDirectory(prefix="cmux-zstd-delta-pack.") as raw:
        tmp = Path(raw)
        old_tar = tmp / "old.tar"
        new_tar = tmp / "new.tar"
        write_deterministic_tar(old_products, old_tar)
        write_deterministic_tar(new_products, new_tar)
        return create_delta(old_tar, new_tar, out_delta, level=level, long_window=long_window)


def apply_products_delta(
    old_products: Path,
    delta: Path,
    out_products: Path,
    *,
    expected_sha256: str | None = None,
    long_window: int = DEFAULT_LONG_WINDOW,
) -> ApplyResult:
    """Apply a product delta to `old_products` and safely unpack into `out_products`."""
    with tempfile.TemporaryDirectory(prefix="cmux-zstd-delta-apply.") as raw:
        tmp = Path(raw)
        old_tar = tmp / "old.tar"
        new_tar = tmp / "new.tar"
        write_deterministic_tar(old_products, old_tar)
        result = apply_delta(
            old_tar,
            delta,
            new_tar,
            expected_sha256=expected_sha256,
            long_window=long_window,
        )
        nightly.unpack(new_tar, out_products)
        return result


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    sub = parser.add_subparsers(dest="command", required=True)

    p_create = sub.add_parser("create")
    p_create.add_argument("--old-tar", type=Path, required=True)
    p_create.add_argument("--new-tar", type=Path, required=True)
    p_create.add_argument("--out", type=Path, required=True)
    p_create.add_argument("--level", type=int, default=DEFAULT_LEVEL)
    p_create.add_argument("--long", dest="long_window", type=int, default=DEFAULT_LONG_WINDOW)

    p_apply = sub.add_parser("apply")
    p_apply.add_argument("--old-tar", type=Path, required=True)
    p_apply.add_argument("--delta", type=Path, required=True)
    p_apply.add_argument("--out", type=Path, required=True)
    p_apply.add_argument("--expected-sha256")
    p_apply.add_argument("--long", dest="long_window", type=int, default=DEFAULT_LONG_WINDOW)

    p_pack = sub.add_parser("pack-products")
    p_pack.add_argument("--old-products", type=Path, required=True)
    p_pack.add_argument("--new-products", type=Path, required=True)
    p_pack.add_argument("--out", type=Path, required=True)
    p_pack.add_argument("--level", type=int, default=DEFAULT_LEVEL)
    p_pack.add_argument("--long", dest="long_window", type=int, default=DEFAULT_LONG_WINDOW)

    p_apply_p = sub.add_parser("apply-products")
    p_apply_p.add_argument("--old-products", type=Path, required=True)
    p_apply_p.add_argument("--delta", type=Path, required=True)
    p_apply_p.add_argument("--out-products", type=Path, required=True)
    p_apply_p.add_argument("--expected-sha256")
    p_apply_p.add_argument("--long", dest="long_window", type=int, default=DEFAULT_LONG_WINDOW)

    args = parser.parse_args(argv)
    try:
        if args.command == "create":
            res = create_delta(args.old_tar, args.new_tar, args.out, level=args.level, long_window=args.long_window)
            print(json.dumps({
                "delta": str(res.delta_path),
                "old_bytes": res.old_bytes,
                "new_bytes": res.new_bytes,
                "delta_bytes": res.delta_bytes,
                "old_sha256": res.old_sha256,
                "new_sha256": res.new_sha256,
                "delta_sha256": res.delta_sha256,
                "elapsed_seconds": round(res.elapsed_seconds, 3),
            }, sort_keys=True))
        elif args.command == "apply":
            res = apply_delta(
                args.old_tar, args.delta, args.out,
                expected_sha256=args.expected_sha256, long_window=args.long_window,
            )
            print(json.dumps({
                "output": str(res.output_path),
                "output_bytes": res.output_bytes,
                "output_sha256": res.output_sha256,
                "elapsed_seconds": round(res.elapsed_seconds, 3),
            }, sort_keys=True))
        elif args.command == "pack-products":
            res = pack_products_delta(
                args.old_products, args.new_products, args.out, level=args.level, long_window=args.long_window
            )
            print(json.dumps({
                "delta": str(res.delta_path),
                "old_bytes": res.old_bytes,
                "new_bytes": res.new_bytes,
                "delta_bytes": res.delta_bytes,
                "old_sha256": res.old_sha256,
                "new_sha256": res.new_sha256,
                "delta_sha256": res.delta_sha256,
                "elapsed_seconds": round(res.elapsed_seconds, 3),
            }, sort_keys=True))
        elif args.command == "apply-products":
            res = apply_products_delta(
                args.old_products, args.delta, args.out_products,
                expected_sha256=args.expected_sha256, long_window=args.long_window,
            )
            print(json.dumps({
                "output_products": str(args.out_products),
                "output_bytes": res.output_bytes,
                "output_sha256": res.output_sha256,
                "elapsed_seconds": round(res.elapsed_seconds, 3),
            }, sort_keys=True))
    except (DeltaError, nightly.reuse.Miss, OSError) as error:
        print(f"error: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    os.umask(0o022)
    raise SystemExit(main())
