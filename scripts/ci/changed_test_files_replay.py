#!/usr/bin/env python3
"""Replay recent merges: how many changed test files did the pull request's CI drop, before and after
changed_test_files.py (2026-12-06).

For each of the last N first-parent commits on a ref (one squashed pull request each), the changed test files the
commit still has are judged against that commit's own tree:

  before, full tier: no CI file at that commit names the test file, by its path, its name, or a glob or
                     `unittest discover` pattern that matches it, and no suite CONFIG maps it to runs it;
  before, cheap tier: additionally, every file only a tiered workflow (CONFIG["tiered"]) names: before the land ask,
                     those workflows run no suite, so the head's green check covered none of it;
  after:             changed_test_files.route over this checkout's script: run, suite, routed or allowed; an unmapped
                     file fails the selection loudly (counted as "loud", never as dropped).

  python3 changed_test_files_replay.py [--ref origin/main] [-n 300] [--json]
"""
from __future__ import annotations

import argparse
from concurrent.futures import ThreadPoolExecutor
import fnmatch
import importlib.util
import json
import os
import re
import subprocess
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
if str(HERE) not in sys.path:
    sys.path.insert(0, str(HERE))
import changed_test_files as ctf  # noqa: E402
ROOT = ctf.ROOT
CI_DIRS = (".github/",)
CI_SUFFIXES = (".yml", ".yaml", ".py", ".sh", ".json", ".toml", ".txt", "")


class Blobs:
    """git cat-file --batch, cached by blob id: most commits share most CI files."""

    def __init__(self, root: Path):
        self.p = subprocess.Popen(["git", "cat-file", "--batch"], cwd=root, stdin=subprocess.PIPE,
                                  stdout=subprocess.PIPE, start_new_session=True)
        self.cache: dict[str, str] = {}

    def __enter__(self) -> Blobs:
        return self

    def __exit__(self, *_exc) -> None:
        self.close()

    def close(self) -> None:
        if self.p.stdin is not None and not self.p.stdin.closed:
            self.p.stdin.close()
        if self.p.stdout is not None and not self.p.stdout.closed:
            self.p.stdout.close()
        if self.p.poll() is None:
            try:
                self.p.wait(timeout=5)
            except subprocess.TimeoutExpired:
                self.p.kill()
                self.p.wait()

    def text(self, oid: str) -> str | None:
        if oid not in self.cache:
            self.p.stdin.write(oid.encode() + b"\n")
            self.p.stdin.flush()
            header = self.p.stdout.readline().split()
            if len(header) < 3 or header[1] != b"blob":
                return None
            self.cache[oid] = self.p.stdout.read(int(header[2]) + 1)[:-1].decode(errors="replace")
        return self.cache[oid]


def git(root: Path, *args: str) -> str:
    return subprocess.run(["git", *args], cwd=root, capture_output=True, text=True, check=True).stdout


def tree(root: Path, commit: str) -> dict[str, tuple[str, str]]:
    out = {}
    for line in git(root, "ls-tree", "-r", "--full-tree", commit).split("\n"):
        if "\t" in line:
            meta, path = line.split("\t", 1)
            mode, _kind, oid = meta.split()
            out[path] = (mode, oid)
    return out


DISCOVER = re.compile(r"discover\b(?:[^\n]*?-s\s+([\w./${}-]+))?[^\n]*?-p\s+['\"]?([^'\"\s]+)")
GLOB = re.compile(r"[\w./${}-]*\*[\w.*?/-]*")


def named(path: str, text: str) -> bool:
    """A CI text names a test file: its path, its file name as a word, or a pattern that matches it."""
    name = os.path.basename(path)
    if re.search(rf"(?<![\w.-]){re.escape(name)}(?![\w.-])", text):  # the path too: it ends with the name
        return True
    for d, pat in DISCOVER.findall(text):
        d = d.strip("./") if d not in (".", "./") else ""
        if (not d or path.startswith(d.rstrip("/") + "/") or f"/{d.rstrip('/')}/" in f"/{path}") \
                and fnmatch.fnmatch(name, pat):
            return True
    for g in GLOB.findall(text):
        g = g.removeprefix("./")
        if "/" in g and (fnmatch.fnmatch(path, g) or fnmatch.fnmatch(path, "*/" + g)):
            return True
    return False


USES = re.compile(r"uses:\s*['\"]?\./(\.github/workflows/[\w.-]+\.ya?ml)")


def pr_workflow_texts(read, files) -> list[tuple[str, dict]]:
    """[(text, filters)] for each pull-request workflow at a commit, its text joined with the reusable workflows it
    calls (`uses: ./.github/workflows/X.yml`, one level and their callees)."""
    out = []
    for f in files:
        if not (f.startswith(".github/workflows/") and f.endswith((".yml", ".yaml"))):
            continue
        text = read(f)
        filters = ctf.pr_filters(text) if text else {}
        if not filters:
            continue
        seen, todo, parts = {f}, USES.findall(text), [text]
        while todo:
            callee = todo.pop()
            if callee in seen:
                continue
            seen.add(callee)
            t = read(callee)
            if t:
                parts.append(t)
                todo.extend(USES.findall(t))
        out.append(("\n".join(parts), filters))
    return out


def replay(root: Path, ref: str, n: int, subject: str | None = None) -> dict:
    commits = [line for line in git(root, "log", "--first-parent", f"-{n}", "--format=%H%x09%s", ref).strip().split("\n")
               if line]
    matched_commits: list[tuple[str, str]] = []
    for line in commits:
        sha, _, subject_line = line.partition("\t")
        if subject and not re.search(subject, subject_line):
            continue
        matched_commits.append((sha, subject_line))
    matched = len(matched_commits)

    def _diff_commit(item: tuple[str, str]) -> list[str]:
        sha, _ = item
        return [p for p in git(root, "diff", "--name-only", "--no-renames", f"{sha}^", sha).split("\n") if p]

    if len(matched_commits) > 1:
        with ThreadPoolExecutor(max_workers=min(8, len(matched_commits))) as pool:
            changed_lists = list(pool.map(_diff_commit, matched_commits))
    else:
        changed_lists = [_diff_commit(item) for item in matched_commits]

    tiered = set(ctf.CONFIG.get("tiered", []))
    allow_now = ctf.allowed(ctf.disk(root)(ctf.CONFIG["allow"]) or "")
    flows_memo: dict = {}
    rows = []
    with Blobs(root) as blobs:
        for (sha, subject_line), changed in zip(matched_commits, changed_lists):
            candidate_tests = [p for p in dict.fromkeys(changed) if ctf.kind_of(p)]
            if not candidate_tests:
                continue
            pr = re.search(r"\(#(\d+)\)\s*$", subject_line)
            files = tree(root, sha)
            tests = [p for p in candidate_tests if p in files]
            if not tests:
                continue

            def read(path, files=files):
                mode, oid = files.get(path, ("", ""))
                return None if not oid or mode == "120000" else blobs.text(oid)

            ci = [f for f in files if f.startswith(CI_DIRS) or f.startswith(tuple(ctf.CONFIG.get("ci_dirs", [])))]
            untiered = "\n".join(t for f in ci if f not in tiered and (t := read(f)) is not None)
            tiered_text = "\n".join(t for f in ci if f in tiered and (t := read(f)) is not None)
            # Allowed then, or allowed now (a reason this change records, such as a vendored copy another repository's CI
            # runs): never counted as dropped.
            allow = {**allow_now, **ctf.allowed(read(ctf.CONFIG["allow"]) or "")}
            full, cheap = [], []
            # Before this change: a test file a pull-request workflow at that commit starts for and runs with its kind's
            # runner (CONFIG["runners"]) counts as run; no file runs just for being changed.
            before_cfg = {**ctf.CONFIG, "runnable": [], "route_hook": None}
            before = ctf.route([p for p in tests if ctf.kind_of(p) in ctf.CONFIG.get("runners", {})], root,
                               exists=lambda p: True, read=read, files=list(files), config=before_cfg) \
                if ctf.CONFIG.get("runners") else {"routed": {}}
            pr_flows = None
            if ctf.CONFIG.get("replay_before") == "pr-workflows":
                key = "|".join(files[f][1] for f in sorted(files) if f.startswith(".github/workflows/"))
                if key not in flows_memo:
                    flows_memo.clear()  # one tree's flows at a time: consecutive commits usually share them
                    flows_memo[key] = pr_workflow_texts(read, files)
                pr_flows = flows_memo[key]
            for p in tests:
                if ctf.allow_reason(allow, p) is not None:
                    continue
                by_suite = any(k == ctf.kind_of(p) and re.search(rx, p) for k, rx, _ in ctf.CONFIG["suites"])
                ran = ctf.CONFIG["replay_before_hook"](p, read) if ctf.CONFIG.get("replay_before_hook") else None
                if ran is not None:  # the repository knows (a registry at that commit says where it ran, or that nothing did)
                    if not ran:
                        full.append(p)
                        cheap.append(p)
                    continue
                if pr_flows is not None:
                    # Only what a pull request's own workflows run: one that starts for this path (its reusable callees
                    # included) names the file, or runs its kind's runner.
                    runner = {**ctf.CONFIG.get("runners", {}), **ctf.CONFIG.get("replay_runners", {})}.get(ctf.kind_of(p))
                    in_untiered = any(
                        any(f is None or ctf.admits(f[1], p, ignore=f[0] == "paths-ignore") for f in filters.values())
                        and (named(p, text) or (runner and re.search(runner, text)))
                        for text, filters in pr_flows)
                    if not in_untiered:
                        full.append(p)
                        cheap.append(p)
                    continue
                in_untiered = named(p, untiered) or p in before["routed"]
                if not (in_untiered or by_suite or named(p, tiered_text)):
                    full.append(p)
                if not in_untiered:
                    cheap.append(p)
            after = ctf.route(tests, root, exists=lambda p: True)
            handled = set(after["run"]) | set(after["routed"]) | set(after["allowed"]) | set(after["unmapped"])
            handled |= {p for ps in after["suites"].values() for p in ps}
            rows.append({"sha": sha[:12], "pr": int(pr.group(1)) if pr else None, "tests": tests,
                         "dropped_before_full": sorted(full), "dropped_before_cheap": sorted(cheap),
                         "dropped_after": sorted(set(tests) - handled), "loud_after": after["unmapped"]})
    total = lambda k: sum(len(r[k]) for r in rows)  # noqa: E731
    return {
        "ref": ref, "commits": matched, "commits_changing_tests": len(rows),
        "changed_test_files": total("tests"), "dropped_before_full": total("dropped_before_full"),
        "dropped_before_cheap": total("dropped_before_cheap"), "dropped_after": total("dropped_after"),
        "loud_after": total("loud_after"),
        "rows": [r for r in rows if r["dropped_before_full"] or r["dropped_after"] or r["loud_after"]],
    }


def main(argv: list[str]) -> int:
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("--ref", default="origin/main")
    ap.add_argument("-n", type=int, default=300)
    ap.add_argument("--root", default=str(ROOT))
    ap.add_argument("--json", action="store_true")
    ap.add_argument("--subject", help="only the commits whose subject matches this regex (a repository's own PRs)")
    a = ap.parse_args(argv)
    r = replay(Path(a.root), a.ref, a.n, a.subject)
    if a.json:
        print(json.dumps(r, indent=2))
    else:
        for row in r["rows"]:
            full = row["dropped_before_full"]
            shown = full if len(full) <= 5 else full[:5] + [f"... {len(full) - 5} more"]
            print(f"#{row['pr']} {row['sha']}: dropped (full tier) {len(full)} {shown}, after "
                  f"{row['dropped_after']}" + (f", loud after {row['loud_after']}" if row["loud_after"] else ""))
        print(f"{r['commits']} commits on {r['ref']}, {r['commits_changing_tests']} change test files "
              f"({r['changed_test_files']} files): dropped before {r['dropped_before_full']} on the full tier, "
              f"{r['dropped_before_cheap']} on the cheap tier; after {r['dropped_after']}, loud after {r['loud_after']}")
    return 1 if r["dropped_after"] else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
