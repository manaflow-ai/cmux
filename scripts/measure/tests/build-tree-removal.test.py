#!/usr/bin/env python3
"""A measure script removes a folder that holds a cmux build through measure_remove_scratch, never a bare `rm -rf`.

A build of a cmux checkout (scripts/reload.sh, build-acpmux.sh, measure_app_at_commit) leaves Go's module cache at
.build/go-path in that checkout, and Go writes it read-only (0555 directories). A bare `rm -rf` cannot unlink in a
read-only directory, so it fails there for any user but root and leaves the tree: launch-tti.sh's EXIT trap left its
app-at-commit workspace in the build user's T on cmux22, the host kept claiming steps that seemed to fit, and its disk
filled (ENOSPC, 2026-11-29; cmuxterm-hq docs/handbook/read-only-cache-blocks-its-removal.md).
measure_remove_scratch (scripts/measure/remove-scratch.sh) removes, and when that fails gives the tree its owner's bits
back and removes again.

The rule, checked on every script under scripts/measure that builds a cmux checkout in a folder it made:
  1. Static: the build tree of each `measure_app_at_commit SHA TAG TREE` and each `git worktree add ... TREE REF`, and
     the folder that tree sits in (its first `$var`, one assignment deep: src="$scratch/src" names scratch), is never
     the argument of a bare `rm -rf`. `git worktree remove --force` fails on the same cache, so `... || rm -rf` after it
     is no cleanup either.
  2. Runtime: each one-line `trap '...' EXIT` that removes such a folder is run in bash, with the folder holding a
     read-only Go module cache and remove-scratch.sh sourced, as an ordinary user: the folder must be gone.
The checker also runs on fixtures that break each rule and on one that follows them.
Run: python3 -I scripts/measure/tests/build-tree-removal.test.py
"""
import os
import re
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
MEASURE = ROOT / "scripts" / "measure"
LIB = MEASURE / "remove-scratch.sh"

BUILDS = re.compile(r"measure_app_at_commit|scripts/reload\.sh|build-acpmux\.sh|tailnet-go\.sh|cmux-tui-rust-check\.sh")
VAR = r'\$\{?([A-Za-z_][A-Za-z0-9_]*)\}?'
AT_COMMIT_TREE = re.compile(r'measure_app_at_commit\s+(?:"[^"]*"|\S+)\s+(?:"[^"]*"|\S+)\s+"?' + VAR)
WORKTREE_ADD = re.compile(r'worktree\s+add\b[^"$\n]*(?:-[bB]\s+\S+\s+)?"?' + VAR)
ASSIGN = re.compile(r'(?:^|[\s;(])(?:local\s+)?([A-Za-z_][A-Za-z0-9_]*)="?' + VAR)
ALIAS = re.compile(r'(?:^|[\s;(])(?:local\s+)?([A-Za-z_][A-Za-z0-9_]*)="?' + VAR + r'"?(?=[\s;)]|$)')
BARE_RM = re.compile(r'\brm\s+-(?:rf|fr|Rf)\b(?:\s+--)?((?:\s+"?\$\{?[A-Za-z_][A-Za-z0-9_]*\}?[^\s;|&\'")]*"?)+)')
TRAP_EXIT = re.compile(r"^\s*trap\s+'([^']*)'\s+(?:[A-Z]+\s+)*EXIT\b")


def code(text):
    """TEXT's lines with their numbers, comments and heredoc bodies left out (a heredoc runs elsewhere)."""
    lines, end = [], None
    for number, line in enumerate(text.splitlines(), 1):
        if end is not None:
            if line.strip() == end:
                end = None
            continue
        here = re.search(r"<<-?\s*['\"]?([A-Za-z_]+)['\"]?", line)
        if here and "<<<" not in line:
            end = here.group(1)
        if not line.lstrip().startswith("#"):
            lines.append((number, line))
    return lines


def build_roots(lines):
    """The variables naming a build tree or the folder it sits in."""
    assigned = {}
    for _, line in lines:
        for name, first in ASSIGN.findall(line):
            assigned.setdefault(name, set()).add(first)
    roots = set()
    for _, line in lines:
        for pattern in (AT_COMMIT_TREE, WORKTREE_ADD):
            for name in pattern.findall(line):
                roots.add(name)
                roots.update(assigned.get(name, set()) - {name})
    # A name set to exactly one of them (TSW_TMP="$tmp", for a trap string) is that folder too.
    for _, line in lines:
        for name, same in ALIAS.findall(line):
            if same in roots:
                roots.add(name)
    roots.discard("root")  # the step's own checkout: a worktree path of "$root/..." is never removed whole
    roots.discard("ROOT")
    return roots


def violations(name, text):
    lines = code(text)
    if not any(BUILDS.search(line) for _, line in lines):
        return []
    roots = build_roots(lines)
    found = []
    for number, line in lines:
        for args in BARE_RM.findall(line):
            removed = set(re.findall(VAR, args))
            hit = sorted(removed & roots)
            if hit:
                found.append(f"{name}:{number}: bare rm -rf of ${hit[0]}, which holds a build (use measure_remove_scratch)")
    return found


def read_only_go_cache(folder):
    cache = Path(folder) / "at" / ".build" / "go-path" / "pkg" / "mod" / "golang.org" / "toolchain@v0.0.1" / "src"
    cache.mkdir(parents=True)
    (cache / "reader.go").write_text("package src\n")
    for path in [cache, *cache.parents]:
        if path == Path(folder):
            break
        if "go-path" in path.parts:
            path.chmod(0o555)


def make_writable(folder):
    for dirpath, dirnames, _ in os.walk(folder):
        for d in dirnames:
            os.chmod(os.path.join(dirpath, d), 0o755)


def runtime_failures(name, text):
    lines = code(text)
    if not any(BUILDS.search(line) for _, line in lines):
        return []
    roots = build_roots(lines)
    found = []
    for number, line in lines:
        trap = TRAP_EXIT.match(line)
        if not trap:
            continue
        body = trap.group(1)
        removed = set()
        for args in re.findall(r"(?:rm\s+-rf(?:\s+--)?|measure_remove_scratch)((?:\s+\"?\$\{?\w+\}?[^\s;|&\"]*\"?)+)", body):
            removed |= set(re.findall(VAR, args))
        names = sorted(removed & roots)
        if not names or not re.search(r"\brm\s+-rf\b|measure_remove_scratch", body):
            continue
        with tempfile.TemporaryDirectory() as sandbox:
            folder = os.path.join(sandbox, "scratch")
            os.mkdir(folder)
            read_only_go_cache(folder)
            # Every variable the trap names points at the folder, the build roots and the rest (an app path, a root).
            assigns = "".join(f'{v}={folder!r}\n' for v in sorted(set(re.findall(VAR, body))))
            script = f'. {str(LIB)!r}\n{assigns}{body}\n'
            subprocess.run(["bash", "-c", script], cwd=sandbox, capture_output=True, text=True, timeout=60)
            left = os.path.exists(folder)
            if left:
                make_writable(folder)
        if left:
            found.append(f"{name}:{number}: its EXIT trap left ${names[0]} with a read-only Go module cache in it")
    return found


BUILD = 'at_dir="$(mktemp -d)"\n'
FIXTURES = {
    # launch-tti.sh before 2026-11-29: the app-at-commit workspace removed with a bare rm -rf.
    "bare-trap": (BUILD + "trap 'rm -rf -- \"$at_dir\"' EXIT\nmeasure_app_at_commit \"$sha\" t \"$at_dir/at\"\n", 1, 1),
    # hung-renderer.sh's shape: worktree remove fails on the cache too, and the rm after it is bare.
    "worktree-or-rm": ('tree="$scratch/src"\ngit worktree add -q --detach "$tree" "$sha"\n./scripts/reload.sh --tag x\n'
                       'git worktree remove --force "$tree" || rm -rf "$tree"\nrm -rf "$scratch"\n', 2, 0),
    "ok": (BUILD + "trap 'measure_remove_scratch \"$at_dir\"' EXIT\nmeasure_app_at_commit \"$sha\" t \"$at_dir/at\"\n", 0, 0),
    # No build in the tree: a results folder may go with rm -rf.
    "ok-no-build": ('out="$(mktemp -d)"\ntrap \'rm -rf -- "$out"\' EXIT\npython3 bench.py "$out"\n', 0, 0),
    # A heredoc runs elsewhere (a guest, a remote host): its rm is not this script's.
    "ok-heredoc": (BUILD + "measure_app_at_commit \"$sha\" t \"$at_dir/at\"\ntrap 'measure_remove_scratch \"$at_dir\"' EXIT\n"
                   "ssh h bash <<'SH'\nrm -rf \"$at_dir\"\nSH\n", 0, 0),
}


def main():
    failed = []
    if os.geteuid() == 0:
        print("build-tree-removal: running as root, where a read-only folder is no obstacle: runtime checks skipped")
    for name, (text, want_static, want_runtime) in FIXTURES.items():
        got = len(violations(name, text))
        if got != want_static:
            failed.append(f"fixture {name}: wanted {want_static} static violation(s), got {got}")
        if os.geteuid() != 0:
            got = len(runtime_failures(name, text))
            if got != want_runtime:
                failed.append(f"fixture {name}: wanted {want_runtime} runtime failure(s), got {got}")
    checked = 0
    for path in sorted(p for p in MEASURE.rglob("*.sh") if "/tests/" not in p.as_posix()):
        text = path.read_text(errors="replace")
        lines = code(text)
        if not build_roots(lines) or not any(BUILDS.search(line) for _, line in lines):
            continue
        checked += 1
        rel = path.relative_to(ROOT).as_posix()
        failed.extend(violations(rel, text))
        if os.geteuid() != 0:
            failed.extend(runtime_failures(rel, text))
    if checked < 10:
        failed.append(f"only {checked} scripts build a cmux tree in a folder they made: the scan lost its way")
    if failed:
        print("\n".join(failed), file=sys.stderr)
        print(f"FAIL: {len(failed)} problem(s)", file=sys.stderr)
        return 1
    print(f"ok: {checked} scripts build a cmux tree in a folder they made, and each removes it through measure_remove_scratch")
    return 0


if __name__ == "__main__":
    sys.exit(main())
