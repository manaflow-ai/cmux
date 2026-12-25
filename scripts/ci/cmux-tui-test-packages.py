#!/usr/bin/env python3
"""Which cmux-tui packages can hold a test whose name contains FILTER, as cargo arguments: `-p a -p b --features
a/x`, or `--workspace` when no package's sources name it (a name a macro puts together).

  scripts/ci/cmux-tui-test-packages.py FILTER            (from cmux-tui/)
  scripts/ci/cmux-tui-test-packages.py --verify < LIST   (each line: PACKAGE<TAB>TEST; exit 1 names every miss)

cmux-tui-focused-test.sh built every test binary of the workspace to run one test: about 30 minutes and over 30 GB on a
Mac. libtest matches FILTER as a substring of a test's path, `module::submodule::function`, and each of those names
stands in the package's sources: after `fn` or `mod`, or as a file's or folder's name. So a package with no such name
for some part of FILTER has no such test, and cargo need not build it. What the chosen packages depend on is cargo's
own question; there is no list of that here.

Cargo gives a package more features in the whole workspace than alone (25 of 247 packages, 2026-12-25), and tests stand
behind some of them (acpmux's hub-carrier), so the chosen packages get theirs by name. Their dependencies can still have
fewer features than in the whole workspace (224 packages): the full run stays the one that counts.
"""
from __future__ import annotations

import json
import os
import re
import subprocess
import sys
from pathlib import Path

NAMED = re.compile(r"\b(?:fn|mod)\s+(?:r#)?([A-Za-z_][A-Za-z0-9_]*)")
# A test whose name reaches it through a macro: `fn $name`, paste!'s `fn [<a_ $b>]`, or an attribute that adds cases.
MACRO_NAMED = re.compile(r"\b(?:fn|mod)\s+(?:\$|\[<)|\b(?:rstest|test_case|seq!)")
WORD = re.compile(r"[A-Za-z_][A-Za-z0-9_]*")
# Sources outside the package's folder that it compiles: #[path = "../x.rs"] mod x; and include!("../x.rs").
ELSEWHERE = re.compile(r'(?:#\[path\s*=\s*|include!\(\s*)"([^"]+\.rs)"')


def package_files(package: dict, folders: set[Path]) -> set[Path]:
    """The .rs files of a package: under its folder and its targets' folders, less any other package's folder."""
    home = Path(package["manifest_path"]).parent
    # cargo keeps the `..` of a target that lives in another package's folder: `lib/../app/src/main.rs`
    sources = {Path(os.path.normpath(target["src_path"])) for target in package["targets"]}
    roots = {home} | {source.parent for source in sources if not source.is_relative_to(home)}
    files = {source for source in sources if source.is_file()}
    for root in roots:
        for folder, inner, names in os.walk(root):
            at = Path(folder)
            inner[:] = [name for name in inner if name not in ("target", "node_modules") and not name.startswith(".")
                        and (at / name) not in folders]
            files.update(at / name for name in names if name.endswith(".rs"))
    queue = list(files)
    while queue:
        source = queue.pop()
        for literal in ELSEWHERE.findall(source.read_text(encoding="utf-8", errors="replace")):
            other = Path(os.path.normpath(source.parent / literal))
            if other.is_file() and other not in files:
                files.add(other)
                queue.append(other)
    return files


class Names:
    """Every name a package's tests can carry."""

    def __init__(self, files: set[Path]):
        names: set[str] = set()
        for source in files:
            text = source.read_text(encoding="utf-8", errors="replace")
            names.update(NAMED.findall(text))
            names.update((source.stem, source.parent.name))
            if MACRO_NAMED.search(text):
                names.update(WORD.findall(text))
        self.names = names

    def may_hold(self, wanted: str) -> bool:
        """A part of `wanted` with `::` on both sides is a whole name; the first may be a name's end, the last its
        start, and a single part any piece of one."""
        parts = wanted.split("::")
        return all(any(name.endswith(part) if at == 0 and len(parts) > 1 else name.startswith(part) if at and at == len(parts) - 1
                       else part in name if len(parts) == 1 else name == part for name in self.names)
                   for at, part in enumerate(parts) if part)


def metadata(repo: Path, *args: str) -> dict:
    done = subprocess.run(["cargo", "metadata", "--format-version", "1", "--locked", *args], cwd=repo,
                          check=True, stdout=subprocess.PIPE, text=True)
    return json.loads(done.stdout)


def features(repo: Path, chosen: list[str]) -> list[str]:
    """`package/feature` for every feature the whole workspace gives a chosen package."""
    whole = metadata(repo)
    members = set(whole["workspace_members"])
    names = {package["id"]: package["name"] for package in whole["packages"] if package["id"] in members}
    return sorted(f"{names[node['id']]}/{feature}" for node in whole["resolve"]["nodes"]
                  if names.get(node["id"]) in chosen for feature in node["features"])


def packages(repo: Path) -> dict[str, Names]:
    found = metadata(repo, "--no-deps")["packages"]
    folders = {Path(package["manifest_path"]).parent for package in found}
    return {package["name"]: Names(package_files(package, folders)) for package in found}


def choose(known: dict[str, Names], wanted: str) -> list[str]:
    """The packages that can hold a test matching `wanted`; none for "every package"."""
    return sorted(name for name, names in known.items() if names.may_hold(wanted)) if wanted.strip(":") else []


def main(argv: list[str]) -> int:
    if len(argv) != 1:
        print(__doc__, file=sys.stderr)
        return 2
    known = packages(Path.cwd())
    if argv[0] == "--verify":
        rows = [line.rstrip("\n").split("\t") for line in sys.stdin if "\t" in line]
        missed = [(package, test) for package, test in rows if package not in choose(known, test)]
        for package, test in missed:
            print(f"missed: {package} {test}")
        print(f"{len(rows)} tests, {len(missed)} missed")
        return 1 if missed or not rows else 0
    chosen = choose(known, argv[0])
    named = features(Path.cwd(), chosen) if chosen else []
    print(" ".join([*(f"-p {name}" for name in chosen), *(["--features", ",".join(named)] if named else [])])
          or "--workspace")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
