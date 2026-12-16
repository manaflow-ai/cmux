#!/usr/bin/env python3
"""The public scan over what cmux-infra publishes to cmux's public ci-infra/stable branch.

Leo, 2026-12-08: "we should have better solutions which dont require this sync ceremony". cmux is public, so the
files published there must pass the scan a public PR body passes (tools/public_body_guard.py: a fleet host's name or
address, an agent link, a private project's name, a pasted transcript id). The first run over cmux-infra main found
fleet-host literals and private-project names in the CI scripts and tests; those fail cmux's own public scan today.

  public_scan.py --repo GIT_DIR --sha SHA [--public DIR] [--private-names FILE]    exit 1 and name path:line per hit when anything matches

--public DIR: a checkout of public cmux (feat-cmux-next). A hit whose line is already in public cmux at the same path
(digit runs aside: a count or a line number is not private) publishes nothing new, so it is excused and counted, not
refused. 2026-12-09: the scan refused every stable move since #3130 on 106 hits, 101 of them lines public cmux's own
copy already carried, so stable sat at 70edb281 while cmux CI's NIGHTLY read the interim ci-stable. A new exposure still
refuses; the old ones are a sweep of their own (Leo, 2026-12-08: "man ok i want us to not need ot rely on this tho").

Used twice: .github/workflows/cmux-stable.yml refuses to move `stable` onto a commit that fails it, and
cmux/publish_stable.py refuses to push the branch when its own tree fails it. The file list is the one publish_stable
builds (scripts/ci and tests, less infra-only.txt, no other path), so nothing outside it is read or published.
The scanner and the fleet registry are read from the same commit (git archive of tools/ and the registry).
"""
from __future__ import annotations

import argparse
import runpy
import re
import subprocess
import sys
import tempfile
from collections.abc import Iterable, Iterator
from functools import lru_cache
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import publish_stable  # noqa: E402

REGISTRY = "vendor/leo-workspace/machines/fleet-registry.json"


DIGITS = re.compile(r"\d+")

# The host shapes public cmux's own private-names guard refuses (cmuxterm-hq tools/agent-guards/private_names.py
# HOST_PATTERNS). The fleet registry lacks bare numbered aliases and runner-label embeddings such as
# glaeda-runner-cmux12-..., which reached public cmux through the ci pin (cmux#78838) although this scan passed.
# Kept here, not in public_body_guard.leaks: that one is a PR-text guard with a longer-word oracle of its own.
HOST_SHAPES = re.compile(
    r"\bbig[-_]red\b|\bair[-_]blue\b|\bcosmic[-_]gr[ae]y\b|\bhuge[-_]blue\b"
    r"|\bcmux(?:1\d|2\d|3[0-4])(?:s-mac-mini|-bench)?\b|\bcmux\d*s-mac-mini(?:-\d+)?\b"
    r"|\bcmux-austin-mini-\d+\b|\bcmux-lawrences-mac-mini\b|\baws-m4pro-\d+\b|\bcherry[-_]chi-\d+\b"
    r"|\bovh-\d+\b|\bhetzner-\d+\b|\bdatapacket-\d+\b|\bberyl-\d+\b"
    r"|\bgcp-(?:agent|codex)-lane-\w+\b|\bfs-agent-lane-\d+\b|\blane-vm-\d+\b", re.I)


def norm(line: str) -> str:
    return DIGITS.sub("0", line)


def public_lines(public: Path | None, rel: str) -> set[str] | None:
    """The digit-normalised lines of REL in the public cmux checkout PUBLIC, or None (no checkout, no such file)."""
    if public is None:
        return None
    f = public / rel
    try:
        return {norm(l) for l in f.read_text(errors="replace").splitlines()} if f.is_file() else None
    except OSError:
        return None


STAGED_COPY = re.compile(r"\.pr-\d+\.staged$")


def public_path(rel: str) -> str:
    """The public cmux path a published file's lines are excused against: staged/tests/X and each further staged copy
    staged/tests/X.pr-N.staged (staged_tests.py, cmux-infra#6941) are versions of tests/X. 2026-12-13: four staged
    copies of cmux#76370 and #82009 refused on lines public cmux's tests/X already carried."""
    return STAGED_COPY.sub("", rel.removeprefix("staged/"))


def excused(line: str, public: set[str] | None) -> bool:
    """Whether LINE is already public: the same line (digits aside) at the same path in public cmux."""
    return public is not None and norm(line) in public


# cmux#78831 (2026-12-10): public cmux's private-names check reads cmuxterm-hq tools/agent-guards/private_names.py,
# a list that lives only there (its host patterns are wider than the fleet registry). Three comment lines from #3792
# passed this scan and failed that check after the pin bump. --private-names FILE applies the same list here, so the
# sync refuses them first. The list never prints: a hit says only where.
NAME_WHY = "a private name (cmuxterm-hq private_names)"


def load_names(path: Path):
    """private_names.py's MATCH regex from PATH; exits when PATH cannot be read (a leak never passes for want of a
    read, as private_names.py itself says)."""
    try:
        return runpy.run_path(str(path), run_name="private_names_list")["MATCH"]
    except (OSError, KeyError, SyntaxError) as e:
        raise SystemExit(f"public_scan: --private-names {path}: unreadable ({type(e).__name__}); refusing")


def name_hits(line: str, match) -> list[str]:
    return [NAME_WHY] if match is not None and match.search(line) else []


def batch_blobs(repo: Path, blobs: Iterable[str]) -> Iterator[bytes]:
    """Read exact Git blobs through one process, refusing incomplete responses."""
    with tempfile.TemporaryFile() as requests:
        requested = list(blobs)
        for blob in requested:
            requests.write(blob.encode("ascii") + b"\n")
        requests.seek(0)
        with subprocess.Popen(["git", "-C", str(repo), "cat-file", "--batch"],
                              stdin=requests, stdout=subprocess.PIPE,
                              stderr=subprocess.DEVNULL) as proc:
            try:
                stream = proc.stdout
                assert stream is not None
                for blob in requested:
                    header = stream.readline().split()
                    if len(header) != 3 or header[:2] != [blob.encode("ascii"), b"blob"]:
                        raise ValueError(f"Git did not return requested blob {blob}")
                    size = int(header[2])
                    if size < 0:
                        raise ValueError("negative Git blob size")
                    data = stream.read(size)
                    if len(data) != size or stream.read(1) != b"\n":
                        raise ValueError(f"incomplete Git blob {blob}")
                    yield data
                if stream.read(1) or proc.wait() != 0:
                    raise ValueError("incomplete Git batch response")
            finally:
                if proc.poll() is None:
                    proc.kill()


def hits(repo: Path, sha: str, public: Path | None = None, counts: dict | None = None,
         names=None) -> list[str]:
    with tempfile.TemporaryDirectory(prefix="public-scan-") as tmp:
        ar = subprocess.run(f"git -C '{repo}' archive {sha} tools {REGISTRY} | tar -x -C '{tmp}'", shell=True,
                            capture_output=True)
        if ar.returncode:
            return [f"(scanner unavailable at {sha[:12]}: {ar.stderr.decode(errors='replace').strip()[-200:]})"]
        sys.path.insert(0, f"{tmp}/tools")
        try:
            import public_body_guard as g  # noqa: PLC0415
            hosts = g.names(Path(tmp) / REGISTRY)

            def reasons(line: str) -> tuple[str, ...]:
                whys = g.leaks(line, env={}, hosts=hosts) + name_hits(line, names)
                if HOST_SHAPES.search(line) and not any(w.startswith("fleet host") for w in whys):
                    whys.append("a fleet host name (public_scan.HOST_SHAPES, as cmux's private-names guard)")
                return tuple(whys)

            # Reuse exact lines only within this scanner and registry snapshot.
            # Keep long generated lines out and decide exemptions at each path below.
            cached_reasons = lru_cache(maxsize=16384)(reasons)
            out = []
            files = publish_stable.listing(repo, sha)
            for index, data in enumerate(batch_blobs(repo, (blob for _, blob, _ in files))):
                _, _, rel = files[index]
                text = data.decode(errors="replace")
                pub = None
                for n, line in enumerate(text.splitlines(), 1):
                    whys = cached_reasons(line) if len(line) <= 512 else reasons(line)
                    if not whys:
                        continue
                    pub = public_lines(public, public_path(rel)) if pub is None else pub
                    if excused(line, pub):
                        if counts is not None:
                            counts["excused"] = counts.get("excused", 0) + len(whys)
                        continue
                    for why in whys:
                        out.append(f"{rel}:{n}: {why}")
            return out
        except (OSError, ValueError, subprocess.SubprocessError) as error:
            return [f"(scanner unavailable at {sha[:12]}: {type(error).__name__}; refusing)"]
        finally:
            sys.path.remove(f"{tmp}/tools")
            sys.modules.pop("public_body_guard", None)


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("--repo", default=str(HERE.parent))
    ap.add_argument("--sha", default="HEAD")
    ap.add_argument("--public", default=None, help="a checkout of public cmux: lines already there are excused")
    ap.add_argument("--private-names", default=None,
                    help="cmuxterm-hq tools/agent-guards/private_names.py: its MATCH is a hit too")
    a = ap.parse_args(argv)
    repo = Path(a.repo)
    sha = subprocess.run(["git", "-C", str(repo), "rev-parse", a.sha], capture_output=True, text=True).stdout.strip()
    counts: dict = {}
    names = load_names(Path(a.private_names)) if a.private_names else None
    found = hits(repo, sha, Path(a.public) if a.public else None, counts, names)
    for h in found:
        print(h)
    print(f"public_scan: {len(found)} hit(s) in the files published at {sha[:12]}"
          f" ({counts.get('excused', 0)} excused: already public in cmux)", file=sys.stderr)
    return 1 if found else 0


if __name__ == "__main__":
    sys.exit(main())
