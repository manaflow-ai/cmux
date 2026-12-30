#!/usr/bin/env python3
"""Put the test bundles a fleet job built for this commit where `swift test --skip-build` reads them.

    fleet-test-products.py PACKAGE_DIR [--sha SHA] [--pr N] [--wait SECONDS]
    fleet-test-products.py --await PACKAGE --sha SHA --pr N --xcode Xcode_27.2 [--wait SECONDS]

--await fetches nothing. It prints whether a Mac with this Xcode should try the products: "unproven" (nothing is asked
or waited for), else the check's state. It waits, on Linux, only while the controller expects the products sooner than
a Mac builds them, and never longer than --wait. The Mac looks again when it starts, without waiting.

The controller's compile-checks phase test-products builds one package's tests for a commit and keeps the test
bundles, resource bundles and frameworks of PACKAGE_DIR/.build/arm64-apple-macosx/debug as its job's artifact. This
reads that check (the read submits it), fetches the artifact with the controller's own client (checked by sha256,
as fleet-scheme-app.sh does), and unpacks it into this checkout's PACKAGE_DIR/.build/arm64-apple-macosx/debug.

The bundles name the directory they were built in: `#filePath` fixtures and SwiftPM's Bundle.module accessor (the
resource bundle's build path, a string literal) both hold it. That directory does not exist here, so every file
that holds it gets it replaced by a path of the same length, /tmp/cmux-ftp-<n>..., made a symlink to this
checkout; the Mach-O files are then signed again (ad hoc), since the edit breaks their signature.

Exit 0: the products are in place and the caller runs `swift test --skip-build`. Anything else: nothing is in place
(the build directory is left as it was) and the caller builds on this Mac, as it does without this script.
Needs CMUX_CI_CONTROLLER (a fleet step's worker sets it) or CMUX_FLEET_CONTROLLER.
"""
from __future__ import annotations

import argparse
import concurrent.futures
import hashlib
import json
import os
import re
import shutil
import subprocess
import sys
import tarfile
import tempfile
import time
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path

_SCRIPT_DIR = str(Path(__file__).resolve().parent)
if _SCRIPT_DIR not in sys.path:
    sys.path.insert(0, _SCRIPT_DIR)
import deadline_http  # noqa: E402

REPO = "manaflow-ai/cmux"
MANIFEST = ".cmux-test-products.json"
POLL_SECONDS = float(os.environ.get("CMUX_TEST_PRODUCTS_POLL_SECONDS") or 20)
TRIPLE = "arm64-apple-macosx"
MACHO_MAGIC = {b"\xcf\xfa\xed\xfe", b"\xce\xfa\xed\xfe", b"\xca\xfe\xba\xbe", b"\xbe\xba\xfe\xca"}
_HTTP_POOL = deadline_http.ConnectionPool(max_per_host=6)


# Built with one Xcode, run under another: pairs a live suite run has proven. The same Xcode is always accepted.
PROVEN_XCODES: frozenset[tuple[str, str]] = frozenset()
# What the pool builds with (hq swift-linux-builder). Only for not asking in vain: the manifest decides on the Mac.
POOL_XCODE = "Xcode_26.6"
MAC_BUILD_SECONDS = 720  # a warm CmuxNext test build on a fleet Mac: median 12.0 min, p90 14.1 (2026-12-25)


def runs(built: str, xcode: str) -> bool:
    return bool(built) and (built == xcode or (built, xcode) in PROVEN_XCODES)


def refusal(manifest: dict, sha: str, package_path: str, package_tree: str, xcode: str) -> str:
    """Why these products are not this commit's build of this package for this Mac's Xcode, "" when they are."""
    if manifest.get("version") != 1 or manifest.get("sha") != sha:
        return f"the products are of {manifest.get('sha')!r}, not {sha}"
    if manifest.get("package_path") != package_path:
        return f"the products are of {manifest.get('package_path')!r}, not {package_path}"
    if not package_tree or manifest.get("package_tree") != package_tree:
        return f"the products are of package tree {manifest.get('package_tree')!r}, not {package_tree or 'one git names'}"
    toolchain = str(manifest.get("toolchain_id") or "")
    built = re.search(r"\+(Xcode_[0-9.]+)/", toolchain)
    if not built or not runs(built[1], xcode):
        return f"the products were built with {toolchain or 'an unnamed toolchain'}, and this Mac tests with {xcode or 'no named Xcode'}"
    return ""


def selected_xcode() -> str:
    """Xcode_27.2 for the selected /Applications/Xcode_27.2.app."""
    developer = os.environ.get("DEVELOPER_DIR") or subprocess.check_output(["xcode-select", "-p"], text=True).strip()
    found = re.search(r"/(Xcode_[0-9.]+)\.app(/|$)", os.path.realpath(developer) + "/") or re.search(r"/(Xcode_[0-9.]+)\.app(/|$)", developer)
    return found[1] if found else ""


def log(msg: str) -> None:
    print(f"fleet-test-products: {msg}", file=sys.stderr, flush=True)


def read_check(controller: str, sha: str, package: str, pr: int, wait: int) -> dict:
    """The test-products receipt of sha, waiting up to `wait` seconds for its verdict."""
    deadline = time.monotonic() + wait
    while True:
        left = max(0, int(deadline - time.monotonic()))
        query = {"repo": REPO, "phase": "test-products", "packages": package, "wait": str(min(left, 600))}
        if pr > 0:
            query["pr"] = str(pr)
        url = f"{controller}/v1/compile-checks/v1/{sha}?{urllib.parse.urlencode(query)}"
        try:
            _, body, _ = _HTTP_POOL.request(url, min(left, 600) + 60, follow_redirects=True, raise_errors=True)
            rec = json.loads(body)
        except urllib.error.HTTPError as e:
            if e.code == 429 and time.monotonic() < deadline:
                time.sleep(10)
                continue
            raise SystemExit(f"fleet-test-products: the controller answered {e.code} for {sha[:12]} (not a head it "
                             "trusts, or no check)")
        state = rec.get("state")
        if state not in ("queued", "running") or time.monotonic() >= deadline:
            return rec
        log(f"test-products check {rec.get('job_id', '?')} is {state}")


def await_products(controller: str, sha: str, package: str, pr: int, wait: int, xcode: str) -> str:
    """What --await prints."""
    if not runs(POOL_XCODE, xcode):
        return "unproven"
    deadline = time.monotonic() + wait
    while True:
        rec = read_check(controller, sha, package, pr, 0)
        state, expected = rec.get("state", ""), int(rec.get("expected_s") or 0)
        left = deadline - time.monotonic()
        if state not in ("queued", "running") or left <= 0:
            return state
        if not 0 < expected < MAC_BUILD_SECONDS:
            log(f"products expected in {expected or 'unknown'} s, a Mac builds in {MAC_BUILD_SECONDS} s: not waiting")
            return state
        time.sleep(min(POLL_SECONDS, left))


def fetch_client(controller: str, root: Path) -> Path:
    root.mkdir(parents=True, exist_ok=True)
    _, manifest_body, _ = _HTTP_POOL.request(
        f"{controller}/v1/client/manifest", 30.0, follow_redirects=True, raise_errors=True
    )
    files = json.loads(manifest_body)["files"]
    items = list(files.items())
    for name, _ in items:
        if "/" in name or name.startswith("."):
            raise SystemExit(f"fleet-test-products: bad client file name {name!r}")

    def _fetch_one(item: tuple[str, str]) -> str | None:
        name, digest = item
        _, data, _ = _HTTP_POOL.request(
            f"{controller}/v1/client/files/{name}", 30.0, follow_redirects=True, raise_errors=True
        )
        if hashlib.sha256(data).hexdigest() != digest:
            return f"fleet-test-products: client {name}: sha256 mismatch"
        (root / name).write_bytes(data)
        return None

    if len(items) > 1:
        with concurrent.futures.ThreadPoolExecutor(max_workers=min(6, len(items))) as pool:
            errors = list(pool.map(_fetch_one, items))
    else:
        errors = [_fetch_one(item) for item in items]
    for err in errors:
        if err is not None:
            raise SystemExit(err)
    return root / "ci-client.py"


def safe_members(tar: tarfile.TarFile, entries: list[str]):
    allowed = set(entries) | {MANIFEST}
    for m in tar.getmembers():
        top = m.name.split("/", 1)[0]
        if m.name.startswith("/") or ".." in m.name.split("/") or top not in allowed:
            raise SystemExit(f"fleet-test-products: the archive holds {m.name!r}, outside its manifest")
        if m.issym() or m.islnk():
            target = m.linkname
            if target.startswith("/") or (m.islnk() and ".." in target.split("/")):
                raise SystemExit(f"fleet-test-products: {m.name!r} links outside the products ({target!r})")
        elif not (m.isfile() or m.isdir()):
            raise SystemExit(f"fleet-test-products: {m.name!r} is not a file, directory or link")
        yield m


def alias_for(src_root: str, checkout: Path) -> str:
    """A path as long as src_root, under /tmp, a symlink to checkout (made here)."""
    n = len(src_root)
    prefix = "/tmp/cmux-ftp-"
    if n < len(prefix) + 4:
        raise SystemExit(f"fleet-test-products: src_root {src_root!r} is too short to map")
    for _ in range(64):
        tail = os.urandom(32).hex()
        alias = (prefix + tail)[:n]
        if not os.path.lexists(alias):
            os.symlink(checkout, alias)
            return alias
    raise SystemExit("fleet-test-products: no free /tmp alias")


def relocate(root: Path, old: bytes, new: bytes) -> tuple[int, list[Path]]:
    """Replace old by new in every regular file under root; return the count and the Mach-O files edited."""
    files: list[tuple[str, int]] = []
    stack = [os.fspath(root)]
    while stack:
        current = stack.pop()
        try:
            with os.scandir(current) as it:
                for entry in it:
                    if entry.is_dir(follow_symlinks=False):
                        stack.append(entry.path)
                        continue
                    if not entry.is_file(follow_symlinks=False):
                        continue
                    files.append((entry.path, entry.stat(follow_symlinks=False).st_mode))
        except OSError:
            continue
    files.sort(key=lambda item: item[0])

    def _patch_one(item: tuple[str, int]) -> tuple[bool, Path | None]:
        path_str, mode = item
        try:
            with open(path_str, "rb") as fh:
                data = fh.read()
            if old not in data:
                return False, None
            needs_chmod = not (mode & 0o200)
            if needs_chmod:
                os.chmod(path_str, mode | 0o200)
            with open(path_str, "wb") as fh:
                fh.write(data.replace(old, new))
            if needs_chmod:
                os.chmod(path_str, mode)
            return True, (Path(path_str) if data[:4] in MACHO_MAGIC else None)
        except OSError:
            return False, None

    if len(files) > 1:
        with concurrent.futures.ThreadPoolExecutor(max_workers=min(8, len(files))) as pool:
            rows = list(pool.map(_patch_one, files))
    else:
        rows = [_patch_one(item) for item in files]

    edited = 0
    machos: list[Path] = []
    for did_edit, macho_path in rows:
        if did_edit:
            edited += 1
        if macho_path is not None:
            machos.append(macho_path)
    return edited, machos


def bundle_of(p: Path, root: Path) -> Path:
    """The outermost .xctest/.framework/.bundle holding p (codesign signs bundles whole), else p."""
    rel = p.relative_to(root).parts
    top = root / rel[0]
    return top if top.suffix in (".xctest", ".framework", ".bundle") else p


def main(argv: list[str]) -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("package_dir", nargs="?", default="")
    ap.add_argument("--await", dest="await_package", default="")
    ap.add_argument("--xcode", default="")
    ap.add_argument("--sha", default="")
    ap.add_argument("--pr", type=int, default=int(os.environ.get("CMUX_PR_NUMBER") or 0))
    ap.add_argument("--wait", type=int, default=int(os.environ.get("CMUX_TEST_PRODUCTS_WAIT_SECONDS") or 720))
    a = ap.parse_args(argv)
    controller = (os.environ.get("CMUX_CI_CONTROLLER") or os.environ.get("CMUX_FLEET_CONTROLLER") or "").rstrip("/")
    if not controller:
        log("no controller (CMUX_CI_CONTROLLER) here")
        return 2
    if a.await_package:
        print(await_products(controller, a.sha, a.await_package, a.pr, a.wait, a.xcode))
        return 0
    checkout = Path(subprocess.check_output(["git", "rev-parse", "--show-toplevel"], text=True).strip()).resolve()
    sha = a.sha or subprocess.check_output(["git", "rev-parse", "HEAD"], text=True).strip()
    pkg_dir = (checkout / a.package_dir).resolve()
    if checkout not in pkg_dir.parents or not (pkg_dir / "Package.swift").is_file():
        log(f"{a.package_dir} is not a package of this checkout")
        return 2
    package = pkg_dir.name
    started = time.monotonic()
    rec = read_check(controller, sha, package, a.pr, a.wait)
    job = rec.get("job_id", "")
    if rec.get("state") != "pass" or not job:
        log(f"test-products check for {sha[:12]} {package}: {rec.get('state')} {rec.get('reason', '')} (job {job or '-'})")
        return 1
    waited = time.monotonic() - started
    with tempfile.TemporaryDirectory(prefix="fleet-test-products.") as tmp:
        tmpd = Path(tmp)
        client = fetch_client(controller, tmpd / "client")
        archive = tmpd / "test-products.tar.gz"
        env = dict(os.environ, CMUX_CI_CONTROLLER=controller)
        subprocess.run([sys.executable, str(client), "artifact", job, str(archive)], check=True, env=env)
        stage = tmpd / "stage"
        stage.mkdir()
        with tarfile.open(archive) as tar:
            first = tar.next()
            if first is None or first.name != MANIFEST:
                log("the archive does not start with its manifest")
                return 1
            manifest = json.load(tar.extractfile(first))
            want_rel = os.path.relpath(pkg_dir, checkout)
            tree = subprocess.run(["git", "-C", str(checkout), "rev-parse", f"{sha}:{want_rel}"], capture_output=True,
                                  text=True).stdout.strip()
            if why := refusal(manifest, sha, want_rel, tree, selected_xcode()):
                log(why)
                return 1
            members = list(safe_members(tar, manifest["entries"]))
            # The members are checked above; the "tar" filter (3.12, backported) only adds its own checks.
            extra = {"filter": "tar"} if hasattr(tarfile, "tar_filter") else {}
            tar.extractall(stage, members=members, **extra)
        src_root = manifest["src_root"]
        alias = alias_for(src_root, checkout)
        edited, machos = relocate(stage, src_root.encode(), alias.encode())
        targets = list(dict.fromkeys(bundle_of(p, stage) for p in machos))

        def _sign_one(target: Path) -> None:
            subprocess.run(["/usr/bin/codesign", "--force", "--deep", "--sign", "-", str(target)], check=True,
                           stdout=subprocess.DEVNULL)

        if len(targets) > 1:
            with concurrent.futures.ThreadPoolExecutor(max_workers=min(6, len(targets))) as pool:
                list(pool.map(_sign_one, targets))
        elif targets:
            _sign_one(targets[0])
        signed = set(targets)
        build = pkg_dir / ".build" / TRIPLE / "debug"
        build.mkdir(parents=True, exist_ok=True)
        for name in manifest["entries"]:
            dest = build / name
            if dest.is_symlink() or dest.is_file():
                dest.unlink()
            elif dest.exists():
                shutil.rmtree(dest)
            os.replace(stage / name, dest)
        debug_link = pkg_dir / ".build" / "debug"
        if not debug_link.exists():
            debug_link.symlink_to(f"{TRIPLE}/debug")
    print(f"fleet-test-products: {len(manifest['entries'])} products of {package} at {sha[:12]} from fleet job {job} "
          f"(waited {waited:.0f}s; {edited} files mapped {src_root} -> {alias} -> {checkout}; {len(signed)} re-signed)",
          flush=True)
    print(f"FLEET_TEST_PRODUCTS_ALIAS={alias}", flush=True)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
