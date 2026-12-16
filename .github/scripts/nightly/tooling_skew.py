#!/usr/bin/env python3
"""nightly tooling-skew: every scripts/ci path and subcommand nightly.yml runs exists in the tree it runs.

The nightly's jobs run the scripts/ci checked in at the workflow commit (.publish-tooling at github.sha, cmux#79728),
while pull-request CI lays ci-stable's scripts/ci over the checkout, so a workflow line can call a script or a
subcommand its own commit does not have and still pass review. 2026-12-12 14:45-21:29Z: eight NEXT nightlies built
for ~50 min and then died in nightly-next-one on `macos_matrix_gate.py artifact-consumer-skipped` ("invalid choice"):
nightly.yml called it, the checked-in macos_matrix_gate.py at that commit did not have it (fixed by cmux#83209).

runner-preflight runs this in the run's first minute against the workflow commit read from the host's git mirror (no
network), and the cmux-infra guard test runs it on every pull request against the checked-in tree (git HEAD, not the
laid ci-stable copy). A call the tree may lack on purpose sits behind `-f PATH` (or -e/-x/-d) naming the same path.

  tooling_skew.py [--root DIR] [--git-dir DIR --rev SHA] [--workflow .github/workflows/nightly.yml]

Prints one `::error title=nightly tooling-skew::<missing thing>` line per gap and exits 1; exits 0 when none.
Leo, 2026-12-15: "maybe preempt some other fialure modes too ... accelerate our checks to fail fast and loud".
"""
from __future__ import annotations

import argparse
import re
import subprocess
import sys
from pathlib import Path

WORKFLOW = ".github/workflows/nightly.yml"
# scripts/ci/X under any checkout prefix (.publish-tooling/, $GITHUB_WORKSPACE/, ./) or $PUBLISH_TOOLING/ci/X.
REF = re.compile(r"(?<![\w-])(?:scripts|PUBLISH_TOOLING\}?)/ci/([\w.+-][\w./+-]*)")
# What follows a script path on the same command: an optional closing quote, then its first argument.
SUBCOMMAND = re.compile(r"[\"']?[ \t]+([a-z][a-z0-9]*(?:-[a-z0-9]+)*)(?=[\s;|&)]|$)")
EXECUTABLE = (".py", ".sh", ".bash", ".cjs", ".mjs", ".js")


class Tree:
    """A cmux tree: a directory, or a commit of a git repository (the runner's mirror, or HEAD of a checkout)."""

    def __init__(self, root: Path | None = None, git_dir: str | None = None, rev: str | None = None):
        self.root, self.git_dir, self.rev = root, git_dir, rev
        self._names: set[str] | None = None
        self._texts: dict[str, str] = {}

    def _git(self, *args: str) -> str:
        cmd = ["git", *(["--git-dir", self.git_dir] if self.git_dir else ["-C", str(self.root)]), *args]
        return subprocess.run(cmd, check=True, capture_output=True, text=True, errors="replace").stdout

    def names(self) -> set[str]:
        if self._names is None:
            if self.rev:
                self._names = set(self._git("ls-tree", "-r", "--name-only", self.rev, "--", "scripts/ci").splitlines())
            else:
                base = self.root / "scripts/ci"
                self._names = {p.relative_to(self.root).as_posix() for p in base.rglob("*") if p.is_file()}
        return self._names

    def exists(self, path: str) -> bool:
        names = self.names()
        return path in names or any(n.startswith(path.rstrip("/") + "/") for n in names)

    def read(self, path: str) -> str:
        if path not in self._texts:
            if self.rev:
                self._texts[path] = self._git("show", f"{self.rev}:{path}")
            else:
                self._texts[path] = (self.root / path).read_text(errors="replace")
        return self._texts[path]


def has_subcommand(script_text: str, script: str, word: str) -> bool | None:
    """Whether the script takes WORD as its first argument; None when it takes no subcommands we can read."""
    if script.endswith(".py"):
        if "add_subparsers" not in script_text:
            return None
        return re.search(r"[\"']" + re.escape(word) + r"[\"']", script_text) is not None
    if script.endswith((".sh", ".bash")):
        if not re.search(r"case\s+\"?\$\{?1", script_text):
            return None
        return re.search(r"(?:^|[\s|(])" + re.escape(word) + r"\s*[|)]", script_text, re.M) is not None
    return None


def gaps(workflow_text: str, tree: Tree, workflow: str = WORKFLOW) -> list[str]:
    # Comments, and sparse-checkout patterns (`/scripts/ci/x.py`: a pattern that matches nothing is no error).
    code = [(n, line) for n, line in enumerate(workflow_text.splitlines(), 1)
            if not line.lstrip().startswith(("#", "/", "!/"))]
    text = "\n".join(line for _, line in code)
    out: list[str] = []
    seen: set[str] = set()
    for lineno, line in code:
        for m in REF.finditer(line):
            token_start = line.rfind(" ", 0, m.start()) + 1
            if "://" in line[token_start:m.start()]:
                continue  # a URL (a ci-infra/stable raw read), not this tree
            rest = m.group(1).rstrip(".")
            path = "scripts/ci/" + rest
            guarded = re.search(r"-[defx]\s+[\"']?[^\s\"']*" + re.escape(rest.rstrip("/")) + r"\b", text)
            if guarded:
                continue
            if not tree.exists(path):
                key = f"{workflow}:{lineno} runs {path}, which the tree it runs in does not have"
                if path not in seen:
                    seen.add(path)
                    out.append(key)
                continue
            if not path.endswith(EXECUTABLE):
                continue
            sub = SUBCOMMAND.match(line, m.end())
            if not sub:
                continue
            word = sub.group(1)
            try:
                verdict = has_subcommand(tree.read(path), path, word)
            except (OSError, subprocess.CalledProcessError):
                verdict = None
            if verdict is False and (path, word) not in seen:
                seen.add((path, word))  # type: ignore[arg-type]
                out.append(f"{workflow}:{lineno} runs {path} {word}, a subcommand that {path} does not have")
    return out


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--root", type=Path, default=Path.cwd())
    ap.add_argument("--git-dir")
    ap.add_argument("--rev")
    ap.add_argument("--workflow", default=WORKFLOW)
    args = ap.parse_args(argv)
    tree = Tree(root=args.root, git_dir=args.git_dir, rev=args.rev)
    found = gaps(tree.read(args.workflow), tree, args.workflow)
    for gap in found:
        print(f"::error title=nightly tooling-skew::{gap}")
    where = args.rev[:12] if args.rev else str(args.root)
    print(f"nightly tooling-skew: {len(found)} gap(s) between {args.workflow} and scripts/ci at {where}")
    return 1 if found else 0


if __name__ == "__main__":
    sys.exit(main())
