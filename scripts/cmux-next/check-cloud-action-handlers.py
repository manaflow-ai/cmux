#!/usr/bin/env python3
"""Every Cloud action the catalog offers has a handler in the app.

cmux#76577 (2026-12-08) took out the handlers of Cloud's first version and left their actions in the catalog. The app
binds what is left over as "unavailable" (CloudHandlers.bind), so nothing crashed, the coverage test saw a binding for
each, and `cmux vm ls` answered "This build has no handler for the Cloud action" until 2026-12-25.

This reads source text only: the catalog's `cloud` actions, and every `bind…("ID"` in the app's Swift sources
(`bindUnavailable` is no handler). An action without one is a failure unless plans/cmux-next/cloud-actions-without-handler.txt
lists it. That list only gets shorter: an action that has a handler again leaves it, and none is added (compared with
the first parent of HEAD, which is the base on a pull request's merge).

  check-cloud-action-handlers.py [--repo PATH]    exit 1 and one line per problem
"""
from __future__ import annotations

import argparse
import json
import re
import subprocess
import sys
from pathlib import Path

CATALOG = "plans/cmux-next/action-catalog.json"
LIST = "plans/cmux-next/cloud-actions-without-handler.txt"
SOURCES = "Packages/macOS/CmuxNext/Sources"
BIND = re.compile(r'\bbind(?!Unavailable)[A-Za-z]*\(\s*"([^"\\]+)"')
COMMENT = re.compile(r"^\s*//.*$", re.MULTILINE)


def cloud_actions(catalog: str) -> list[str]:
    return [a["id"] for a in json.loads(catalog)["actions"] if a.get("category") == "cloud"]


def bound_ids(source: str) -> set[str]:
    return set(BIND.findall(COMMENT.sub("", source)))


def listed(text: str) -> list[str]:
    return [line.strip() for line in text.splitlines() if line.strip() and not line.startswith("#")]


def problems(actions: list[str], bound: set[str], allowed: list[str], before: list[str] | None) -> list[str]:
    """`before`: the list on the base; None when there is none to compare with."""
    out = [f"{i}: the catalog offers it and the app has no handler; bind it in the same change (CloudHandlers.swift)"
           for i in actions if i not in bound and i not in allowed]
    out += [f"{i}: has a handler now; take it off {LIST}" for i in allowed if i in bound]
    out += [f"{i}: is no Cloud action of the catalog; take it off {LIST}" for i in allowed if i not in actions]
    if before is not None:
        out += [f"{i}: new in {LIST}, which only gets shorter; bind a handler instead" for i in allowed if i not in before]
    return out


def git(repo: Path, *args: str) -> str | None:
    done = subprocess.run(["git", "-C", str(repo), *args], capture_output=True, text=True)
    return done.stdout if done.returncode == 0 else None


def read(repo: Path, path: str) -> str:
    """The file, or HEAD's copy where a sparse checkout leaves it out."""
    file = repo / path
    text = file.read_text(encoding="utf-8") if file.is_file() else git(repo, "show", f"HEAD:{path}")
    if text is None:
        raise SystemExit(f"cloud action handlers: {path} is not in this tree")
    return text


def binds(repo: Path) -> str:
    """Each line with a bind and the two after it, from the files here, or HEAD's where a sparse checkout has none."""
    for where in ([], ["HEAD"]):
        lines = git(repo, "grep", "-hE", "-A2", "-e", r"bind[A-Za-z]*\(", *where, "--", f"{SOURCES}/*.swift")
        if lines:
            return lines
    raise SystemExit(f"cloud action handlers: no Swift source with a handler under {SOURCES}")


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--repo", default=".")
    repo = Path(parser.parse_args(argv).repo).resolve()
    actions = cloud_actions(read(repo, CATALOG))
    allowed = listed(read(repo, LIST))
    before = git(repo, "show", f"HEAD^1:{LIST}")
    found = problems(actions, bound_ids(binds(repo)), allowed,
                     None if before is None else listed(before))
    for line in found:
        print(f"cloud action handlers: {line}")
    if not found:
        print(f"cloud action handlers: {len(actions)} Cloud actions, {len(allowed)} known without a handler")
    return 1 if found else 0


if __name__ == "__main__":
    sys.exit(main())
