#!/usr/bin/env python3
"""Publish cmux-infra's `stable` as the `ci-infra/stable` branch of manaflow-ai/cmux, the one thing cmux's jobs read.

Leo, 2026-12-08: "man ok i want us to not need ot rely on this tho" and "we should have better solutions which dont
require this sync ceremony". The files are exactly what cmux carried in git until now (scripts/ci/**, the CI guard
tests, minus infra-only.txt), so the branch is as public as that copy was: a fork pull request or a hosted runner
fetches it anonymously, with no token, no secret and no access to the private cmux-infra. Nobody opens a PR for it.

  publish_stable.py [--cache DIR] [--dry-run]

One idempotent pass, run by the cmux-pin-bump role's timer (tools/cmux_pin_bump_timer.py) with the bot identity that
used to open the pin PR: fetch cmux-infra `stable` (cmux/advance_stable.py moves it when cmux-guards is green), build
a tree of its cmux/scripts/ci, cmux/tests and cmux/staged, add `scripts/ci/infra_overlay.py` (the reader) and `.cmux-infra-sha`, and
push one fast-forward commit on top of the branch's head. The branch keeps history, so a rollback (moving `stable`
back) publishes the older tree as a new commit; nothing is ever force-pushed. The same tree as the head: no commit.
Only the bot may push the branch (a branch rule; see RFD 0284).

  publish_stable.py move --ref {ci-stable,stable} (--sha SHA | --rollback SHA) [--repo DIR] [--public DIR]

The one writer of cmux-infra's own ci-stable and stable refs (RFD 0284 amendment 2). It runs the public scan first; on
any hit the ref holds where it is, each hit is named as a file:line error annotation, and the exit is 1 (the next green
commit without the hit moves it). Only then is the ref moved, forward only: ci_stable.advance (force false) for
ci-stable, advance_stable.main (a passed cmux-guards push run, a fast-forward) for stable. --rollback, stable only, is
the one forced move. Before this, cmux-guards.yml moved ci-stable with no scan at all while cmux-stable.yml scanned
stable; test_stable_refs_one_writer.py fails on any workflow that moves either ref another way.
"""
from __future__ import annotations

import argparse
import os
import re
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

INFRA, CMUX, BRANCH = "manaflow-ai/cmux-infra", "manaflow-ai/cmux", "ci-infra/stable"
SHA_FILE = ".cmux-infra-sha"
READER = "scripts/ci/infra_overlay.py"
# cmux/staged: infra-reviewed copies of a cmux pull request's guarded test edits (scripts/ci/staged_tests.py); a cmux
# job keeps its own tests/X where it holds a staged copy's exact bytes.
SOURCES = ("cmux/scripts/ci", "cmux/tests", "cmux/staged")


def git(repo: Path, *args: str, env: dict | None = None, inp: bytes | None = None, check: bool = True,
        timeout: int = 600) -> str:
    p = subprocess.run(["git", "-C", str(repo), *args], capture_output=True, input=inp, timeout=timeout,
                       env={**os.environ, "GIT_TERMINAL_PROMPT": "0", **(env or {})})
    if check and p.returncode:
        raise SystemExit(f"publish_stable: git {' '.join(args[:3])}: {p.stderr.decode(errors='replace').strip()[-400:]}")
    return p.stdout.decode(errors="replace").strip() if p.returncode == 0 else ""


def listing(repo: Path, sha: str) -> list[tuple[str, str, str]]:
    """[(mode, blob, path in cmux)] for the files cmux carries: the sources under cmux/, less infra-only.txt."""
    only = set()
    f = git(repo, "show", f"{sha}:cmux/infra-only.txt", check=False)
    for line in f.splitlines():
        if line.strip() and not line.startswith("#"):
            only.add(line.strip())
    out = []
    raw = subprocess.run(["git", "-C", str(repo), "ls-tree", "-r", "-z", sha, "--", *SOURCES],
                         capture_output=True, check=True).stdout.decode(errors="replace")
    for ent in filter(None, raw.split("\0")):
        meta, _, path = ent.partition("\t")
        mode, kind, blob = meta.split()
        rel = path[len("cmux/"):]
        if kind != "blob" or "__pycache__" in rel.split("/") or rel.endswith(".pyc") or rel in only:
            continue
        out.append((mode, blob, rel))
    return out


def build_tree(repo: Path, sha: str) -> str:
    files = listing(repo, sha)
    reader = git(repo, "rev-parse", f"{sha}:cmux/infra_overlay.py")
    marker = git(repo, "hash-object", "-w", "--stdin", inp=(sha + "\n").encode())
    entries = {rel: (mode, blob) for mode, blob, rel in files}
    entries[READER] = ("100755", reader)
    entries[SHA_FILE] = ("100644", marker)
    with tempfile.TemporaryDirectory() as tmp:
        env = {"GIT_INDEX_FILE": str(Path(tmp) / "index")}
        lines = "".join(f"{m} {b}\t{p}\n" for p, (m, b) in sorted(entries.items()))
        git(repo, "update-index", "--add", "--index-info", env=env, inp=lines.encode())
        return git(repo, "write-tree", env=env)


REFS = ("ci-stable", "stable")
FULL_SHA = re.compile(r"[0-9a-f]{40}")


def refresh_ref(repo: Path, url: str, source: str, destination: str, *, shallow: bool = False) -> str:
    """Reuse an immutable local commit only after a fresh exact remote ref advertisement.

    A changed, missing or unreadable ref takes the ordinary fetch path. This
    avoids repeated fetch negotiations on healthy publisher polls, without
    trusting a cached ref or weakening the subsequent full tree comparison.
    """
    local = git(repo, "rev-parse", "-q", "--verify", f"{destination}^{{commit}}", check=False)
    if FULL_SHA.fullmatch(local):
        try:
            remote = git(repo, "ls-remote", "--exit-code", "--refs", url, source, check=False, timeout=15)
        except (OSError, subprocess.TimeoutExpired):
            remote = ""
        if remote == f"{local}\t{source}":
            return local
    git(repo, "fetch", "-q", "--no-tags", *(["--depth", "1"] if shallow else []),
        url, f"+{source}:{destination}")
    return git(repo, "rev-parse", "--verify", f"{destination}^{{commit}}")


def annotate(hit: str) -> str:
    """One public_scan hit ('rel:line: why', rel under cmux/ here) as a GitHub error annotation on its file and line."""
    rel, _, rest = hit.partition(":")
    line, _, why = rest.partition(":")
    if not line.isdigit():
        return f"::error::public scan: {hit}"
    return f"::error file=cmux/{rel},line={line}::public scan: {why.strip()}"


def move(argv: list[str], scan=None, advance_ci=None, advance_stable_main=None) -> int:
    """`move`: scan, then move ci-stable or stable forward (see the module docstring). Returns the exit code."""
    ap = argparse.ArgumentParser(prog="publish_stable.py move")
    ap.add_argument("--ref", choices=REFS, required=True)
    g = ap.add_mutually_exclusive_group(required=True)
    g.add_argument("--sha")
    g.add_argument("--rollback", help="stable only: point it at this earlier commit (forced; the scan still runs)")
    ap.add_argument("--repo", default=".")
    ap.add_argument("--public", default=None, help="a checkout of public cmux: lines already there are excused")
    a = ap.parse_args(argv)
    if a.rollback and a.ref != "stable":
        ap.error("--rollback moves stable only; ci-stable only moves forward")
    repo = Path(a.repo)
    sha = a.sha or a.rollback
    if not FULL_SHA.fullmatch(sha):
        sha = git(repo, "rev-parse", "--verify", f"{sha}^{{commit}}")
    here = str(Path(__file__).resolve().parent)
    if here not in sys.path:
        sys.path.insert(0, here)
    if scan is None:
        import public_scan  # noqa: PLC0415
        scan = public_scan.hits
    counts: dict = {}
    found = scan(repo, sha, Path(a.public) if a.public else None, counts)
    if found:
        for hit in found:
            print(annotate(hit))
        line = (f"{a.ref} holds: {len(found)} public-scan hit(s) at {sha[:12]} ({counts.get('excused', 0)} excused: "
                f"already public in cmux); the next green commit without them moves it")
        print(f"publish_stable: {line}", file=sys.stderr)
        summary = os.environ.get("GITHUB_STEP_SUMMARY")
        if summary:
            with open(summary, "a") as f:
                f.write(f"{line}\n\n" + "".join(f"- `{h}`\n" for h in found))
        return 1
    if a.ref == "ci-stable":
        if advance_ci is None:
            import ci_stable  # noqa: PLC0415
            advance_ci = ci_stable.advance
        ok, line = advance_ci(os.environ.get("GITHUB_REPOSITORY", INFRA), sha)
        print(f"ci-stable: {line}")
        summary = os.environ.get("GITHUB_STEP_SUMMARY")
        if summary:
            with open(summary, "a") as f:
                f.write(f"ci-stable: {line}\n")
        return 0 if ok else 1
    if advance_stable_main is None:
        import advance_stable  # noqa: PLC0415
        advance_stable_main = advance_stable.main
    return advance_stable_main(["--rollback", sha] if a.rollback else ["--sha", sha])


def usable_mirror(mirror: Path) -> bool:
    """True when git can open MIRROR as a repository (a HEAD and a config, not only an objects directory)."""
    p = subprocess.run(["git", "-C", str(mirror), "rev-parse", "--git-dir"], capture_output=True, timeout=30,
                       env={**os.environ, "GIT_TERMINAL_PROMPT": "0"}, stdin=subprocess.DEVNULL)
    return p.returncode == 0


def refresh_public_mirror(cache: Path, url: str | None = None, timeout: int = 180) -> str:
    """Fetch cmux feat-cmux-next into CACHE's cmux mirror, the baseline public_copy reads. '' on success, else why.

    2026-12-11: pin_bump.py was the only thing that fetched this mirror, and the timer stopped running it when the pin
    retired (cmux-infra#4106, 2026-12-10). The baseline froze, so lines cmux made public after that (tests ported
    verbatim in cmux-infra#4955) counted as new hits: 39 hits at 1a4dc90a0547 held ci-infra/stable at bae0bde0abea
    from 03:38Z while ci-stable moved on, and cmux PRs kept failing on fixes merged here. The publish now refreshes its
    own baseline. A failed fetch keeps the old mirror (a stale baseline excuses less, never more). Detector:
    test_publish_stable_baseline.py test_the_publish_refreshes_its_baseline_from_cmux."""
    mirror = cache / "cmux"
    ref = "+refs/heads/feat-cmux-next:refs/remotes/origin/feat-cmux-next"
    env = {**os.environ, "GIT_TERMINAL_PROMPT": "0"}
    try:
        if (mirror / "objects").is_dir() and not usable_mirror(mirror):
            # 2026-12-13: the cmux21 mirror lost HEAD and config but kept objects/, so this test passed, every fetch and
            # archive failed ("not a git repository"), and the scan ran strict: lines cmux already carries became hits
            # and held ci-infra/stable from 19:34Z (land gates read a stale overlay). A mirror git cannot open is
            # cleared and cloned again; it is a cache this script owns. Detector:
            # test_publish_stable_baseline.py test_a_mirror_git_cannot_open_is_cloned_again.
            shutil.rmtree(mirror, ignore_errors=True)
        if not (mirror / "objects").is_dir():
            mirror.parent.mkdir(parents=True, exist_ok=True)
            p = subprocess.run(["git", "clone", "-q", "--bare", "--filter=blob:none", "--depth", "1", "--single-branch",
                                "-b", "feat-cmux-next", url or f"https://github.com/{CMUX}.git", str(mirror)],
                               capture_output=True, text=True, timeout=timeout, env=env, stdin=subprocess.DEVNULL)
            if p.returncode:
                return f"clone {CMUX}: {p.stderr.strip()[-300:]}"
            # A fresh blobless clone has no blobs: public_copy's archive would fetch them one by one and run past its
            # 120 s bound (2026-12-13, the first pass after the re-clone). One batch fetch here; a git without
            # backfill falls back to the lazy path.
            subprocess.run(["git", "-C", str(mirror), "backfill"], capture_output=True, timeout=timeout, env=env,
                           stdin=subprocess.DEVNULL)
        has_origin = subprocess.run(["git", "-C", str(mirror), "remote", "get-url", "origin"], capture_output=True,
                                    timeout=30, env=env).returncode == 0
        src = "origin" if has_origin and not url else (url or f"https://github.com/{CMUX}.git")
        p = subprocess.run(["git", "-C", str(mirror), "fetch", "-q", "--no-tags", src, ref], capture_output=True,
                           text=True, timeout=timeout, env=env, stdin=subprocess.DEVNULL)
        return "" if p.returncode == 0 else f"fetch {CMUX} feat-cmux-next: {p.stderr.strip()[-300:]}"
    except (OSError, subprocess.TimeoutExpired) as error:
        return f"refresh {CMUX} mirror: {error}"[:300]


def public_copy(cache: Path, dest: Path) -> Path | None:
    """cmux feat-cmux-next's scripts/ci and tests, from the cmux mirror in CACHE (the same tick fetched it just
    before this runs), extracted into DEST: the public baseline the pull request's scan, cmux-stable.yml and `move` all
    pass as --public. None without the mirror, and the scan is then strict.

    2026-12-09: this pass scanned with no baseline at all, so lines public cmux already carried, which the pull request's
    public-scan job had excused, held ci-infra/stable here twice (side_lane_placement.py, 7 hits at 8f66ede9d15e,
    after #3504 passed its scan). Detector: test_publish_stable_baseline.py.
    """
    mirror = cache / "cmux"
    if not (mirror / "objects").is_dir():
        return None
    p = subprocess.run(["bash", "-o", "pipefail", "-c", 'git -C "$1" archive "$2" scripts/ci tests | tar -x -C "$3"',
                        "_", str(mirror), "refs/remotes/origin/feat-cmux-next", str(dest)], capture_output=True, timeout=120)
    return dest if p.returncode == 0 else None


def main(argv: list[str] | None = None) -> int:
    argv = sys.argv[1:] if argv is None else argv
    if argv[:1] == ["move"]:
        return move(argv[1:])
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("--cache", default=str(Path.home() / ".cache" / "cmux-infra-pin"))
    ap.add_argument("--dry-run", action="store_true")
    a = ap.parse_args(argv)
    repo = Path(a.cache) / "cmux-infra"
    if not (repo / "objects").is_dir() and not (repo / ".git").exists():
        repo.parent.mkdir(parents=True, exist_ok=True)
        subprocess.run(["git", "init", "-q", "--bare", str(repo)], check=True)
    sha = refresh_ref(repo, f"https://github.com/{INFRA}.git", "refs/heads/stable", "refs/heads/stable")
    fresh_head = True
    try:
        head = refresh_ref(repo, f"https://github.com/{CMUX}.git", f"refs/heads/{BRANCH}",
                           f"refs/cmux/{BRANCH}", shallow=True)
    except SystemExit:
        # A missing branch or unavailable remote still takes the existing scan
        # and publication path. A cached ref alone cannot establish a no-op.
        fresh_head = False
        head = git(repo, "rev-parse", "-q", "--verify", f"refs/cmux/{BRANCH}", check=False)
    tree = build_tree(repo, sha)
    published_tree = git(repo, "rev-parse", f"{head}^{{tree}}") if head else ""
    if fresh_head and published_tree == tree:
        print(f"{BRANCH} already holds cmux-infra stable {sha[:12]}")
        return 0
    sys.path.insert(0, str(Path(__file__).resolve().parent))
    import public_scan  # noqa: PLC0415
    counts: dict = {}
    stale = refresh_public_mirror(Path(a.cache))
    if stale:
        print(f"publish_stable: baseline not refreshed, scanning with the cached one: {stale}", file=sys.stderr)
    with tempfile.TemporaryDirectory(prefix="publish-stable-public-") as tmp:
        baseline = public_copy(Path(a.cache), Path(tmp))
        if baseline is None:
            print("publish_stable: no public cmux baseline (the cmux mirror could not be read); the scan is strict, "
                  "so lines cmux already carries count as hits", file=sys.stderr)
        found = public_scan.hits(repo, sha, baseline, counts)
    if found:
        print(f"publish_stable: {len(found)} public-scan hit(s) at {sha[:12]} ({counts.get('excused', 0)} excused: "
              f"already public in cmux); {BRANCH} stays where it is:\n  " + "\n  ".join(found[:20]), file=sys.stderr)
        return 1
    if head and published_tree == tree:
        print(f"{BRANCH} already holds cmux-infra stable {sha[:12]}")
        return 0
    env = {"GIT_AUTHOR_NAME": "cmux-ci-bot", "GIT_AUTHOR_EMAIL": "cmux-ci-bot@users.noreply.github.com",
           "GIT_COMMITTER_NAME": "cmux-ci-bot", "GIT_COMMITTER_EMAIL": "cmux-ci-bot@users.noreply.github.com"}
    msg = f"cmux-infra stable {sha}\n\nPublished by cmux-infra cmux/publish_stable.py; edit the files in {INFRA}.\n"
    commit = git(repo, "commit-tree", tree, *(["-p", head] if head else []), "-m", msg, env=env)
    if a.dry_run:
        print(f"would publish {commit[:12]} (stable {sha[:12]}) onto {head[:12] or 'a new branch'}")
        return 0
    git(repo, "push", "-q", f"https://github.com/{CMUX}.git", f"{commit}:refs/heads/{BRANCH}")
    print(f"{BRANCH}: {head[:12] or '(new)'} -> {commit[:12]} (cmux-infra stable {sha[:12]})")
    return 0


if __name__ == "__main__":
    sys.exit(main())
