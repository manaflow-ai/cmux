#!/usr/bin/env python3
"""Does an older cmux-tui client serve every daemon capability the app at the build commit needs?

nightly.yml's resolve step (scripts/ci/nightly-steps/resolve-tree-pending.sh) picks a fallback
client: the newest published cmux-tui tree, used when the build commit's own tree is still
publishing after the compile. A daemon capability added since that tree (a PR that adds it to the
daemon and to plans/cmux-next/daemon-capabilities.json together) is missing from the fallback, and
"Bundle the cmux-tui client" fails at check-daemon-capabilities.sh --static-only after the whole
build: run 44975559258 (2026-11-22) bundled client 602f51e1, 24 commits behind, and failed 20 min in
on `language-packs-v1` (#45928).

This answers at resolve time from git alone, with no binary: the capability strings the daemon
source defines (check-app-capability-references.py's rust_capabilities: cmux-tui-core and the crates
it depends on) at the build commit and at the client's source commit. A capability the app lists
(required or optional, less the runtime-only set) that the build commit's daemon defines and the client's does not is one the
client cannot serve. Comparing two reads of the same parser keeps it exact: a capability the parser
cannot see is missed on both sides, so it never refuses a client on its own.

It is the one fallback-tree check: the nightly-next tick (older-tree-for-tip.sh, before it promotes a
commit on an older tree), the nightly's resolver (resolve-tree-pending.sh) and the bundle step
(app-bundle-cmux-tui-client.sh, before it installs a fallback) all ask it, and "needed" is
scripts/cmux-next/daemon_capability_needs.py's, the set check-daemon-capabilities.sh --static-only
holds the installed tree to. Run 46250330635 (2026-11-29) showed the cost of two rules: the tick
promoted on a tree with the tip's daemon-capabilities.json, the bundle refused that tree at the
static check, and the step waited the whole 1800 s budget for the tip's own tree.

--app-references DIR also runs check-app-capability-references.py on DIR, a checkout of the app
commit (check-daemon-capabilities.sh runs it first, on the build checkout). When it fails no tree
can pass the bundle's check, the build commit's own tree included: exit 3, so a caller fails or
skips at once instead of waiting for another tree (run 46250330635's refusal was this one).
It runs after the manifest comparison, so a tree that lacks a capability still exits 1 with what it
lacks; the app's own tree lacks none, so asking with the build commit as the client gives 3.
A DIR without the app's Swift or the daemon's Rust sources skips it, as check-daemon-capabilities.sh does.

Usage: nightly_fallback_covers.py --app-commit SHA --client-commit SHA [--repo DIR] [--app-references DIR]
Prints `missing=<comma list>` (empty when it covers). Exit 0: covers; 1: it lacks one or more;
2: could not tell (a commit's objects are not here, or a source read failed); 3: the app at DIR
fails check-app-capability-references.py, so no tree fits it.
"""
from __future__ import annotations

import argparse
import importlib.util
import json
import subprocess
import sys
import tempfile
from pathlib import Path
import os
sys.path.append(os.path.join(os.path.dirname(os.path.abspath(__file__)), '../cmux-next'))
try:
    from safe_log import safe_print  # noqa: E402  (a line in a cleanup path never skips the kill)
except ImportError:  # a copy of this script outside scripts/: the same helper (scripts/cmux-next/safe_log.py)
    def safe_print(*args, **kwargs):
        try:
            print(*args, **kwargs)
        except (BrokenPipeError, OSError, ValueError):
            pass

HERE = Path(__file__).resolve().parent
CAPABILITIES = "plans/cmux-next/daemon-capabilities.json"


def needs():
    spec = importlib.util.spec_from_file_location(
        "daemon_capability_needs", HERE.parent / "cmux-next" / "daemon_capability_needs.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def start_app_references(checkout: Path) -> subprocess.Popen | None:
    """Start check-app-capability-references.py on the app at `checkout` (None when the checkout lacks the
    sources it reads). It runs beside the two source reads: run 47451759537 spent a third of this
    script's time waiting on it after them."""
    if not ((checkout / "Packages/macOS/CmuxNext/Sources").is_dir()
            and (checkout / "cmux-tui/crates/cmux-tui-core").is_dir()):
        return None
    script = HERE.parent / "cmux-next" / "check-app-capability-references.py"
    return subprocess.Popen([sys.executable, "-I", str(script), "--repo", str(checkout)],
                            stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, start_new_session=True)


def app_references_fail(started: subprocess.Popen | None) -> str | None:
    """check-app-capability-references.py's complaint about the app, or None when it passes
    (or the checkout lacks the sources it reads)."""
    if started is None:
        return None
    try:
        stdout, stderr = started.communicate(timeout=300)
    except subprocess.TimeoutExpired:
        started.kill()
        started.communicate()
        raise
    if started.returncode == 0:
        return None
    lines = (stderr + stdout).strip().splitlines()
    return lines[-1] if lines else f"exit {started.returncode}"


def checker():
    spec = importlib.util.spec_from_file_location(
        "check_app_capability_references", HERE.parent / "cmux-next" / "check-app-capability-references.py")
    module = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = module  # its @dataclass looks its module up
    spec.loader.exec_module(module)
    return module


def git(repo: Path, *args: str, data: bytes | None = None) -> bytes:
    return subprocess.run(["git", "-C", str(repo), *args], input=data, capture_output=True, check=True).stdout


def read_blobs(repo: Path, commit: str, names: list[str], root: Path) -> None:
    """Write `commit`'s blobs at `names` under `root` (one cat-file --batch)."""
    if not names:
        return
    blobs = git(repo, "cat-file", "--batch", data="".join(f"{commit}:{n}\n" for n in names).encode())
    at = 0
    for name in names:
        header_end = blobs.index(b"\n", at)
        header = blobs[at:header_end].split()
        if len(header) < 3 or header[1] != b"blob":
            raise RuntimeError(f"{commit}:{name} is not a blob")
        size = int(header[2])
        path = root / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(blobs[header_end + 1:header_end + 1 + size])
        at = header_end + 1 + size + 1


def daemon_capabilities(repo: Path, commit: str, refs) -> set[str]:
    """The capability strings the daemon source of `commit` defines, read from git into a scratch tree.

    Only what rust_capabilities reads is written: the Cargo.toml files first (daemon_source_roots reads
    the workspace's and cmux-tui-core's), then the .rs files under the roots they name. Writing every
    crate's sources (about 15,000 files a commit, then removing them) was most of this script's time:
    "fallback capabilities" took 43 s of resolve-nightly-cmux-tui-client in run 47451759537 (2026-12-05),
    ahead of nightly-next-one.
    """
    names = git(repo, "ls-tree", "-r", "-z", "--name-only", commit, "--", "cmux-tui/Cargo.toml", "cmux-tui/crates")
    names = [n for n in names.decode().split("\0") if n]
    tomls = [n for n in names if n.endswith("Cargo.toml")]
    sources = [n for n in names if n.endswith(".rs")]
    if not sources:
        raise RuntimeError(f"{commit} has no cmux-tui sources")
    with tempfile.TemporaryDirectory(prefix="fallback-caps.") as scratch:
        root = Path(scratch)
        read_blobs(repo, commit, tomls, root)
        # daemon_source_roots keeps a crate only when its src directory exists.
        for directory in {str(Path(n).parent) for n in sources}:
            (root / directory).mkdir(parents=True, exist_ok=True)
        roots = [str(r.relative_to(root)) + "/" for r in refs.daemon_source_roots(root)]
        read_blobs(repo, commit, [n for n in sources if n.startswith(tuple(roots))], root)
        return set(refs.rust_capabilities(root))


def references_refuse(args: argparse.Namespace, started: subprocess.Popen | None) -> bool:
    """With --app-references: True (after saying why) when check-app-capability-references.py refuses the app."""
    if args.app_references is None:
        return False
    try:
        complaint = app_references_fail(started)
    except (OSError, subprocess.TimeoutExpired) as error:
        print(f"nightly_fallback_covers: could not run check-app-capability-references.py: {error}", file=sys.stderr)
        return False
    if complaint is None:
        return False
    print(f"nightly_fallback_covers: the app at {args.app_commit[:12]} fails check-app-capability-references.py, "
          f"so no cmux-tui tree passes the bundle's check: {complaint}", file=sys.stderr)
    return True


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--app-commit", required=True)
    parser.add_argument("--client-commit", required=True)
    parser.add_argument("--repo", type=Path, default=Path.cwd())
    parser.add_argument("--app-references", type=Path, default=None)
    args = parser.parse_args()
    started = None
    if args.app_references is not None:
        try:
            started = start_app_references(args.app_references)
        except OSError as error:
            safe_print(f"nightly_fallback_covers: could not run check-app-capability-references.py: {error}", file=sys.stderr)
    try:
        refs = checker()
        app = json.loads(git(args.repo, "show", f"{args.app_commit}:{CAPABILITIES}"))
        needed = needs().needed(app)
        at_app = daemon_capabilities(args.repo, args.app_commit, refs)
        at_client = daemon_capabilities(args.repo, args.client_commit, refs)
    # Any read failure (rust_capabilities exits when it finds none) is "could not tell", never "lacks".
    except (Exception, SystemExit) as error:
        detail = error.stderr.decode(errors="replace").strip() if isinstance(error, subprocess.CalledProcessError) else error
        safe_print(f"nightly_fallback_covers: could not read the sources: {detail}", file=sys.stderr)
        safe_print("missing=")
        return 3 if references_refuse(args, started) else 2
    missing = sorted((needed & at_app) - at_client)
    safe_print("missing=" + ",".join(missing))
    if missing:
        if started is not None:
            started.kill()
            started.communicate()
        safe_print(f"nightly_fallback_covers: the client at {args.client_commit[:12]} does not define "
                   f"{', '.join(missing)}, which the app at {args.app_commit[:12]} needs", file=sys.stderr)
        return 1
    # The references check comes after the manifest so a tree that lacks a capability is named with it
    # (exit 1, skip it); the app's own tree lacks none, so the bundle step's own-tree probe still gets 3.
    if references_refuse(args, started):
        return 3
    safe_print(f"nightly_fallback_covers: the client at {args.client_commit[:12]} defines every one of the "
               f"{len(needed & at_app)} listed capabilities the app's daemon source defines", file=sys.stderr)
    return 0


if __name__ == "__main__":
    sys.exit(main())
