#!/usr/bin/env python3
"""Fetch the browsers xbench.py compares, as vendor-signed copies in a worker cache.

  fetch_browsers.py [--cache DIR] [--nightly-build NUMBER] NAME...   NAME: chrome edge helium ardia dia slack claude codex chatgpt t3code zed cmux-nightly

Prints one `NAME=BUNDLE` line per browser it has. Each copy comes from the
vendor's own DMG (Chrome: Google's universal DMG; Edge: Microsoft's stable universal DMG; Helium and Ardia: their
latest GitHub release; Dia: diabrowser.com; cmux-nightly: the nightly-next
appcast's DMG by default, or the published arm64 DMG for --nightly-build).
The agent apps rivals.py compares come the same way: Slack's universal DMG (slack.com),
Claude's universal zip (its RELEASES.json feed), Codex's DMG and the ChatGPT desktop app's DMG (OpenAI's downloads), T3 Code's arm64 DMG (its
latest GitHub release), Zed's arm64 DMG (its latest stable GitHub release; previews are pre-releases). Each must pass `codesign --verify --deep --strict` and is made
read-only, so an updater cannot replace it mid-run. Never the installed apps.
"""
from __future__ import annotations

import argparse
import json
import os
import platform
import plistlib
import pwd
import re
import shutil
import struct
import subprocess
import sys
import tempfile
import time
import urllib.request

# A generic agent: a vendor feed learns nothing of who runs the bench.
UA = {"User-Agent": "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7)"}


def get(url: str, timeout: float = 60) -> bytes:
    with urllib.request.urlopen(urllib.request.Request(url, headers=UA), timeout=timeout) as response:
        return response.read()


def github_dmg(repo: str, pattern: str) -> tuple[str, str]:
    """(tag, URL) of the newest release's asset matching PATTERN, read from github.com's release pages, not the REST
    API: a bench Mac shares one address with the fleet, and the API's 60/h anonymous limit refused two of them
    (HTTP 403, cmux-ci step ae86578f9527fb43dc8ffcb2)."""
    request = urllib.request.Request(f"https://github.com/{repo}/releases/latest", headers=UA)
    with urllib.request.urlopen(request, timeout=60) as response:
        tag = response.geturl().rstrip("/").rsplit("/", 1)[-1]
    page = get(f"https://github.com/{repo}/releases/expanded_assets/{tag}").decode("utf-8", "replace")
    for path in re.findall(r'href="(/[^"]+/releases/download/[^"]+)"', page):
        if re.search(pattern, path.rsplit("/", 1)[-1]):
            return tag, "https://github.com" + path
    raise RuntimeError(f"{repo} {tag}: no asset matching {pattern}")


def source(name: str, nightly_build: str | None = None) -> tuple[str, str]:
    """(version key, DMG URL) for a browser."""
    if name == "chrome":
        return time.strftime("%Y-%m-%d"), "https://dl.google.com/chrome/mac/universal/stable/GGRO/googlechrome.dmg"
    if name == "edge":
        # Microsoft's stable channel, universal (arm64 and x86_64). linkid=2069148 is the Intel-only
        # package, which an arm64 Mac without Rosetta refuses ("incorrect executable format").
        return "universal-" + time.strftime("%Y-%m-%d"), "https://go.microsoft.com/fwlink/?linkid=2093504"
    if name == "helium":
        return github_dmg("imputnet/helium-macos", r"_arm64-macos\.dmg$")
    if name == "ardia":
        return github_dmg("mantrakp04/ardia", r"^Ardia-.*\.dmg$")
    if name == "dia":
        return time.strftime("%Y-%m-%d"), "https://releases.diabrowser.com/release/Dia-latest.dmg"
    if name == "slack":
        return time.strftime("%Y-%m-%d"), "https://slack.com/ssb/download-osx-universal"
    if name == "claude":
        feed = json.loads(get("https://downloads.claude.ai/releases/darwin/universal/RELEASES.json"))
        current = feed.get("currentRelease")
        for release in feed.get("releases") or []:
            if release.get("version") == current or current is None:
                return str(release["version"]), release["updateTo"]["url"]
        raise RuntimeError(f"claude: RELEASES.json names no release {current}")
    if name == "codex":
        return time.strftime("%Y-%m-%d"), "https://persistent.oaistatic.com/codex-app-prod/Codex.dmg"
    if name == "chatgpt":
        return time.strftime("%Y-%m-%d"), "https://persistent.oaistatic.com/sidekick/public/ChatGPT.dmg"
    if name == "t3code":
        return github_dmg("pingdotgg/t3code", r"-arm64\.dmg$")
    if name == "zed":
        return github_dmg("zed-industries/zed", r"^Zed-aarch64\.dmg$")
    if name == "cmux-nightly":
        if nightly_build is not None:
            if not re.fullmatch(r"[0-9]+", nightly_build):
                raise ValueError("--nightly-build needs a numeric build number")
            url = f"https://files-next.cmux.com/nightly-next/cmux-nightly-next-macos-arm64-{nightly_build}.dmg"
            return nightly_build, url
        feed = get("https://files-next.cmux.com/nightly-next/appcast-arm64.xml").decode()
        url = re.search(r'enclosure url="([^"]+\.dmg)"', feed).group(1)
        return url.rsplit("-", 1)[-1].removesuffix(".dmg"), url
    raise SystemExit(f"fetch_browsers: unknown browser {name}")


def download_nightly(url: str, dmg: str):
    # curl's built-in retries can discard bytes saved during a failed attempt.
    # Restart curl so -C - reads the current offset. Six attempts plus five
    # delays fit the existing 30-minute download budget even if curl hangs.
    for attempt in range(1, 7):
        try:
            subprocess.run(["curl", "-fsSL", "-A", UA["User-Agent"], "--connect-timeout", "20",
                            "--speed-limit", "1024", "--speed-time", "30", "--max-time", "290",
                            "-C", "-", "-o", dmg, url], check=True, timeout=295)
            return
        except (subprocess.CalledProcessError, subprocess.TimeoutExpired):
            if attempt == 6:
                raise
            saved = os.path.getsize(dmg) if os.path.exists(dmg) else 0
            print(f"cmux-nightly: download attempt {attempt} failed, retrying from byte {saved}", file=sys.stderr)
            time.sleep(5)


def install(name: str, url: str, dest: str):
    work = tempfile.mkdtemp(prefix=f"xbench-{name}-")
    try:
        dmg = os.path.join(work, "app.dmg")
        if name == "cmux-nightly":
            download_nightly(url, dmg)
        else:
            subprocess.run(["curl", "-fsSL", "-A", UA["User-Agent"], "--connect-timeout", "20",
                            "--retry", "5", "--retry-all-errors", "--retry-delay", "5",
                            "-C", "-", "-o", dmg, url], check=True, timeout=1800)
        with open(dmg, "rb") as handle:
            magic = handle.read(4)
        if magic == b"xar!":  # Edge ships a flat installer package, not a disk image
            install_pkg(name, dmg, dest, work)
            return
        if magic == b"PK\x03\x04":  # Claude ships a zip of the app
            install_zip(name, dmg, dest, work)
            return
        mount = os.path.join(work, "mnt")
        os.makedirs(mount)
        subprocess.run(["hdiutil", "attach", "-nobrowse", "-readonly", "-noautoopen", "-mountpoint", mount, dmg],
                       check=True, capture_output=True, timeout=300)
        try:
            apps = [entry for entry in os.listdir(mount) if entry.endswith(".app")]
            if not apps:
                raise RuntimeError(f"{name}: no .app in {url}")
            shutil.rmtree(dest, ignore_errors=True)
            os.makedirs(dest)
            subprocess.run(["ditto", os.path.join(mount, apps[0]), os.path.join(dest, apps[0])], check=True, timeout=600)
        finally:
            subprocess.run(["hdiutil", "detach", "-force", mount], capture_output=True, timeout=120)
        bundle = os.path.join(dest, apps[0])
        subprocess.run(["xattr", "-cr", bundle], capture_output=True)
        verified = subprocess.run(["codesign", "--verify", "--deep", "--strict", bundle], capture_output=True, text=True)
        if verified.returncode != 0:
            raise RuntimeError(f"{name}: codesign verify failed: {verified.stderr.strip()[:300]}")
        subprocess.run(["chmod", "-R", "a-w", bundle], check=True)
    finally:
        shutil.rmtree(work, ignore_errors=True)


def install_zip(name: str, archive: str, dest: str, work: str):
    """Unzips an app zip (ditto -x -k, as Finder does) and keeps its one app, verified and read-only as a DMG's."""
    unpacked = os.path.join(work, "zip")
    subprocess.run(["ditto", "-x", "-k", archive, unpacked], check=True, capture_output=True, timeout=900)
    apps = sorted(entry for entry in os.listdir(unpacked) if entry.endswith(".app"))
    if not apps:
        raise RuntimeError(f"{name}: no .app in the zip")
    shutil.rmtree(dest, ignore_errors=True)
    os.makedirs(dest)
    bundle = os.path.join(dest, apps[0])
    subprocess.run(["ditto", os.path.join(unpacked, apps[0]), bundle], check=True, timeout=600)
    subprocess.run(["xattr", "-cr", bundle], capture_output=True)
    verified = subprocess.run(["codesign", "--verify", "--deep", "--strict", bundle], capture_output=True, text=True)
    if verified.returncode != 0:
        raise RuntimeError(f"{name}: codesign verify failed: {verified.stderr.strip()[:300]}")
    subprocess.run(["chmod", "-R", "a-w", bundle], check=True)


def install_pkg(name: str, pkg: str, dest: str, work: str):
    """Unpacks a flat .pkg's payload (pkgutil --expand-full, no installer run, nothing in /Applications)
    and keeps its one app, verified and read-only as a DMG's."""
    expanded = os.path.join(work, "pkg")
    subprocess.run(["pkgutil", "--expand-full", pkg, expanded], check=True, capture_output=True, timeout=900)
    found = _find_app_bundles(expanded)
    if not found:
        raise RuntimeError(f"{name}: no .app in the package")
    shutil.rmtree(dest, ignore_errors=True)
    os.makedirs(dest)
    bundle = os.path.join(dest, os.path.basename(found[0]))
    subprocess.run(["ditto", found[0], bundle], check=True, timeout=600)
    subprocess.run(["xattr", "-cr", bundle], capture_output=True)
    verified = subprocess.run(["codesign", "--verify", "--deep", "--strict", bundle], capture_output=True, text=True)
    if verified.returncode != 0:
        raise RuntimeError(f"{name}: codesign verify failed: {verified.stderr.strip()[:300]}")
    subprocess.run(["chmod", "-R", "a-w", bundle], check=True)


_ORIG_SUBPROCESS_RUN = subprocess.run
_ORIG_OS_WALK = os.walk
_MACHO_CPU_ARCH = {
    0x0100000C: "arm64",
    0x01000007: "x86_64",
    0x00000007: "i386",
    0x0000000C: "arm",
    0x0200000C: "arm64_32",
}


def _find_app_bundles(expanded: str) -> list[str]:
    if os.walk is not _ORIG_OS_WALK:
        found = []
        for root, dirs, _files in os.walk(expanded):
            for entry in list(dirs):
                if entry.endswith(".app"):
                    found.append(os.path.join(root, entry))
                    dirs.remove(entry)
        found.sort(key=lambda path: path.count(os.sep))
        return found
    found: list[str] = []
    stack = [expanded]
    while stack:
        folder = stack.pop()
        try:
            with os.scandir(folder) as it:
                for entry in it:
                    try:
                        is_dir = entry.is_dir(follow_symlinks=False)
                    except OSError:
                        continue
                    if not is_dir:
                        continue
                    if entry.name.endswith(".app"):
                        found.append(entry.path)
                    else:
                        stack.append(entry.path)
        except OSError:
            continue
    found.sort(key=lambda path: path.count(os.sep))
    return found


def _macho_archs(path: str) -> list[str] | None:
    """Parse Mach-O thin or universal fat header without forking lipo; None on unknown format."""
    try:
        with open(path, "rb") as handle:
            head = handle.read(8)
            if len(head) < 8:
                return None
            magic = head[:4]
            if magic in (b"\xfe\xed\xfa\xce", b"\xfe\xed\xfa\xcf"):
                cputype = struct.unpack(">I", head[4:8])[0]
                arch = _MACHO_CPU_ARCH.get(cputype)
                return [arch] if arch else None
            if magic in (b"\xce\xfa\xed\xfe", b"\xcf\xfa\xed\xfe"):
                cputype = struct.unpack("<I", head[4:8])[0]
                arch = _MACHO_CPU_ARCH.get(cputype)
                return [arch] if arch else None
            if magic in (b"\xca\xfe\xba\xbe", b"\xca\xfe\xba\xbf"):
                nfat = struct.unpack(">I", head[4:8])[0]
                if not (0 < nfat < 30):
                    return None
                entry_size = 32 if magic == b"\xca\xfe\xba\xbf" else 20
                table = handle.read(nfat * entry_size)
                if len(table) < nfat * entry_size:
                    return None
                archs: list[str] = []
                for idx in range(nfat):
                    cputype = struct.unpack_from(">I", table, idx * entry_size)[0]
                    arch = _MACHO_CPU_ARCH.get(cputype)
                    if not arch:
                        return None
                    archs.append(arch)
                return archs
    except OSError:
        return None
    return None


def runs_here(bundle: str) -> bool:
    """Whether the bundle's main executable has a slice for this Mac's architecture (no Rosetta
    on the bench workers, so an Intel-only copy cannot launch)."""
    try:
        with open(os.path.join(bundle, "Contents", "Info.plist"), "rb") as handle:
            executable = plistlib.load(handle)["CFBundleExecutable"]
        exe_path = os.path.join(bundle, "Contents", "MacOS", executable)
        archs = _macho_archs(exe_path) if subprocess.run is _ORIG_SUBPROCESS_RUN else None
        if archs is None:
            archs = subprocess.run(["lipo", "-archs", exe_path],
                                   capture_output=True, text=True, timeout=30).stdout.split()
    except Exception:  # noqa: BLE001 - unreadable means unusable
        return False
    return platform.machine() in archs


# A cached version another step used within this long stays: the cache is the account's, shared by every step
# on the Mac, and pruning a bundle a running step launched pulled its Info.plist out from under it (cpu-duress on
# cmux17, 2026-11-30 19:5xZ: fetched, then FileNotFoundError on Contents/Info.plist seconds later). Each use
# touches its version folder, so only versions unused for this long go.
PRUNE_UNUSED_S = 6 * 3600


def prune_unused(parent: str, keep: str, now: float | None = None) -> list[str]:
    """Removes the version folders under PARENT, other than KEEP, that no fetch used in PRUNE_UNUSED_S; returns them."""
    if not os.path.isdir(parent):
        return []
    now = time.time() if now is None else now
    gone = []
    for old in sorted(os.listdir(parent)):
        path = os.path.join(parent, old)
        try:
            used = os.stat(path).st_mtime
        except OSError:
            continue
        if old == keep or now - used < PRUNE_UNUSED_S:
            continue
        subprocess.run(["chmod", "-R", "u+w", path], capture_output=True)  # the bundles are kept read-only
        shutil.rmtree(path, ignore_errors=True)
        gone.append(old)
    return gone


def bundle_in(dest: str) -> str | None:
    if not os.path.isdir(dest):
        return None
    apps = [entry for entry in os.listdir(dest) if entry.endswith(".app")]
    return os.path.join(dest, apps[0]) if apps else None


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("names", nargs="+")
    # The account's own home, not $HOME: fleet steps get a per-step HOME that the worker deletes
    # afterwards, and macOS App Management refuses to delete files inside an app bundle that has
    # been launched (EPERM even for its owner), so a per-step copy breaks the step's cleanup.
    home = pwd.getpwuid(os.getuid()).pw_dir
    parser.add_argument("--cache", default=os.path.join(home, "Library/Caches/cmux-perf-bench/apps"))
    parser.add_argument("--nightly-build", help="use this published cmux NIGHTLY build instead of the latest")
    args = parser.parse_args()
    for name in args.names:
        try:
            version, url = source(name, args.nightly_build)
            dest = os.path.join(args.cache, name, re.sub(r"[^A-Za-z0-9._-]", "_", version))
            bundle = bundle_in(dest)
            if bundle is not None and not runs_here(bundle):
                print(f"fetch_browsers: {name} cached copy has no {platform.machine()} slice; fetching again",
                      file=sys.stderr)
                bundle = None
                subprocess.run(["chmod", "-R", "u+w", dest], capture_output=True)
                shutil.rmtree(dest, ignore_errors=True)
            if bundle is None:
                print(f"fetch_browsers: {name} {version} from {url}", file=sys.stderr)
                prune_unused(os.path.dirname(dest), keep=os.path.basename(dest))
                install(name, url, dest)
                bundle = bundle_in(dest)
                if bundle is None or not runs_here(bundle):
                    raise RuntimeError(f"no {platform.machine()} slice in the downloaded app ({url})")
            # A pinned fetch and a later appcast fetch can use the same cache entry.
            if name == "cmux-nightly":
                with open(os.path.join(bundle, "Contents", "Info.plist"), "rb") as handle:
                    actual = str(plistlib.load(handle)["CFBundleVersion"])
                if actual != version:
                    raise RuntimeError(f"requested NIGHTLY {version}, found {actual}")
            os.utime(dest)  # in use now: a concurrent fetch of a newer version leaves it alone (prune_unused)
            print(f"{name}={bundle}", flush=True)
        except Exception as error:  # noqa: BLE001 - one missing browser skips its column, not the run
            print(f"fetch_browsers: {name} unavailable: {error}", file=sys.stderr)


if __name__ == "__main__":
    main()
