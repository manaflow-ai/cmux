#!/usr/bin/env python3
"""Build, check and unpack the gh-merge-green release bundle: an install with no git.

A Mac that runs no test suites (Leo's Macs) used to build its pinned gh-merge-green as a git worktree. A person's
Mac refuses `git worktree add` (the lane-git guard), so that install could never update there; the updater logged
the same error every ten minutes (12-12). It now installs the way glaeda-update does: a release asset named by a
hash.

    build --root DIR --sha SHA --out DIR    write gh-merge-green.tar.gz and release.json for the commit at DIR
    unpack --release-json F --archive F --dest DIR --repo OWNER/NAME
                                            check the archive against release.json (size, SHA-256), and every file
                                            against GitHub's git tree of the commit release.json names, which must
                                            be on main; unpack it safely, keep release.json in DIR
    verify DIR                              exit 1 when a file of an unpacked bundle differs from its release.json
    sha DIR                                 print the commit an unpacked bundle was built from
    should-publish --old SHA --new SHA --repo R
                                            exit 0 when the publish job replaces the bundle at OLD with NEW (NEW
                                            strictly ahead, or no bundle), 3 when it leaves it

release.json: {"schema": "gh-merge-green-bundle/v1", "sha": "<40 hex>", "archive": {"name", "size", "sha256"},
"files": {"<path>": "<sha256>"}}. An unpack refuses: an archive of another size or digest; a member that is not a
regular file or directory, is absolute, has a `..` part, or lies outside the pinned paths; a file release.json does
not list, or one it lists that the archive lacks.

Two trust roots (cmux#81933 F1). release.json and the archive are both release assets: whoever can write the
release can replace both, and the hash check above only catches corruption and a half-finished upload. So unpack
also reads, through `gh api`, the git tree of the commit release.json names, which must be main or an ancestor of
main (main is protected and reviewed; a release asset is not), and requires every pinned file's git blob SHA-1 and
executable bit to match it, and the bundle's file list to equal the tree's. A rewritten release must then also
rewrite main.
"""
from __future__ import annotations

import argparse
import gzip
import hashlib
import io
import json
import os
from pathlib import Path, PurePosixPath
import re
import subprocess
import sys
import tarfile

SCHEMA = "gh-merge-green-bundle/v1"
ARCHIVE = "gh-merge-green.tar.gz"
MANIFEST = ".gh-merge-green-release.json"  # release.json as kept inside an unpacked bundle
# What the installed command runs (scripts/install-gh-merge-green.sh PINNED_PATHS).
PINNED_PATHS = ("scripts/gh-merge-green", "scripts/ci", "scripts/gh-merge-green-pinned",
                "scripts/install-gh-merge-green.sh")
REQUIRED = ("scripts/gh-merge-green", "scripts/gh-merge-green-pinned", "scripts/install-gh-merge-green.sh")
SHA_RE = re.compile(r"[0-9a-f]{40}")


class BundleError(Exception):
    pass


def sha256(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def pinned(path: str) -> bool:
    return any(path == p or path.startswith(p + "/") for p in PINNED_PATHS)


def skipped(rel: str) -> bool:
    """A bytecode cache: never bundled (build) nor required from git (git_files), so a tracked one changes nothing."""
    return rel.endswith(".pyc") or "__pycache__" in PurePosixPath(rel).parts


def publish_decision(old: str, new: str, status: str | None) -> tuple[bool, str]:
    """Whether the publish job replaces the bundle at OLD (release.json's sha, "" when none) with one for NEW, given
    GitHub's compare status of OLD...NEW: only when NEW is strictly ahead, so a late or rerun job never moves the bundle
    back to an older main commit, nor over a diverged one."""
    if not old:
        return True, "no bundle yet"
    if old == new:
        return True, "the same commit: re-uploaded, which repairs a half-finished upload"
    if status == "ahead":
        return True, f"{new[:10]} is ahead of {old[:10]}"
    return False, f"the bundle at {old[:10]} is not behind {new[:10]} ({status or 'unknown'}); left it"


def bundle_files(root: Path) -> list[str]:
    files = []
    for top in PINNED_PATHS:
        base = root / top
        if base.is_file():
            files.append(top)
        elif base.is_dir():
            for dirpath, dirnames, names in os.walk(base):
                dirnames[:] = sorted(d for d in dirnames if d != "__pycache__")
                for name in sorted(names):
                    if name.endswith(".pyc"):
                        continue
                    path = Path(dirpath, name)
                    if path.is_symlink() or not path.is_file():
                        raise BundleError(f"{path.relative_to(root)} is not a regular file")
                    files.append(path.relative_to(root).as_posix())
    missing = [p for p in REQUIRED if p not in files]
    if missing:
        raise BundleError(f"{root} has no {', '.join(missing)}")
    return sorted(files)


def build(root: Path, sha: str, out: Path) -> dict:
    if not SHA_RE.fullmatch(sha):
        raise BundleError(f"not a commit SHA: {sha!r}")
    files = bundle_files(root)
    raw = io.BytesIO()
    hashes = {}
    with tarfile.open(fileobj=raw, mode="w", format=tarfile.PAX_FORMAT) as tar:
        for rel in files:
            data = (root / rel).read_bytes()
            hashes[rel] = sha256(data)
            info = tarfile.TarInfo(rel)
            info.size = len(data)
            info.mode = 0o755 if os.access(root / rel, os.X_OK) else 0o644
            info.mtime = 0
            tar.addfile(info, io.BytesIO(data))
    archive = gzip.compress(raw.getvalue(), mtime=0)
    out.mkdir(parents=True, exist_ok=True)
    (out / ARCHIVE).write_bytes(archive)
    release = {"schema": SCHEMA, "sha": sha,
               "archive": {"name": ARCHIVE, "size": len(archive), "sha256": sha256(archive)}, "files": hashes}
    (out / "release.json").write_text(json.dumps(release, indent=1, sort_keys=True) + "\n")
    return release


def read_release(path: Path) -> dict:
    try:
        release = json.loads(path.read_text())
    except (OSError, ValueError) as exc:
        raise BundleError(f"cannot read {path}: {exc}") from exc
    ok = (isinstance(release, dict) and release.get("schema") == SCHEMA and isinstance(release.get("sha"), str)
          and SHA_RE.fullmatch(release["sha"]) and isinstance(release.get("archive"), dict)
          and isinstance(release.get("files"), dict) and release["files"])
    if not ok:
        raise BundleError(f"{path} is not a {SCHEMA} release.json")
    for rel, digest in release["files"].items():
        if not safe_path(rel) or not pinned(rel) or not re.fullmatch(r"[0-9a-f]{64}", str(digest)):
            raise BundleError(f"{path} lists a bad entry: {rel!r}")
    return release


def git_blob_sha1(data: bytes) -> str:
    return hashlib.sha1(b"blob %d\0" % len(data) + data).hexdigest()


def gh_api(gh: str, path: str) -> dict:
    try:
        r = subprocess.run([gh, "api", path], capture_output=True, text=True, timeout=60)
    except (OSError, subprocess.TimeoutExpired) as exc:
        raise BundleError(f"gh api {path}: {exc}") from exc
    if r.returncode != 0:
        raise BundleError(f"gh api {path} exited {r.returncode}: {r.stderr.strip()[:300]}")
    try:
        out = json.loads(r.stdout)
    except ValueError as exc:
        raise BundleError(f"gh api {path}: not JSON") from exc
    if not isinstance(out, dict):
        raise BundleError(f"gh api {path}: not an object")
    return out


def git_files(gh: str, repo: str, sha: str) -> dict:
    """{path: (blob SHA-1, executable)} of the pinned files at sha, read from GitHub's git data, never from the
    release. sha must be main or an ancestor of main: GitHub also serves a fork's commits through this repo."""
    if not SHA_RE.fullmatch(sha) or not re.fullmatch(r"[\w.-]+/[\w.-]+", repo):
        raise BundleError(f"bad commit or repo: {sha!r} {repo!r}")
    status = gh_api(gh, f"repos/{repo}/compare/{sha}...main").get("status")
    if status not in ("ahead", "identical"):
        raise BundleError(f"{sha[:10]} is not on main of {repo} (compare: {status}); a release names only main commits")
    tree = (gh_api(gh, f"repos/{repo}/git/commits/{sha}").get("tree") or {}).get("sha")
    top = gh_api(gh, f"repos/{repo}/git/trees/{tree}") if tree else {}
    scripts = [e.get("sha") for e in top.get("tree", []) if e.get("path") == "scripts" and e.get("type") == "tree"]
    if not scripts:
        raise BundleError(f"{sha[:10]} has no scripts/ tree on GitHub")
    listing = gh_api(gh, f"repos/{repo}/git/trees/{scripts[0]}?recursive=1")
    if listing.get("truncated") is not False:
        raise BundleError(f"GitHub's tree of scripts/ at {sha[:10]} is truncated")
    files = {}
    for e in listing.get("tree", []):
        rel = f"scripts/{e.get('path', '')}"
        if not pinned(rel) or e.get("type") == "tree" or skipped(rel):
            continue
        if e.get("type") != "blob" or e.get("mode") not in ("100644", "100755"):
            raise BundleError(f"{rel} at {sha[:10]} is not a regular file in git")
        files[rel] = (e.get("sha"), e.get("mode") == "100755")
    return files


def check_against_git(seen: dict, want: dict) -> None:
    """Refuse a bundle whose files differ from the commit's own (seen: {path: (body, executable bits)})."""
    extra = sorted(set(seen) - set(want))
    lacking = sorted(set(want) - set(seen))
    if extra or lacking:
        raise BundleError(f"the bundle's files are not its commit's: extra {extra[:3]}, lacking {lacking[:3]}")
    for rel, (body, executable) in sorted(seen.items()):
        blob, git_exec = want[rel]
        if git_blob_sha1(body) != blob:
            raise BundleError(f"{rel}: not the file its commit holds on GitHub (git blob {git_blob_sha1(body)}, "
                              f"commit has {blob}); the release was rewritten")
        if bool(executable) != git_exec:
            raise BundleError(f"{rel}: executable bit differs from its commit")


def safe_path(rel: str) -> bool:
    p = PurePosixPath(rel)
    return bool(rel) and not p.is_absolute() and ".." not in p.parts and "\\" not in rel and p.as_posix() == rel


def unpack(release_json: Path, archive_path: Path, dest: Path, repo: str | None = None,
           gh: str | None = None) -> dict:
    """repo: check every file against GitHub's git tree of the release's commit (the installer always passes it)."""
    release = read_release(release_json)
    data = archive_path.read_bytes()
    want = release["archive"]
    if len(data) != want.get("size") or sha256(data) != want.get("sha256"):
        raise BundleError(f"{archive_path.name}: {len(data)} bytes, SHA-256 {sha256(data)}; release.json "
                          f"wants {want.get('size')} bytes, {want.get('sha256')}")
    if dest.exists():
        raise BundleError(f"{dest} exists; a bundle unpacks into a new directory")
    seen = {}
    with tarfile.open(fileobj=io.BytesIO(data), mode="r:gz") as tar:
        for member in tar.getmembers():
            name = member.name
            if not safe_path(name) or not pinned(name):
                raise BundleError(f"refused member {name!r}: outside the pinned paths")
            if member.isdir():
                continue
            if not member.isreg():
                raise BundleError(f"refused member {name!r}: not a regular file")
            if name in seen:
                raise BundleError(f"refused member {name!r}: listed twice")
            body = tar.extractfile(member).read()
            if release["files"].get(name) != sha256(body):
                raise BundleError(f"{name}: SHA-256 {sha256(body)} is not release.json's")
            seen[name] = (body, member.mode & 0o111)
    missing = sorted(set(release["files"]) - set(seen))
    if missing:
        raise BundleError(f"the archive lacks {len(missing)} file(s) release.json lists, first {missing[0]}")
    for rel in REQUIRED:
        if rel not in seen:
            raise BundleError(f"the bundle has no {rel}")
    if repo is not None:
        check_against_git(seen, git_files(gh or os.environ.get("GH_MERGE_GREEN_GH") or "gh", repo, release["sha"]))
    tmp = dest.with_name(dest.name + ".part")
    if tmp.exists():
        raise BundleError(f"{tmp} exists")
    for rel, (body, executable) in seen.items():
        path = tmp / rel
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(body)
        path.chmod(0o555 if executable else 0o444)
    (tmp / MANIFEST).write_text(release_json.read_text())
    (tmp / MANIFEST).chmod(0o444)
    tmp.rename(dest)
    return release


def verify(snap: Path) -> list[str]:
    release = read_release(snap / MANIFEST)
    wrong = []
    for rel, digest in sorted(release["files"].items()):
        try:
            if sha256((snap / rel).read_bytes()) != digest:
                wrong.append(f"{rel}: changed")
        except OSError:
            wrong.append(f"{rel}: missing")
    for top in PINNED_PATHS:
        base = snap / top
        if base.is_dir():
            for path in base.rglob("*"):
                rel = path.relative_to(snap).as_posix()
                if path.is_file() and "__pycache__" not in path.parts and not rel.endswith(".pyc") \
                        and rel not in release["files"]:
                    wrong.append(f"{rel}: not in the bundle")
    return wrong


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(prog="gh_merge_green_bundle.py")
    sub = parser.add_subparsers(dest="cmd", required=True)
    b = sub.add_parser("build")
    b.add_argument("--root", type=Path, required=True)
    b.add_argument("--sha", required=True)
    b.add_argument("--out", type=Path, required=True)
    u = sub.add_parser("unpack")
    u.add_argument("--release-json", type=Path, required=True)
    u.add_argument("--archive", type=Path, required=True)
    u.add_argument("--dest", type=Path, required=True)
    u.add_argument("--repo", required=True, help="OWNER/NAME whose main holds the commit release.json names")
    v = sub.add_parser("verify")
    v.add_argument("snapshot", type=Path)
    s = sub.add_parser("sha")
    s.add_argument("snapshot", type=Path)
    pd = sub.add_parser("should-publish", help="exit 0 to publish NEW over the release's OLD, 3 to leave it")
    pd.add_argument("--old", default="")
    pd.add_argument("--new", required=True)
    pd.add_argument("--repo", required=True)
    args = parser.parse_args(argv)
    try:
        if args.cmd == "build":
            release = build(args.root, args.sha, args.out)
            print(f"{args.out / ARCHIVE}: {len(release['files'])} files, sha256 {release['archive']['sha256']}")
        elif args.cmd == "unpack":
            release = unpack(args.release_json, args.archive, args.dest, repo=args.repo)
            print(release["sha"])
        elif args.cmd == "should-publish":
            status = None
            if args.old and args.old != args.new:
                try:
                    status = gh_api(os.environ.get("GH_MERGE_GREEN_GH") or "gh",
                                    f"repos/{args.repo}/compare/{args.old}...{args.new}").get("status")
                except BundleError as exc:
                    print(f"gh_merge_green_bundle: {exc}", file=sys.stderr)
            ok, why = publish_decision(args.old, args.new, status)
            print(why)
            return 0 if ok else 3
        elif args.cmd == "verify":
            wrong = verify(args.snapshot)
            for line in wrong[:20]:
                print(line, file=sys.stderr)
            return 1 if wrong else 0
        else:
            print(read_release(args.snapshot / MANIFEST)["sha"])
    except BundleError as exc:
        print(f"gh_merge_green_bundle: {exc}", file=sys.stderr)
        return 2
    return 0


if __name__ == "__main__":
    sys.exit(main())
