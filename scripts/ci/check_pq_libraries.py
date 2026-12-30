#!/usr/bin/env python3
"""The post-quantum libraries cmux pins are new enough, and (with --online) current.

Each row names a library that does ML-DSA / ML-KEM (or the hybrid X25519MLKEM768 TLS group) for cmux,
where it is pinned, and the oldest version that has what cmux uses:

- aws-lc-rs (AWS-LC, FIPS 140-3): stable `signature::ML_DSA_87` and `kem::ML_KEM_1024` from 1.18;
  cmux-tui/Cargo.lock and cmux-tui/crates/cmux-app-ffi/Cargo.lock (cmux-signed-envelope's hybrid check).
- rustls: X25519MLKEM768 in its aws-lc-rs provider by default from 0.23.27 (the TLS row; cmux-tui
  still builds rustls on the ring provider, which has no ML-KEM: reported, not failed, until it moves).
- swift-crypto: ML-DSA and ML-KEM (BoringSSL backend for macOS 14/15) from 4.0;
  Packages/macOS/CmuxNext/Package.resolved.
- OpenSSL: ML-DSA from 3.5 (scripts/cmux-next/web-ota-pointer.py signs with it), checked with --openssl.

Offline (pull requests): a pin below its floor fails. --online (the weekly pq-crypto-watch job) also asks
the registries for the newest stable release and fails when a pin is behind one that is older than
--grace-days (default 30), so a fix in a PQ library reaches cmux within a month without anyone watching.
"""
from __future__ import annotations

import argparse
import atexit
import concurrent.futures
import datetime as dt
import json
import re
import shutil
import subprocess
import sys
import urllib.request
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import deadline_http  # noqa: E402
from ci_process_tree import run_bounded  # noqa: E402

_ORIG_DEADLINE_REQUEST = deadline_http.request
_HTTP_POOL = deadline_http.ConnectionPool(max_per_host=4)
atexit.register(_HTTP_POOL.close)

ROOT = Path(__file__).resolve().parents[2]
USER_AGENT = "cmux-pq-library-check (https://github.com/manaflow-ai/cmux)"


def version_tuple(text: str) -> tuple[int, int, int]:
    parts = [int(part) for part in re.findall(r"\d+", text)[:3]]
    while len(parts) < 3:
        parts.append(0)
    return (parts[0], parts[1], parts[2])


def cargo_lock_versions(lock: Path, name: str) -> list[str]:
    if not lock.exists():
        return []
    text = lock.read_text()
    return re.findall(rf'\[\[package\]\]\nname = "{re.escape(name)}"\nversion = "([^"]+)"', text)


def swift_resolved_version(resolved: Path, identity: str) -> str | None:
    if not resolved.exists():
        return None
    for pin in json.loads(resolved.read_text()).get("pins", []):
        if pin.get("identity") == identity:
            return pin.get("state", {}).get("version")
    return None


ROWS = [
    # (label, registry_name, ecosystem, pin reader, floor, why, fail below floor)
    ("aws-lc-rs (cmux-tui)", "aws-lc-rs", "crates",
     lambda: cargo_lock_versions(ROOT / "cmux-tui/Cargo.lock", "aws-lc-rs"),
     "1.18.0", "ML-DSA-87 / ML-KEM-1024 (hybrid signed envelope)", True),
    ("aws-lc-rs (cmux-app-ffi)", "aws-lc-rs", "crates",
     lambda: cargo_lock_versions(ROOT / "cmux-tui/crates/cmux-app-ffi/Cargo.lock", "aws-lc-rs"),
     "1.18.0", "ML-DSA-87 / ML-KEM-1024 (macOS app FFI hybrid signed envelope)", True),
    ("rustls", "rustls", "crates",
     lambda: cargo_lock_versions(ROOT / "cmux-tui/Cargo.lock", "rustls"),
     "0.23.27", "X25519MLKEM768 TLS key exchange (with the aws-lc-rs provider)", True),
    ("swift-crypto", "swift-crypto", "github:apple/swift-crypto",
     lambda: [v for v in [swift_resolved_version(ROOT / "Packages/macOS/CmuxNext/Package.resolved", "swift-crypto")] if v],
     "4.0.0", "ML-DSA / ML-KEM on macOS 14 and 15 (CryptoKit has them from macOS 26)", False),
]


def latest(ecosystem: str, name: str, pin: str = "0") -> tuple[str, dt.date] | None:
    """(newest stable version, the date the pin first fell behind), or None when the registry does not
    answer. For crates the date is that of the first stable release after `pin`, so a library that releases
    every week still trips the grace period; for GitHub releases it is the newest release's date."""
    try:
        if ecosystem == "crates":
            url = f"https://crates.io/api/v1/crates/{name}/versions"
            req = urllib.request.Request(url, headers={"User-Agent": USER_AGENT})
            if deadline_http.request is _ORIG_DEADLINE_REQUEST:
                status, body, _ = _HTTP_POOL.request(req, 30, max_bytes=8 * 1024 * 1024)
            else:
                status, body, _ = deadline_http.request(req, 30, max_bytes=8 * 1024 * 1024)
            if status != 200:
                return None
            data = json.loads(body.decode("utf-8"))
            stable = [(v["num"], dt.date.fromisoformat(v["created_at"][:10])) for v in data["versions"]
                      if not v["yanked"] and not re.search(r"-", v["num"].split("+")[0])]
            newer = [(n, d) for n, d in stable if version_tuple(n) > version_tuple(pin)]
            if not stable:
                return None
            newest = max(stable, key=lambda nd: version_tuple(nd[0]))[0]
            return newest, (min(d for _, d in newer) if newer else dt.date.today())
        elif ecosystem.startswith("github:"):
            repo = ecosystem.split(":", 1)[1]
            out = run_bounded(["gh", "api", f"repos/{repo}/releases/latest", "--jq", "[.tag_name,.published_at]"],
                                 capture_output=True, text=True, timeout=60)
            if out.returncode == 0:
                tag, published = json.loads(out.stdout)
                return tag.lstrip("v"), dt.date.fromisoformat(published[:10])
    except (OSError, ValueError, KeyError, subprocess.SubprocessError):
        return None
    return None


def openssl_row(binary: str | None) -> tuple[bool, str]:
    path = binary or shutil.which("openssl")
    if not path:
        return False, "no openssl on PATH"
    text = subprocess.run([path, "version"], capture_output=True, text=True).stdout.strip()
    match = re.match(r"OpenSSL (\d+)\.(\d+)\.(\d+)", text)
    ok = bool(match) and version_tuple(text) >= (3, 5, 0)
    return ok, f"{path}: {text or 'does not run'}"


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--online", action="store_true", help="also compare with the newest registry release")
    parser.add_argument("--grace-days", type=int, default=30)
    parser.add_argument("--openssl", nargs="?", const="", help="check this openssl (or the one on PATH) has ML-DSA")
    args = parser.parse_args(argv)
    failures, today = [], dt.date.today()
    row_pins = [(row, sorted(set(row[3]()))) for row in ROWS]
    registry_cache: dict[tuple[str, str, str], tuple[str, dt.date] | None] = {}
    openssl_result: tuple[bool, str] | None = None
    if args.online:
        unique_keys = list(dict.fromkeys(
            (ecosystem, pkg_name, min(pins, key=version_tuple))
            for (_, pkg_name, ecosystem, _, _, _, _), pins in row_pins
            if pins
        ))
        tasks = len(unique_keys) + (1 if args.openssl is not None else 0)
        if tasks > 1:
            with concurrent.futures.ThreadPoolExecutor(max_workers=min(6, tasks)) as pool:
                reg_futs = {key: pool.submit(latest, key[0], key[1], key[2]) for key in unique_keys}
                ossl_fut = pool.submit(openssl_row, args.openssl or None) if args.openssl is not None else None
                for key in unique_keys:
                    registry_cache[key] = reg_futs[key].result()
                if ossl_fut is not None:
                    openssl_result = ossl_fut.result()
        else:
            for key in unique_keys:
                registry_cache[key] = latest(key[0], key[1], key[2])
            if args.openssl is not None:
                openssl_result = openssl_row(args.openssl or None)
    online_checked = 0
    online_answered = 0
    for (label, pkg_name, ecosystem, _pins_of, floor, why, hard), pins in row_pins:
        if not pins:
            line = f"{label}: not pinned anywhere ({why})"
            (failures.append(line) if hard else print(f"::warning::{line}"))
            continue
        low = [p for p in pins if version_tuple(p) < version_tuple(floor)]
        status = "ok" if not low else f"below {floor}"
        print(f"{label} {', '.join(pins)}: {status} — {why}")
        if low:
            line = f"{label} {', '.join(low)} is below {floor}, the first with {why}"
            (failures.append(line) if hard else print(f"::warning::{line}"))
        if args.online:
            online_checked += 1
            min_pin = min(pins, key=version_tuple)
            cache_key = (ecosystem, pkg_name, min_pin)
            newest = registry_cache[cache_key]
            if newest is None:
                line = f"{label}: the registry did not answer"
                (failures.append(line) if hard else print(f"::warning::{line}"))
                continue
            online_answered += 1
            version, released = newest
            behind = [p for p in pins if version_tuple(p) < version_tuple(version)]
            if behind and (today - released).days > args.grace_days:
                failures.append(f"{label} {', '.join(behind)} is behind {version} (behind since {released}, "
                                f"{(today - released).days} days, grace {args.grace_days})")
            elif behind:
                print(f"::notice::{label} {version} is out (released {released}); within the grace period")
    if args.online and online_checked > 0 and online_answered == 0:
        failures.append("online check failed closed: no package registry answered")
    rustls_provider = (ROOT / "cmux-tui/Cargo.toml").read_text()
    if re.search(r'^rustls = .*features = \[[^\]]*"ring"', rustls_provider, re.M):
        print("::warning::rustls builds on the ring provider, which offers no X25519MLKEM768: TLS from cmux-tui is "
              "classical-only until it moves to the aws-lc-rs provider")
    if args.openssl is not None:
        ok, text = openssl_result if openssl_result is not None else openssl_row(args.openssl or None)
        print(f"openssl {text}: {'ok' if ok else 'no ML-DSA (needs 3.5+)'}")
        if not ok:
            failures.append(f"openssl {text} has no ML-DSA; web-ota-pointer.py cannot sign the post-quantum half")
    for line in failures:
        print(f"::error::{line}")
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
