#!/usr/bin/env python3
"""RFD 0166 step 2 for Cloud machines: the smaller update files beside a commit's machine binaries.

The Cloud machine updater (cmux-tui/crates/cmux-host/src/updater/smaller.rs) reads, before the raw
`cmux-tui/<commit>/machine/<name>-<target>` the signed channel names (233 MB for x86_64 on 2026-12-01):
  - `<name>-<target>.from-<sha256 of the installed binary>.zst`: `zstd --long=31 --patch-from=<old> <new>`,
    old being the build the cloud-machine channel names for that target before this commit is pointed,
    which is what the machines run;
  - `<name>-<target>.zst`: `zstd --long=27` of the binary, for a machine on any other build.
The updater keeps a rebuilt file only when it has the signed sha256 and size, so a bad file costs a
request, never an update. This never fails the point: every problem is a ::warning and that file is
skipped, and the caller bounds the whole run (the channel waits for it).

Run after the binaries are uploaded and before the channel is pointed at them, so the first machine
to look finds the patch. With --uploader the files go to cmux-tui/<commit>/machine/ write-once; a file
already there is left alone (a second point of the same commit). --channel-dir reads
channels/cloud-machine.json and the old binaries from a folder (tests); --old-channel-file reads the
channel from a file.
"""
from __future__ import annotations

import argparse
import base64
from concurrent.futures import ThreadPoolExecutor
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import time

sys.path.insert(0, str(Path(__file__).resolve().parent))
from acpmux_update_files import CACHE, FILES, read, sha256  # noqa: E402

CHANNEL = "channels/cloud-machine.json"
NAMES = ("cmux-tui", "cmux-tui-hook")
# Level 15, not 19: this runs before the channel is pointed, so its seconds delay every machine's update.
# On 8 cores, the 233 MB x86_64 build of 2026-12-01: the .zst 8 s at 15 (82.5 MB) against 55 s at 19
# (74.2 MB); a patch 21 s at 15 against 98 s at 19 (64.1 and 56.4 MB from a build many commits behind;
# from the build before it, 15.3 MB at 19 and 20.1 MB at 3). The .zst has a 128 MiB window, so a small
# machine can decode it (134 MB at peak); the patch's window spans both builds (459 MB at peak).
PACKED = ["zstd", "-q", "-f", "-15", "--long=27", "-T0"]
PATCH_LEVEL = "-15"


def warn(text: str) -> None:
    print(f"::warning title=machine update files::{text}", flush=True)


def old_builds(source: str, channel_file: str | None) -> dict[str, dict]:
    """`{file name: {"url", "sha256"}}` of the build the channel names now. Unsigned read: it only
    picks which old bytes to patch from, and those are checked against the sha256 read here."""
    try:
        raw = Path(channel_file).read_bytes() if channel_file else read(source, CHANNEL)
        payload = json.loads(base64.b64decode(json.loads(raw)["payload"]))
        return {f"{name}-{target}": {"url": b["url"], "sha256": b["sha256"]}
                for target, bins in payload["targets"].items() for name, b in bins.items()}
    except Exception as e:  # noqa: BLE001
        warn(f"{CHANNEL}: {e}; no patches, only the compressed binaries")
        return {}


def fetch_old(source: str, url: str, dest: Path) -> None:
    rel = url.split("/cmux-tui/", 1)[1]
    read(source, rel, dest)


def exists(source: str, rel: str) -> bool:
    if not source.startswith("https://"):
        return (Path(source) / rel).is_file()
    import urllib.request
    req = urllib.request.Request(f"{source}/{rel}", method="HEAD", headers={"User-Agent": "cmux-cas-update-files"})
    try:
        with urllib.request.urlopen(req, timeout=30):
            return True
    except Exception:  # noqa: BLE001
        return False


def make(assets: Path, out: Path, work: Path, source: str, prefix: str, olds: dict[str, dict],
         name: str) -> list[dict]:
    new = assets / name
    raw = new.stat().st_size
    new_sha = sha256(new)
    rows: list[dict] = []

    def row(path: Path, seconds: float, what: str) -> None:
        rows.append({"file": path.name, "bytes": path.stat().st_size, "raw": raw, "what": what,
                     "seconds": round(seconds, 1), "path": str(path)})

    zst = out / f"{name}.zst"
    if exists(source, f"{prefix}/{zst.name}"):
        print(f"{prefix}/{zst.name} is there; left alone")
    else:
        try:
            t = time.monotonic()
            subprocess.run([*PACKED, str(new), "-o", str(zst)], check=True)
            row(zst, time.monotonic() - t, "compressed")
        except Exception as e:  # noqa: BLE001
            warn(f"{zst.name}: {e}")
    old = olds.get(name)
    if not old or old["sha256"] == new_sha:
        return rows
    patch = out / f"{name}.from-{old['sha256']}.zst"
    if exists(source, f"{prefix}/{patch.name}"):
        print(f"{prefix}/{patch.name} is there; left alone")
        return rows
    old_file = work / f"{name}.{old['sha256']}"
    try:
        fetch_old(source, old["url"], old_file)
        if sha256(old_file) != old["sha256"]:
            warn(f"{old['url']} is not the channel's {old['sha256']}; no patch from it")
            return rows
        t = time.monotonic()
        subprocess.run(["zstd", "-q", "-f", PATCH_LEVEL, "--long=31", "-T0", f"--patch-from={old_file}",
                        str(new), "-o", str(patch)], check=True)
        # A patch no smaller than the whole .zst is never worth the request.
        if zst.is_file() and patch.stat().st_size >= zst.stat().st_size:
            patch.unlink()
        else:
            row(patch, time.monotonic() - t, "patch from the channel's build")
    except Exception as e:  # noqa: BLE001
        warn(f"{patch.name}: {e}")
    finally:
        old_file.unlink(missing_ok=True)
    return rows


def upload(args: argparse.Namespace, prefix: str, path: Path) -> bool:
    # 75: the object is there already (another point of this commit wrote it).
    command = [sys.executable, str(args.uploader), "--write-once", "--conflict-exit-code", "75", "--file", str(path),
               "--endpoint-url", args.endpoint_url, "--bucket", args.bucket,
               "--key", f"cmux-tui/{prefix}/{path.name}", "--cache-control", CACHE]
    result = subprocess.run(command, text=True, capture_output=True)
    if result.returncode not in (0, 75):
        warn(f"uploading {path.name}: {(result.stderr or result.stdout).strip()[-400:]}")
        return False
    return True


def main(argv: list[str] | None = None) -> int:
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--assets-dir", type=Path, required=True, help="the commit's machine binaries")
    p.add_argument("--commit", required=True, help="the commit the binaries are published under")
    p.add_argument("--channel-dir", help="read channels/ and the old binaries from this folder, not the CDN")
    p.add_argument("--old-channel-file", help="the channel file to patch from (default: the published one)")
    p.add_argument("--out-dir", type=Path, help="keep the files here (default: a temporary folder)")
    p.add_argument("--uploader", type=Path)
    p.add_argument("--endpoint-url")
    p.add_argument("--bucket", default="cmux-binaries")
    args = p.parse_args(argv)
    try:
        return run(args)
    except Exception as e:  # noqa: BLE001
        warn(f"stopped: {e}")
        return 0


def run(args: argparse.Namespace) -> int:
    if shutil.which("zstd") is None:
        warn("no zstd on this runner; the commit has only its raw machine binaries")
        return 0
    names = sorted(f.name for f in args.assets_dir.iterdir()
                   if f.is_file() and "." not in f.name and f.name.rsplit("-", 4)[0] in NAMES
                   and f.name.endswith("-linux-musl"))
    if not names:
        print("no machine binaries in", args.assets_dir)
        return 0
    source = args.channel_dir or FILES
    prefix = f"{args.commit}/machine"
    olds = old_builds(source, args.old_channel_file)
    with tempfile.TemporaryDirectory(prefix="machine-update-files-") as t:
        out = args.out_dir or Path(t) / "out"
        work = Path(t) / "work"
        out.mkdir(parents=True, exist_ok=True)
        work.mkdir()
        with ThreadPoolExecutor(max_workers=len(names)) as pool:
            rows = [r for rs in pool.map(lambda n: make(args.assets_dir, out, work, source, prefix, olds, n), names)
                    for r in rs]
        for r in rows:
            r["uploaded"] = upload(args, prefix, Path(r.pop("path"))) if args.uploader else None
        print(json.dumps({"prefix": prefix, "files": rows}, indent=2))
        if os.environ.get("GITHUB_STEP_SUMMARY"):
            with open(os.environ["GITHUB_STEP_SUMMARY"], "a") as s:
                s.write("### Cloud machine update files (RFD 0166)\n\n| file | what | MB | of the binary | s |\n"
                        "|---|---|---|---|---|\n")
                for r in rows:
                    s.write(f"| {r['file'][:60]} | {r['what']} | {r['bytes'] / 1e6:.1f} | "
                            f"{100 * r['bytes'] / r['raw']:.1f}% | {r['seconds']} |\n")
    return 0


if __name__ == "__main__":
    sys.exit(main())
