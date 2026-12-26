"""Python mirror of scripts/cmux-next/lib/rust-cache-env.sh.

Rule #0 (Yield-If-Set): if CMUX_RUST_CACHE=off, leave env untouched. If
RUSTC_WRAPPER or CARGO_BUILD_RUSTC_WRAPPER is already set, preserve it
untouched; when that wrapper is a compiler cache (sccache/kache, or
cargo-giant-lock.sh wrapping sccache/kache), disable Cargo incremental
compilation across standard and custom CARGO_PROFILE_*_INCREMENTAL profiles so
Cargo never defeats cache sharing.

Otherwise, if the host kache binary is executable and its UNIX socket accepts
a connection within 1 s, set RUSTC_WRAPPER to kache and disable Cargo
incremental compilation across all profiles.
"""
from __future__ import annotations

import os
import socket
import stat
import sys
from typing import Mapping

STANDARD_INCREMENTAL_VARS = (
    "CARGO_PROFILE_DEV_INCREMENTAL",
    "CARGO_PROFILE_RELEASE_INCREMENTAL",
    "CARGO_PROFILE_TEST_INCREMENTAL",
    "CARGO_PROFILE_BENCH_INCREMENTAL",
)


def is_cache_wrapper(wrapper: str, env: Mapping[str, str]) -> bool:
    if not wrapper:
        return False
    base = os.path.basename(wrapper)
    if base in ("sccache", "kache"):
        return True
    if base == "cargo-giant-lock.sh":
        inner = os.path.basename(env.get("CARGO_GROUPS_INNER_WRAPPER", ""))
        return inner in ("sccache", "kache")
    return False


def disable_cargo_incremental(env: dict[str, str]) -> None:
    env["CARGO_INCREMENTAL"] = "0"
    for var in STANDARD_INCREMENTAL_VARS:
        if env.get(var) not in ("false", "0"):
            env[var] = "false"
    for var in list(env):
        if var.startswith("CARGO_PROFILE_") and var.endswith("_INCREMENTAL"):
            if env.get(var) not in ("false", "0"):
                env[var] = "false"


def _kache_socket_live(sock_path: str) -> bool:
    try:
        st = os.stat(sock_path)
    except OSError:
        return False
    if not stat.S_ISSOCK(st.st_mode):
        return False
    sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    sock.settimeout(1.0)
    try:
        sock.connect(sock_path)
        return True
    except OSError:
        return False
    finally:
        sock.close()


def apply_rust_cache_env(env: Mapping[str, str] | None = None) -> dict[str, str]:
    out = dict(os.environ if env is None else env)
    if out.get("CMUX_RUST_CACHE", "on") == "off":
        return out
    active_wrapper = out.get("RUSTC_WRAPPER") or out.get("CARGO_BUILD_RUSTC_WRAPPER") or ""
    if active_wrapper:
        if is_cache_wrapper(active_wrapper, out):
            disable_cargo_incremental(out)
        return out
    kache_bin = out.get("CMUX_KACHE_BIN") or "/opt/kache/kache"
    if not (os.path.isfile(kache_bin) and os.access(kache_bin, os.X_OK)):
        return out
    kache_sock = out.get("CMUX_KACHE_SOCKET") or (
        "/var/run/kache/daemon.sock" if sys.platform == "darwin" else "/run/kache/daemon.sock"
    )
    if _kache_socket_live(kache_sock):
        out["RUSTC_WRAPPER"] = kache_bin
        disable_cargo_incremental(out)
    return out
