#!/usr/bin/env python3
"""Run the web lints on what a push (or a working tree) changes.

The pre-push hook (scripts/git-hooks/pre-push) runs a trusted copy of this file;
`scripts/web-lint.sh` runs it by hand, and the `web lint` job of
cmux-next-web-lint.yml runs it on every feat-cmux-next push. One file, so the hook,
the manual command and CI cannot drift.

What runs, per area touched by the change:

* webviews/ and cmux-tui/frontends/web/: the package's own `check` script from
  its package.json (the exact step CI runs: Oxfmt, Oxlint with the type check,
  and webviews' source checks such as check:browser-lanes). The `&&` pieces of
  that script run side by side, one per core this process may use (at most 8) and the type-aware ones one per
  two cores, so on a big machine the hook costs the slowest piece, not the sum, and on a small one it waits.
* A check runs when any input it reads changes. A source-check piece (`python3 ../scripts/cmux-next/X.py`)
  that reads files outside its package's triggers declares them next to its own path constants, as a
  module-level `INPUTS` tuple (read with `ast`, never run; see declared_inputs()). A change that touches one
  of them, and none of the package's triggers, runs only those pieces: a Swift-only push runs webviews'
  check:text-focus on the CmuxNext sources it reads (385cb09a747 went red on feat-cmux-next that way), not
  the whole webviews check, and installs nothing. A check that cannot fail (one that only warns, such as
  check:system-blue and check:attachment-caps) declares no INPUTS: running it alone could only cost time.
* A package whose check code the push changes is not linted with that check (the trust boundary, below). When
  every reason is a change under scripts/cmux-next/, the hook holds a reviewed copy of that folder
  (--trusted-scripts-dir, refreshed from feat-cmux-next), so it still runs the declared source checks the
  change's files feed, from that copy, on the pushed tree (trusted_pieces(), trusted_check_argv()):
  c0230efd501 changed scripts/cmux-next/media/states/*.json and a CmuxNext Swift file, and its push now
  runs check:text-focus. A piece whose own script the push changes is never run there: the copy would judge
  the push by the rules it replaces.
* cmux-tui/frontends/web/ imports `cmux` from cmux-tui/bindings/typescript, whose exports
  point at a tsc-built dist/. That package is installed and built first, as CI does (npm ci,
  npm run build; bun when npm is missing), and only when its inputs changed since the last
  build. Without it the check printed a TS2307 "cannot find module" for every import.
* web/: ESLint, errors only, on the changed files, with a cache. web/ as a whole
  is not lint-clean, so only the files a change touches are held to it.

The trust boundary (docs/contributor-verification.md): the hook runs only check code the push did not change; a
push that changes it is not linted here, and CI's sandboxed `web lint` job is the check for it. "Changed" is
measured from where the pushed commit meets a reviewed branch (feat-cmux-next, else the remote's HEAD) of a reviewed
remote (manaflow-ai/cmux, or one cmux.reviewedRemote names), never from the branch's last pushed head nor from the
pushed remote's own branches, so an earlier push of the same branch that changed check code keeps every
later push of it out too (trust_base()). It counts deletes and type changes, and a change to a parent folder of
check code (a folder turned into a symlink). Check code may hold no symlink in the pushed commit, at its paths or
any parent folder (executed_symlinks()). A file directly in a folder above a package, or in a node_modules there,
is check code too: tools search upward for their config (above_package()); and so is a node_modules anywhere, whose
programs and modules tools run (in_node_modules()), and a build or lint tool's config module found by name anywhere in
a package, which the tool may run though nothing imports it (tool_config_in()), and a lint tool's config found by name
anywhere in a package, src/ included, which the tool may load code from (lint_config_in()), whatever the tools' own
lookup rules are. Before anything runs, every executed folder and every script a check names must resolve, symlinks
followed, to that same path in the tree being linted (escaping_paths()).

Which files: a push's own range (scripts/cmux-next/push_range.py, the definition the
cmux-next gate, guardrails and arch ratchet share), so a branch rebased onto
origin/feat-cmux-next and force pushed lints its own commits' files, never the
web files of the upstream commits the rebase brought in; a merge of
origin/feat-cmux-next lints the files it changes over both the merged upstream
and the branch's last pushed head. The hook reads the installed copy
(--trusted-scripts-dir); a push whose own commits nothing bounds is refused
with what to fetch.

A push, or --head SHA, is linted as that commit: when the checkout is not exactly
that commit (another branch is checked out, or it has uncommitted or untracked
files), the checks run in a temporary worktree of it, reusing the checkout's
node_modules where the commit's bun.lock is the same. Linting the working tree
let a commit with an error through when its fix sat uncommitted (0b115ab).

--new-only (the fast gates, on a pull request merged with its base): a package
check that fails runs again on BASE, and only findings BASE does not have fail,
per error (scripts/ci/fast_gate_webviews_checks.py compares them); the rest
are the base's red and print as warnings. A red base hid #23763's TS2339.

Usage:
    scripts/web-lint.sh                 # lint what HEAD's own commits and the working tree change
    scripts/web-lint.sh --fix           # autofix (Oxfmt, Oxlint --fix, ESLint --fix), then re-check
    scripts/web-lint.sh --base REF --head SHA   # a commit range (CI)
    git push                            # the hook runs it on the pushed range

Skip once, with a reason that names the evidence (logged in the push output):
    CMUX_WEB_LINT_SKIP_REASON="webviews check:text-focus is red on base 1a2b3c4" git push

Hosts that lint remotely: CMUX_WEB_LINT_REMOTE=1 leaves the hook's web lint to CI, which runs this same file
remotely (the pull request's `web lint (fast)` job, feat-cmux-next's web lint); the hook runs nothing, not even a
lint tree. The lint never refuses a push, so on a loaded laptop it was minutes of CPU for a note: 2026-12-02 agents' pushes
ran it about 5 minutes each at load 100+, and agents skipped it with CMUX_WEB_LINT_SKIP_REASON or --no-verify.
A host whose agents build remotely sets it in their shells. CMUX_WEB_LINT_STRICT=1 still lints here.

Hosts that run no heavy checks: a shared agent host or a laptop sets CMUX_LOCAL_HEAVY_CHECKS=0.
There the hook installs nothing, builds nothing, compares nothing against a base, and runs only
an allowlist: `vp fmt --check` exactly (LIGHT_COMMANDS), source-check scripts run as
`python3 [-I] PATH.py` or `bun PATH.ts` from a scripts/ folder the hook guards (light_script;
no -m, -c or bare interpreter), and ESLint on changed web/ files. It resolves `bun run NAME` to NAME's
pieces and runs only the allowlisted ones. Everything else is skipped with a named note: the
type-aware lint and type check (tsgolint, about 9 GB and 5 GB on webviews), every unknown command,
and a package with no node_modules. CI's `web lint` job and the PR's fast gates run them, or
`cmux-ci test` on a build box. Elsewhere, every command this script spawns (installs, builds,
checks) goes through spawn(), which outside CI runs it under `nice` with capped Go threads, Go
heap and Node heap, and the checks run at most one per core (run_checks).

In the hook (--pre-push) it installs and downloads nothing: an area with no node_modules in the tree it would lint is
left to CI, named (without_missing_modules()), and a commit whose full lint tree would first fetch files a partial
clone lacks is not linted there (missing_objects()). The hook runs it under a wall-clock limit
(CMUX_WEB_LINT_TIMEOUT_SECONDS, 60 s) and lets the push go on past the limit or on a finding, unless
CMUX_WEB_LINT_STRICT=1; by hand, a finding fails. On a loaded 2-core VM a full lint tree of a blobless clone plus a
`bun install` of web/ held pushes 19-54 minutes (cmuxterm-hq#16030).
"""
from __future__ import annotations

import argparse
import ast
import concurrent.futures
import contextlib
import errno
import fcntl
import fnmatch
import hashlib
import json
import os
import posixpath
import re
import unicodedata
import shlex
import shutil
import signal
import subprocess
import sys
import tempfile
import threading
import time
from collections.abc import Callable
from dataclasses import dataclass, field
from pathlib import Path

ESLINT_EXTENSIONS = (".ts", ".tsx", ".js", ".jsx", ".mjs", ".cjs", ".mts", ".cts")
FIX_COMMAND = "scripts/web-lint.sh --fix"
MIN_SKIP_REASON = 20
# "0" (or false/no/off/skip): this host runs no heavy check. Set by the host, e.g. from a fleet registry.
LOCAL_HEAVY_ENV = "CMUX_LOCAL_HEAVY_CHECKS"
# Leo, 2026-11-22, on a type check that went red in CI: "should've been caught and fixed faster". A host that runs no
# heavy check by policy (66 of 68 lane hosts, so every lane VM pushed with no type check and no Oxlint) may still run
# them when it says how much free memory that takes (GiB) and has it now: the type check and type-aware lint peak
# at about 5 and 9 GB, with GOMEMLIMIT and the Node heap capped below. One such push at a time per host
# (HEAVY_LOCK): a second push while one runs stays light rather than doubling the peak. Unset: light, as before.
LOCAL_HEAVY_FREE_ENV = "CMUX_LOCAL_HEAVY_WHEN_FREE_GB"
HEAVY_LOCK = "cmux-web-lint-heavy.lock"
_heavy_lock = None
# --timings: each setup step and check says on stderr when it starts and how long it took, as it happens, so a run
# stopped by its job's timeout names the step it stalled in (a `bun install` that never returns printed nothing).
PHASES = False
# The only check pieces such a host runs, by their leading words: the formatter's check (Oxfmt, no type
# information), the python3 source checks, and bun running a source-check script from the package's scripts/.
# Exactly these argument lists, and source-check scripts (light_script): `python3 [-I] SCRIPT.py ARGS` or
# `bun SCRIPT.ts ARGS`, where SCRIPT lies in a `scripts/` folder the hook already guards for this package (one of its
# `executed` paths: a push that changes it is never linted by the hook). No `-m`, `-c`, other flags or bare tool.
LIGHT_COMMANDS = (("vp", "fmt", "--check"),)
LIGHT_SCRIPT_TOOLS = {"python3": (".py", ("-I",)), "bun": (".ts", ())}
# `bun run NAME`: a piece that runs another script of the same package.json; resolved, never run as a whole.
SCRIPT_RUNNER = ("bun", "run")
# Characters that make a piece more than one plain command: such a piece is never light.
SHELL_SYNTAX = frozenset(";|&$`()<>*?[]{}~!#'\"\\\n\r\t")
MAX_SCRIPT_DEPTH = 8
# Outside CI every spawned command runs at lower priority with these caps, each only when the caller set none:
# Go threads (tsgolint's checkers run one per thread) and its soft heap goal, and Node's old-space heap.
HEAVY_NICE = 10
HEAVY_GOMEMLIMIT = "6GiB"
HEAVY_NODE_HEAP_MB = 4096
# One type-aware check's peak (the type-aware lint, above): heavy_slots() starts one per this much free memory.
HEAVY_PEAK_GIB = 9.0
# macOS's free figure counts inactive pages and does not see swap or compressor pressure: a Mac deep in swap still
# shows room. The free-memory gate also refuses at this much swap in use, or when the kernel's memory pressure level
# (what memory_pressure prints) is not normal.
HEAVY_SWAP_MAX_GIB = 2.0
# The type-aware tools: `vp lint` and `vp check` (tsgolint, #27177). Started together with the other vp checks on a
# 4 vCPU CI runner, the web lint took 185 to 698 s over four fast-gates dispatches and once outgrew the job's 15 min;
# with them sharing heavy_slots() it took 99.9 and 135.8 s (#39782). The runner was not short of memory or CPU then
# (14.6 GB free, load under 2): the tools sleep while they wait on each other, so fewer at once wait less.
WEIGHTY = re.compile(r"(?:^|&&|;|\|\|)\s*vp\s+(?:lint|check)\b")


@dataclass(frozen=True)
class LocalBuild:
    """A file: dependency whose exports point at build output, built before the packages that import it."""

    directory: str
    # The name the importing packages install it under (node_modules/<name>).
    name: str
    # Files and folders, relative to `directory`, whose content decides the build.
    inputs: tuple[str, ...]
    output: str = "dist"


@dataclass(frozen=True)
class ScriptPackage:
    """A package whose package.json `check` script is the lint CI runs."""

    directory: str
    # Paths whose change makes this package's whole check run. A piece that reads more declares the rest itself
    # (`INPUTS` in its script, declared_inputs()); a change to those runs that piece alone (input_pieces()).
    triggers: tuple[str, ...]
    # Paths that hold code the check executes (configs, scripts, the lockfile).
    # A push that changes one is not linted by the hook: the hook would run code
    # from the pushed branch, so CI's sandboxed run is the check for it.
    executed: tuple[str, ...]
    # Local packages built before this package installs and checks.
    builds: tuple[LocalBuild, ...] = ()


@dataclass(frozen=True)
class EslintPackage:
    """A package linted with ESLint on its changed files only."""

    directory: str
    executed: tuple[str, ...]


TUI_BINDINGS = LocalBuild(
    directory="cmux-tui/bindings/typescript",
    name="cmux",
    # bun.lock / bun.lockb: the bun fallback installs from one when it is there.
    # .npmrc and bunfig.toml: npm and bun read them when they install and build the package.
    inputs=("package.json", "package-lock.json", "bun.lock", "bun.lockb", ".npmrc", "bunfig.toml", "tsconfig.json",
            "src/", "test/", "e2e/"),
)
BUILD_STAMP = ".web-lint-build"
# In a dependent package: node_modules/<INSTALLED_STAMPS>/<build name> holds the digest of the build its
# node_modules copy came from, written only after that install succeeded. Not inside the copy: bun copies
# the build's own stamp along with dist/, even on an install that then fails.
INSTALLED_STAMPS = ".web-lint-builds"
SCRIPT_PACKAGES = (
    ScriptPackage(
        directory="webviews",
        triggers=("webviews/", "config/vite-plus/", "scripts/cmux-next/", "cmux-tui/crates/acpmux/spec/"),
        executed=("webviews/", "config/vite-plus/", "scripts/cmux-next/"),
    ),
    ScriptPackage(
        directory="cmux-tui/frontends/web",
        triggers=("cmux-tui/frontends/web/", "config/vite-plus/", f"{TUI_BINDINGS.directory}/"),
        # Every file input of the bindings build (manifest, lockfiles, tsconfig) picks code the build runs;
        # its source folders are only compiled.
        executed=("cmux-tui/frontends/web/", "config/vite-plus/",
                  *(f"{TUI_BINDINGS.directory}/{name}" for name in TUI_BINDINGS.inputs if not name.endswith("/"))),
        builds=(TUI_BINDINGS,),
    ),
)
ESLINT_PACKAGES = (
    EslintPackage(
        directory="web",
        # ESLint takes the first eslint.config.{js,mjs,cjs,ts,mts,cts} it finds, Babel (through the Next parser) its
        # own configs, and bun and npm the package's bunfig.toml and .npmrc: all code or settings the lint runs.
        executed=("web/package.json", "web/bun.lock", "web/bunfig.toml", "web/.npmrc",
                  *(f"web/eslint.config.{ext}" for ext in ("js", "mjs", "cjs", "ts", "mts", "cts")),
                  *(f"web/babel.config.{ext}" for ext in ("js", "mjs", "cjs", "json", "ts", "mts", "cts")),
                  *(f"web/.babelrc{ext}" for ext in ("", ".js", ".mjs", ".cjs", ".json"))),
    ),
)
# Source directories of a script package: their files are type-checked and linted, not executed by the check, so
# changing them is safe in the hook; except the ones check code imports, which are check code (executed_sources()).
SOURCE_DIRS = ("src/", "test/", "tests/")


@dataclass
class Result:
    label: str
    command: str
    returncode: int
    output: str
    seconds: float
    infra: bool = False  # killed twice (tool_crashed()): an infra error, not a finding


@dataclass
class Plan:
    script_packages: list[ScriptPackage] = field(default_factory=list)
    # Per package whose triggers the change missed: the source-check pieces whose declared INPUTS it touches,
    # run alone, with no install (input_pieces()).
    script_pieces: dict[str, list[str]] = field(default_factory=dict)
    eslint_files: dict[str, list[str]] = field(default_factory=dict)
    untrusted: list[tuple[str, list[str]]] = field(default_factory=list)
    # Per untrusted package: the declared source-check pieces run from the hook's reviewed copy of
    # scripts/cmux-next instead (trusted_pieces()), and the pieces left out because the push changes their script.
    trusted_pieces: dict[str, list[str]] = field(default_factory=dict)
    trusted_skipped: dict[str, list[str]] = field(default_factory=dict)
    trusted: Path | None = None  # the reviewed copy trusted_pieces run from


def git(repo: Path, *args: str, check: bool = True, lazy: bool = True) -> str:
    """LAZY=False for a read of refs and commits only: see no_lazy_fetch()."""
    result = subprocess.run(["git", "-C", str(repo), *args], text=True, capture_output=True,
                            env=None if lazy else no_lazy_fetch())
    if check and result.returncode in (-9, -15, 137, 143):
        # The host killed git (a lane VM's memory cap, `git worktree add` of a 49,000-file lint tree): no verdict.
        # Exit 137 so the fast gates runner names it a kill, never a finding (2026-12-01: web lint "failed (exit 1)"
        # 17 s in, right after this worktree add, on a push whose every other red was a kill).
        print(f"::error title=web lint (infra)::web-lint: git {' '.join(args)[:160]} was killed "
              f"(exit {result.returncode}): an infra error, likely out of memory, not a finding of this change; free "
              "memory or rerun the gate", flush=True)
        raise SystemExit(137)
    if check and result.returncode != 0:
        raise SystemExit(f"web-lint: git {' '.join(args)} failed: {result.stderr.strip()}")
    return result.stdout


PUSH_RANGE = "push_range.py"

# trust_base() reads the reviewed branches' refs on every push. In a worktree of a blobless mirror a ref whose commit
# the mirror lacks made `rev-parse ref^{commit}` lazy-fetch that commit's whole history, and pushes sat in this hook
# 526 to 1436 s with no violation named (hq handbook blobless-mirror-hangs-in-a-lazy-fetch-of-history, 2026-11-18).
# Its ref and commit reads run with lazy fetch off, so such a ref reads as absent (a full clone ignores the
# variable). Reads that may need file contents keep lazy fetch.
def no_lazy_fetch() -> dict[str, str]:
    return {**os.environ, "GIT_NO_LAZY_FETCH": "1"}


def load_push_range(trusted_scripts: Path | None):
    """scripts/cmux-next/push_range.py: which commits a push owns, the one definition the cmux-next gate,
    guardrails and arch ratchet use too. The hook passes the installed reviewed copy (--trusted-scripts-dir,
    the cmux-next-checks snapshot); a manual or CI run reads the one next to this file. Exits with what to do
    when it is missing (the hook then refuses the push)."""
    import importlib.util  # noqa: PLC0415

    name = "cmux_next_push_range"  # the gate's name too: one copy per process
    if name in sys.modules:
        return sys.modules[name]
    path = (trusted_scripts or Path(__file__).resolve().parent / "cmux-next") / PUSH_RANGE
    if not path.is_file():
        raise SystemExit(f"web-lint: {path} is missing; rerun scripts/install-git-hooks.sh")
    spec = importlib.util.spec_from_file_location(name, path)
    module = importlib.util.module_from_spec(spec)
    sys.modules[name] = module  # dataclasses look their module up
    writes, sys.dont_write_bytecode = sys.dont_write_bytecode, True  # no __pycache__ left in the checkout
    try:
        spec.loader.exec_module(module)
    finally:
        sys.dont_write_bytecode = writes
    return module


# A run by hand in a shallow clone (cmux-ci's fast-checks checkout of a snapshot, depth 2) deepens it this far, one step
# at a time, until HEAD meets the shared base; each step is one fetch on this limit.
DEEPEN_STEPS = (200, 2000)
DEEPEN_FETCH_SECONDS = 120


def is_shallow(repo: Path) -> bool:
    return git(repo, "rev-parse", "--is-shallow-repository", check=False).strip() == "true"


def deepen_to_base(repo: Path, push_range, remote: str, head: str) -> list[str]:
    """In a shallow clone, fetch the shared base (origin/feat-cmux-next) and HEAD's history together, deeper each step
    (DEEPEN_STEPS), until HEAD meets the base. Only ever run in a clone that is already shallow, so it never cuts a full
    clone's history (tests/test_ci_no_shallow_dev_fetch.py). Returns why each fetch failed, empty when one worked."""
    tip = git(repo, "rev-parse", "--verify", "--quiet", f"{head}^{{commit}}", check=False).strip()
    upstream = push_range.UPSTREAM  # refs/remotes/origin/feat-cmux-next
    branch = upstream.split("/", 3)[-1]
    env = push_range._no_prompt_env(repo) if hasattr(push_range, "_no_prompt_env") else {**os.environ,
                                                                                        "GIT_TERMINAL_PROMPT": "0"}
    failures = []
    for depth in DEEPEN_STEPS:
        if not is_shallow(repo):  # depth flags only in a shallow clone (see above)
            break
        argv = ["git", "-C", str(repo), "-c", "credential.interactive=false", "fetch", "--quiet", "--no-tags",
                f"--depth={depth}", remote, f"+refs/heads/{branch}:{upstream}", *([tip] if tip else [])]
        try:
            done = subprocess.run(argv, text=True, capture_output=True, env=env, stdin=subprocess.DEVNULL,
                                  timeout=DEEPEN_FETCH_SECONDS)
            why = "" if done.returncode == 0 else ((done.stderr.strip().splitlines() or [f"exit {done.returncode}"])[-1])
        except subprocess.TimeoutExpired:
            why = f"no answer in {DEEPEN_FETCH_SECONDS}s"
        except OSError as error:
            why = str(error)
        if why:
            failures.append(f"depth {depth}: {why}")
            break  # a remote that refused once refuses deeper too
        failures = []
        if tip and git(repo, "merge-base", tip, upstream, check=False).strip():
            break
    return failures


def shallow_fallback(repo: Path, head: str) -> tuple[str | None, int]:
    """The oldest first-parent commit this shallow clone has below HEAD, and how many commits down it is; None when
    HEAD is all the clone has."""
    chain = git(repo, "rev-list", "--first-parent", head, check=False).split()
    return (chain[-1], len(chain) - 1) if len(chain) > 1 else (None, 0)


def own_files(repo: Path, own, head: str | None) -> list[str]:
    """The files the own range OWN (push_range.OwnRange) changes at HEAD (a commit, or None: the working tree):
    over its base, and for a merge also since the head of every range it does not own (a file only upstream
    changed is the merged upstream's; a file only the branch's earlier push changed is that push's)."""
    files = set(changed_files(repo, own.base, head))
    for _, already in own.before:
        files &= set(changed_files(repo, already, head))
    return sorted(files)


def changed_files(repo: Path, base: str, head: str | None) -> list[str]:
    """Files added, copied, modified or renamed from base to head (or the working tree)."""
    args = ["diff", "--name-only", "--no-renames", "--diff-filter=ACMRT", base]
    if head is not None:
        args.append(head)
    names = git(repo, *args).splitlines()
    if head is None:
        names += git(repo, "ls-files", "--others", "--exclude-standard").splitlines()
    return sorted(set(n for n in names if n))


def under(path: str, prefixes: tuple[str, ...]) -> bool:
    return any(path == p.rstrip("/") or path.startswith(p) for p in prefixes)


def fold(path: str) -> str:
    """PATH as a case-insensitive, normalization-insensitive file system (macOS) sees it: two paths with one fold
    are one file there, so the trust checks compare folds."""
    if path.isascii():
        return path.lower()
    normal = unicodedata.normalize("NFC", path)
    # HFS+ ignores some format characters (U+200C, U+FEFF ...) in names: drop every one of that category.
    return "".join(char for char in normal if unicodedata.category(char) != "Cf").casefold()


def folded(prefixes: tuple[str, ...]) -> tuple[str, ...]:
    return tuple(fold(p) for p in prefixes)


def above(path: str, prefixes: tuple[str, ...]) -> bool:
    """PATH is a parent folder of one of PREFIXES: changing it (a folder turned into a symlink) changes them."""
    return any(p.startswith(f"{path.rstrip('/')}/") and p.rstrip("/") != path.rstrip("/") for p in prefixes)


def folders_above(directories: tuple[str, ...]) -> tuple[str, ...]:
    """The folders above each of DIRECTORIES, up to the repository root ("")."""
    found = []
    for directory in directories:
        parts = directory.strip("/").split("/")
        found += ["/".join(parts[:n]) for n in range(len(parts))]
    return tuple(dict.fromkeys(found))


def above_package(path: str, directories: tuple[str, ...]) -> bool:
    """PATH lies directly in a folder above one of DIRECTORIES, or in a node_modules there. Tools search upward from
    a package for what they load: Vite a PostCSS config up to the workspace root (which a root package.json or
    pnpm-workspace.yaml moves), TypeScript and bun their configs, Node node_modules. So every such file is check
    code; no push to these folders' own files is common (2 in 410 web pushes, both .gitignore)."""
    path = fold(path)
    for folder in folded(folders_above(directories)):
        inside = path[len(folder) + 1:] if folder else path
        if folder and not path.startswith(f"{folder}/"):
            continue
        if "/" not in inside or inside.startswith("node_modules/"):
            return True
    return False


def in_node_modules(path: str) -> bool:
    """PATH, folded, has a node_modules folder in it: whatever it holds, tools run (a package's .bin/eslint, a module a
    bare import finds walking up), so a node_modules a push carries is check code wherever it is."""
    folded_path = fold(path)
    return "node_modules" in folded_path and "node_modules" in folded_path.split("/")


# Config modules the build and lint tools find by name in any folder of a package, and run as code: vite-plus 1.3's
# `vp lint` runs a nested vite.config.ts it finds under src/, though nothing imports it. Every vite, vitest, vite-plus
# and prettier config, wherever it sits in a package, is check code (tool_config_in()).
TOOL_CONFIG = re.compile(r"^(?:(?:vite|vitest|vite-plus|prettier)\.config\..+|\.prettierrc(?:\..*)?)$")


# Config files the lint tools find by name in any folder they lint, and load code from (oxlint's jsPlugins, an
# eslint.config.* module): oxlint and oxfmt rc files and config modules, and ESLint's flat and legacy configs. vite-plus
# 1.3's `vp lint` ignores a nested .oxlintrc.json, but plain oxlint loads one; the hook does not rely on the tool.
LINT_CONFIG = re.compile(r"^(?:\.?(?:oxlintrc|oxfmtrc)(?:\..*)?|(?:oxlint|oxfmt|eslint)\.config\..+|\.eslintrc(?:\..*)?)$")


def lint_config_in(path: str, directories: tuple[str, ...]) -> bool:
    """PATH, folded, is a lint tool's config by name (LINT_CONFIG) anywhere in one of DIRECTORIES, src/ included."""
    folded_path = fold(path)
    return (LINT_CONFIG.match(folded_path.rsplit("/", 1)[-1]) is not None
            and any(folded_path.startswith(f"{fold(d)}/") for d in directories))


def tool_config_in(path: str, directories: tuple[str, ...]) -> bool:
    """PATH, folded, is a build or lint tool's config module by name (TOOL_CONFIG) anywhere in one of DIRECTORIES."""
    folded_path = fold(path)
    return (TOOL_CONFIG.match(folded_path.rsplit("/", 1)[-1]) is not None
            and any(folded_path.startswith(f"{fold(d)}/") for d in directories))


def is_check_code(path: str, executed: tuple[str, ...], sources: tuple[str, ...] = (),
                  directories: tuple[str, ...] = ()) -> bool:
    """PATH, folded, is in a node_modules (in_node_modules()), at, inside (outside SOURCES) or a parent folder of an
    EXECUTED path, or directly in a folder above one of DIRECTORIES (the package and its local builds;
    above_package())."""
    if in_node_modules(path) or (directories and (above_package(path, directories)
                                                   or tool_config_in(path, directories)
                                                   or lint_config_in(path, directories))):
        return True
    path, executed, sources = fold(path), folded(executed), folded(sources)
    return (under(path, executed) and not under(path, sources)) or above(path, executed)


def package_directories(package) -> tuple[str, ...]:
    """The folders a package's check runs tools in: its own and its local builds'."""
    return (package.directory, *(build.directory for build in getattr(package, "builds", ())))


def executed_changes(package: ScriptPackage, files: list[str]) -> list[str]:
    sources = tuple(f"{package.directory}/{d}" for d in SOURCE_DIRS)
    return [path for path in files if is_check_code(path, package.executed, sources, package_directories(package))]


def eslint_executed_changes(package: EslintPackage, files: list[str]) -> list[str]:
    executed = folded(package.executed)
    return [f for f in files if fold(f) in executed or above(fold(f), executed) or in_node_modules(f)
            or above_package(f, package_directories(package)) or tool_config_in(f, package_directories(package))
            or lint_config_in(f, package_directories(package))]


# The branches whose history is reviewed: check code that matches where a pushed commit meets one of them is
# reviewed code. The remote's HEAD (main) counts too, for a main-based branch. Only on a reviewed remote
# (reviewed_remotes()): a fork's feat-cmux-next is whatever its owner pushed.
REVIEWED_BRANCHES = ("feat-cmux-next", "HEAD")
REVIEWED_URL = re.compile(r"^(?:(?:https|ssh|git)://(?:[^@/]+@)?|[^@/:]+@)github\.com[:/]manaflow-ai/cmux(?:\.git)?/?$")
# `git config --add cmux.reviewedRemote NAME`: a remote of this clone whose branches are reviewed though its URL is not
# manaflow-ai/cmux's (a mirror). Local config, which no push can set.
REVIEWED_REMOTE_CONFIG = "cmux.reviewedRemote"
# A branch more commits than this past where it meets feat-cmux-next is not based on it (a main-based branch): the
# remote's HEAD may then meet it nearer. Counted with a cap, so a feat-based push pays for its own commits only.
FAR = 2000


def reviewed_remotes(repo: Path) -> list[str]:
    """The remotes of this clone whose branches are reviewed: those whose URL is manaflow-ai/cmux, and the ones local
    config names (REVIEWED_REMOTE_CONFIG). Never the pushed remote for being pushed to."""
    names = git(repo, "remote", check=False).split()
    reviewed = [name for name in names
                if REVIEWED_URL.search(git(repo, "remote", "get-url", name, check=False).strip())]
    configured = git(repo, "config", "--get-all", REVIEWED_REMOTE_CONFIG, check=False).split()
    return list(dict.fromkeys(reviewed + [name for name in configured if name in names]))


def trust_base(repo: Path, head: str) -> str | None:
    """Where HEAD meets a reviewed branch of a reviewed remote, or None when this clone has none (the caller then
    fails closed). The hook measures check-code changes from here, never from the branch's own last pushed head nor
    from the pushed remote's branches. Any such merge base holds only reviewed code, so the choice changes how much
    the hook lints, never what it trusts: feat-cmux-next first (one cheap merge base), the remote's HEAD only for a
    branch far past it or a clone without it."""
    found = []
    for branch in REVIEWED_BRANCHES:
        for remote in reviewed_remotes(repo):
            ref = f"refs/remotes/{remote}/{branch}"
            if subprocess.run(["git", "-C", str(repo), "rev-parse", "-q", "--verify", f"{ref}^{{commit}}"],
                              capture_output=True, env=no_lazy_fetch()).returncode != 0:
                continue
            base = git(repo, "merge-base", head, ref, check=False, lazy=False).strip()
            if not base:
                continue
            distance = len(git(repo, "rev-list", f"--max-count={FAR}", f"{base}..{head}", lazy=False).split())
            if distance < FAR:
                return base
            found.append((distance, base))
    return min(found)[1] if found else None


def trust_files(repo: Path, base: str, head: str) -> list[str]:
    """Every path that differs between BASE and HEAD: added, changed, deleted or changed in type (a file or folder
    turned into a symlink), so no change to check code hides from executed_changes()."""
    return sorted(set(n for n in git(repo, "diff", "--name-only", "--no-renames", base, head).splitlines() if n))


SYMLINK_MODE = "120000"


def executed_symlinks(repo: Path, sha: str, executed: tuple[str, ...], sources: tuple[str, ...] = (),
                      directories: tuple[str, ...] = ()) -> list[str]:
    """The symlinks commit SHA holds at check code: at an EXECUTED path, inside one (outside SOURCES, which the
    check never runs), or at a parent folder of one. One `git ls-tree` over their top-level folders."""
    links = tree_symlinks(repo, sha)
    candidates = [path for path in links if is_check_code(path, executed, sources, directories)]
    if not candidates:
        return []
    # A link at check code is safe only when it points at another file that is itself check code (inside the
    # repository, not a link): any change to that target is then a change to check code (AGENTS.md -> CLAUDE.md).
    names = set(links)
    files = CommitFiles(repo, sha)
    try:
        found = []
        for path in candidates:
            target_text = (files.read(path) or b"").decode("utf-8", "surrogateescape")
            target = posixpath.normpath(posixpath.join(posixpath.dirname(path), target_text))
            if (target_text.startswith("/") or target.startswith("../") or target == ".." or target in names
                    or files.read(target) is None or not is_check_code(target, executed, sources, directories)):
                found.append(path)
    finally:
        files.close()
    return sorted(found)


@dataclass(frozen=True)
class _TreeIndex:
    symlinks: list[str]
    node_modules: list[str]
    blobs: dict[str, str]
    regular_blobs: list[str]
    special: list[str]


_TREE_INDEXES: dict[tuple[str, str], _TreeIndex] = {}


def _tree_index(repo: Path, sha: str) -> _TreeIndex:
    """Single-pass index of commit SHA from one `git ls-tree -r -z` kept per commit: symlinks, node_modules paths,
    all blob paths (including symlinks, matching CommitFiles.read()), regular non-symlink blobs, and special entries
    (symlinks/submodules). Raises when git fails: an empty list must mean none, never that the listing failed."""
    key = (str(repo), sha)
    cached = _TREE_INDEXES.get(key)
    if cached is not None:
        return cached
    listed = subprocess.run(["git", "-C", str(repo), "ls-tree", "-r", "-z", sha], capture_output=True)
    if listed.returncode in (-9, -15, 137, 143):
        raise SystemExit(137)
    if listed.returncode != 0:
        raise SystemExit(f"web-lint: git ls-tree {sha} failed: {listed.stderr.decode(errors='replace').strip()}")
    symlinks: list[str] = []
    node_modules: list[str] = []
    blobs: dict[str, str] = {}
    regular_blobs: list[str] = []
    special: list[str] = []
    for entry in listed.stdout.decode("utf-8", "surrogateescape").split("\0"):
        if not entry:
            continue
        meta, _, path = entry.partition("\t")
        mode, kind, oid = meta.split(" ", 2)
        if mode == SYMLINK_MODE:
            symlinks.append(path)
        if in_node_modules(path):
            node_modules.append(path)
        if kind == "blob":
            blobs[path] = oid
            if mode == SYMLINK_MODE:
                special.append(path)
            else:
                regular_blobs.append(path)
        else:
            special.append(path)
    idx = _TreeIndex(
        symlinks=symlinks,
        node_modules=node_modules,
        blobs=blobs,
        regular_blobs=regular_blobs,
        special=special,
    )
    _TREE_INDEXES[key] = idx
    return idx


def tree_listing(repo: Path, sha: str) -> tuple[list[str], list[str]]:
    """(every symlink, every path in a node_modules) of commit SHA, from one `git ls-tree -r` of the whole tree kept
    per commit: git's pathspecs can't match a folder whose case differs, so the trust checks filter the full list
    with fold(). Raises when git fails: an empty list must mean none, never that the listing failed."""
    idx = _tree_index(repo, sha)
    return idx.symlinks, idx.node_modules


def tree_symlinks(repo: Path, sha: str) -> list[str]:
    """Every symlink in commit SHA (tree_listing())."""
    return tree_listing(repo, sha)[0]


def tracked_node_modules(repo: Path, sha: str, directories: tuple[str, ...]) -> list[str]:
    """The node_modules paths commit SHA tracks in a package folder in DIRECTORIES, under it, or in a folder above
    it: what that package's tools would run. Always refused, whatever a reviewed branch holds (none does)."""
    found = []
    for path in tree_listing(repo, sha)[1]:
        folded_path = fold(path)
        inside = any(folded_path.startswith(f"{fold(d)}/") for d in directories)
        if inside or above_package(path, directories):
            found.append(path)
    return sorted(found)


JS_EXTENSIONS = (".ts", ".tsx", ".mts", ".cts", ".js", ".jsx", ".mjs", ".cjs")
# What a module names as code it loads: an import or export from, a side-effect import, import(), require() and
# new URL(..., import.meta.url) (a loader path handed to a tool), with a quoted literal.
IMPORT_SPEC = re.compile(r"""(?:\bfrom|(?<![@\w.$])import|\brequire\s*\(|\bimport\s*\(|\bnew\s+URL\s*\()\s*(["'`])([^"'`\n]+)\1""")
# import(...) or require(...) of anything but one plain string literal (a name built with + or ${} too): the module
# it loads can't be told from the source.
COMPUTED_IMPORT = re.compile(r"""(?<![@\w.$])(?:import|require)\s*\(\s*(?!(["'])[^"'\n]*\1\s*[,)])(?!`[^`$\n]*`\s*[,)])""")
# A line that is all comment: an import() it mentions loads nothing.
COMMENT_LINE = re.compile(r"^\s*(?://|/\*|\*)")
# In a JSON config a tool reads (an Oxlint `jsPlugins` list): a relative path string names a module it loads.
JSON_MODULE = re.compile(r'"(\.{1,2}/[^"\n]+(?:%s))"' % "|".join(re.escape(e) for e in JS_EXTENSIONS))
LIFECYCLE_SCRIPTS = ("preinstall", "install", "postinstall", "prepare")
MAX_CLOSURE = 5000


class CommitFiles:
    """The files of commit SHA, read from git objects with one `git cat-file --batch` (never a checkout)."""

    def __init__(self, repo: Path, sha: str):
        self.sha = sha
        self.process = subprocess.Popen(["git", "-C", str(repo), "cat-file", "--batch"], stdin=subprocess.PIPE,
                                        stdout=subprocess.PIPE)
        self.cache: dict[str, bytes | None] = {}

    def read(self, path: str, oid: str | None = None) -> bytes | None:
        """PATH's content in the commit, or None when it is no file there (through a symlinked folder neither).
        When OID is already known from ls-tree, look up the blob directly without re-walking git trees."""
        if path not in self.cache:
            query = f"{oid}\n" if oid is not None else f"{self.sha}:{path}\n"
            self.process.stdin.write(query.encode("utf-8", "surrogateescape"))
            self.process.stdin.flush()
            line = self.process.stdout.readline()
            if not line:  # git died: never read that as "no such file"
                raise SystemExit(f"web-lint: git cat-file stopped while reading {self.sha}; nothing was linted")
            header = line.split()
            if len(header) == 3 and header[1] == b"blob" and header[2].isdigit():
                data = self.process.stdout.read(int(header[2]))
                self.process.stdout.read(1)
                self.cache[path] = data
            else:
                if len(header) == 3 and header[1] in (b"tree", b"commit", b"tag") and header[2].isdigit():
                    self.process.stdout.read(int(header[2]) + 1)
                self.cache[path] = None
        return self.cache[path]

    def close(self) -> None:
        self.process.stdin.close()
        self.process.wait()


def package_entry_points(text: str) -> list[str]:
    """The files a folder's package.json names as what importing the folder loads (main, module, browser, exports),
    as specifiers relative to the package.json; an unreadable one names none (its folder's index files still count)."""
    try:
        manifest = json.loads(text)
    except ValueError:
        return []
    found = []

    def walk(value):
        if isinstance(value, str):
            found.append(value if value.startswith(("./", "../")) else f"./{value}")
        elif isinstance(value, dict):
            for item in value.values():
                walk(item)
        elif isinstance(value, list):
            for item in value:
                walk(item)
    if isinstance(manifest, dict):
        for key in ("main", "module", "browser", "exports"):
            walk(manifest.get(key))
    return found


def module_candidates(importer: str, spec: str) -> list[str]:
    """The repository paths a relative SPEC in IMPORTER may load: every file Node, bun, Vite or TypeScript may try
    (a folder's package.json is read for the files it names)."""
    path = posixpath.normpath(posixpath.join(posixpath.dirname(importer), spec.split("?", 1)[0]))
    prefix = "" if path == "." else f"{path}/"
    found = [path, *(path + ext for ext in JS_EXTENSIONS), f"{prefix}package.json",
             *(f"{prefix}index{ext}" for ext in JS_EXTENSIONS)]
    for js, typed in ((".js", (".ts", ".tsx")), (".mjs", (".mts",)), (".cjs", (".cts",)), (".jsx", (".tsx",))):
        if path.endswith(js):
            found += [path[:-len(js)] + ext for ext in typed]
    return found


def executed_sources(repo: Path, sha: str, package: ScriptPackage, scripts: dict) -> tuple[set[str], list[str]]:
    """(the folded paths of every file the package's check code loads as a module in commit SHA, the reasons the hook
    can't trust that set). It starts from the files the check and fix scripts and the install lifecycle scripts name,
    and the config files the tools load from the package folder (`*.config.*`), and follows every relative import,
    export, import(), require() and new URL() literal, and every module path a JSON config names. A computed
    import(), a `#` import, or a module in the set that is a symlink or sits below one makes the set untrustworthy."""
    entries = set()
    for script in ("check", "check:fix", *LIFECYCLE_SCRIPTS):
        entries.update(named_scripts(package, scripts, script))
    top = git(repo, "ls-tree", "-z", "--name-only", sha, "--", f"{package.directory}/")
    entries.update(name for name in top.split("\0") if re.search(r"\.config\.[cm]?[jt]s$", name))
    blobs = _tree_index(repo, sha).blobs
    files: CommitFiles | None = None
    reached, problems, unresolved = set(), [], set()
    todo = sorted(e for e in entries if e.endswith(JS_EXTENSIONS + (".json",)))
    try:
        while todo and len(reached) < MAX_CLOSURE:
            path = todo.pop()
            if path in reached:
                continue
            lookup = path[2:] if path.startswith("./") else path
            oid = blobs.get(lookup)
            if oid is None:
                unresolved.add(path)
                continue
            if files is None:
                files = CommitFiles(repo, sha)
            data = files.read(path, oid)
            if data is None:
                unresolved.add(path)
                continue
            reached.add(path)
            text = data.decode("utf-8", "replace")
            if path == "package.json" or path.endswith("/package.json"):
                specs = package_entry_points(text)
            elif path.endswith(".json"):
                specs = JSON_MODULE.findall(text)
            else:
                # The raw text, comments too: a literal in a comment only adds a module, never hides one (a regex
                # literal that looks like a comment opener can't blank code). An import() whose argument is not one
                # literal refuses the package, unless its line is all comment.
                specs = [match.group(2) for match in IMPORT_SPEC.finditer(text)]
                if (("import" in text or "require" in text)
                        and any(COMPUTED_IMPORT.search(line) and not COMMENT_LINE.match(line)
                                for line in text.splitlines())):
                    problems.append(f"{path} (loads a module whose name is computed)")
            for spec in specs:
                if spec.startswith("#"):
                    problems.append(f"{path} (loads {spec}, a package import the hook does not follow)")
                elif spec.startswith(("./", "../")):
                    # Every candidate that exists, not only the first: resolvers try them in different orders (Vite
                    # .mjs before .ts), so a file a push adds beside the one this walk would pick is reached too.
                    candidates = module_candidates(path, spec)
                    hits = [c for c in candidates if (c[2:] if c.startswith("./") else c) in blobs]
                    todo += hits
                    if not hits:
                        unresolved.add(candidates[0])
        if todo:
            problems.append(f"{package.directory} (its check code loads more than {MAX_CLOSURE} modules)")
    finally:
        if files is not None:
            files.close()
    # A module that is a symlink, or a path that resolves to no file because a folder above it is one.
    wanted = {fold(p) for p in reached | unresolved}
    wanted |= {"/".join(p.split("/")[:n]) for p in wanted for n in range(1, p.count("/") + 1)}
    problems += [f"{name} (a symlink check code reaches)" for name in tree_symlinks(repo, sha) if fold(name) in wanted]
    return {fold(p) for p in reached}, problems


def escaping_paths(tree: Path, paths: list[str]) -> list[str]:
    """The PATHS (relative to TREE) that do not resolve, symlinks followed, to that same path in TREE: run from
    there, they would run something other than the tree's own reviewed file. A path the tree lacks is skipped."""
    root = Path(os.path.realpath(tree))
    escaped = []
    for rel in paths:
        lexical = Path(os.path.normpath(tree / rel))
        if not os.path.lexists(lexical):
            continue
        if Path(os.path.realpath(lexical)) != root / os.path.normpath(rel):
            escaped.append(rel)
    return escaped


def named_scripts(package: ScriptPackage, scripts: dict, script: str = "check") -> list[str]:
    """The repository paths of the files SCRIPT's pieces name (each `bun run NAME` resolved, as light_leaves()
    does), for escaping_paths(): every word of a piece that names a file of the package or above it."""
    found, seen, todo = [], set(), [script]
    while todo:
        name = todo.pop()
        if name in seen:
            continue
        seen.add(name)
        body = scripts.get(f"{name}:pieces") or scripts.get(name)
        if not isinstance(body, str):
            continue
        for piece in (p.strip() for p in body.split("&&") if p.strip()):
            try:
                words = shlex.split(piece)
            except ValueError:
                words = piece.split()
            if tuple(words[:2]) == SCRIPT_RUNNER and len(words) == 3:
                todo.append(words[2])
                continue
            for word in words[1:]:
                if "/" in word or word.endswith((".py", ".ts", ".mjs", ".js", ".sh", ".json")):
                    path = posixpath.normpath(posixpath.join(package.directory, word))
                    if not path.startswith("../") and not path.startswith("/"):
                        found.append(path)
    return sorted(set(found))


def _batch_read_blobs(repo: Path, sha: str, paths: list[str]) -> dict[str, bytes | None]:
    """Read PATHS from commit SHA in one `git cat-file --batch` call (no lingering process)."""
    if not paths:
        return {}
    if any("\n" in path or "\r" in path for path in paths):
        out: dict[str, bytes | None] = {}
        for path in paths:
            r = subprocess.run(["git", "-C", str(repo), "cat-file", "blob", f"{sha}:{path}"], capture_output=True)
            if r.returncode in (-9, -15, 137, 143):
                raise SystemExit(137)
            out[path] = r.stdout if r.returncode == 0 else None
        return out
    req = "".join(f"{sha}:{path}\n" for path in paths).encode("utf-8", "surrogateescape")
    proc = subprocess.run(["git", "-C", str(repo), "cat-file", "--batch"], input=req, capture_output=True)
    if proc.returncode in (-9, -15, 137, 143):
        raise SystemExit(137)
    if proc.returncode != 0:
        raise SystemExit(f"web-lint: git cat-file {sha} failed: {proc.stderr.decode(errors='replace').strip()}")
    out: dict[str, bytes | None] = {}
    buf = proc.stdout
    pos = 0
    for path in paths:
        nl = buf.find(b"\n", pos)
        if nl < 0:
            raise SystemExit(f"web-lint: git cat-file stopped while reading {sha}; nothing was linted")
        header = buf[pos:nl].split()
        pos = nl + 1
        if len(header) == 3 and header[1] == b"blob" and header[2].isdigit():
            size = int(header[2])
            out[path] = buf[pos:pos + size]
            pos += size + 1
        else:
            if len(header) == 3 and header[1] in (b"tree", b"commit", b"tag") and header[2].isdigit():
                pos += int(header[2]) + 1
            out[path] = None
    return out


def snapshot(repo: Path, sha: str | None):
    """(exists, read) for repository paths in commit `sha`, from git objects, so a plan needs no checkout;
    the working tree for None."""
    if sha is None:
        return (lambda rel: (repo / rel).is_file()), (lambda rel: (repo / rel).read_text(encoding="utf-8"))
    directories = [p.directory for p in SCRIPT_PACKAGES] + [p.directory for p in ESLINT_PACKAGES]
    names = set(git(repo, "ls-tree", "-r", "--name-only", sha, "--", *directories).splitlines())
    raw_cache: dict[str, bytes | None] = {}

    def prefetch(rels: list[str]) -> None:
        missing = [rel for rel in dict.fromkeys(rels) if rel not in raw_cache]
        if missing:
            raw_cache.update(_batch_read_blobs(repo, sha, missing))

    def read(rel: str) -> str:
        if rel not in raw_cache:
            raw_cache.update(_batch_read_blobs(repo, sha, [rel]))
        raw = raw_cache[rel]
        if raw is None:
            raise SystemExit(f"web-lint: git show {sha}:{rel} failed: missing blob")
        text = raw.decode("utf-8")
        return text.replace("\r\n", "\n").replace("\r", "\n") if "\r" in text else text

    read.prefetch = prefetch  # type: ignore[attr-defined]
    return names.__contains__, read


# The module-level name a source-check script declares the repository paths it reads under.
INPUTS_NAME = "INPUTS"


def module_binding(statement) -> str | None:
    """The name a module-level `NAME = value` or `NAME: type = value` binds, or None."""
    if isinstance(statement, ast.Assign) and len(statement.targets) == 1 and isinstance(statement.targets[0], ast.Name):
        return statement.targets[0].id
    if isinstance(statement, ast.AnnAssign) and isinstance(statement.target, ast.Name):
        return statement.target.id
    return None


def declared_inputs(source: str) -> tuple[str, ...]:
    """The paths a check script declares it reads: its module-level `INPUTS` tuple, read with `ast`, never run.
    An entry is a string literal, a module-level string constant's name, an f-string or `+` of those, or `*NAME`
    of a module-level tuple of them, so the declaration names the very constants the script walks:
    `INPUTS = (TREE, f"{SWIFT_TREE}/**/*.swift")`. () when there is none or it is anything else."""
    try:
        module = ast.parse(source)
    except (SyntaxError, ValueError):
        return ()
    constants: dict[str, str | tuple[str, ...]] = {}

    def text(node) -> str | None:
        if isinstance(node, ast.Constant) and isinstance(node.value, str):
            return node.value
        if isinstance(node, ast.Name):
            found = constants.get(node.id)
            return found if isinstance(found, str) else None
        if isinstance(node, ast.BinOp) and isinstance(node.op, ast.Add):
            left, right = text(node.left), text(node.right)
            return None if left is None or right is None else left + right
        if isinstance(node, ast.JoinedStr):
            parts = [text(part.value if isinstance(part, ast.FormattedValue) and part.conversion == -1
                          and part.format_spec is None else part) for part in node.values]
            return None if None in parts else "".join(parts)
        return None

    def strings(node) -> tuple[str, ...] | None:
        if not isinstance(node, (ast.Tuple, ast.List)):
            return None
        entries: list[str] = []
        for item in node.elts:
            if isinstance(item, ast.Starred) and isinstance(item.value, ast.Name) \
                    and isinstance(constants.get(item.value.id), tuple):
                entries += constants[item.value.id]
            elif text(item) is not None:
                entries.append(text(item))
            else:
                return None
        return tuple(entries)

    for statement in module.body:
        target = module_binding(statement)
        if target is None or statement.value is None:
            continue
        name = target
        if name == INPUTS_NAME:
            return strings(statement.value) or ()
        found = text(statement.value)
        found = found if found is not None else strings(statement.value)
        if found is not None:
            constants[name] = found
        else:
            constants.pop(name, None)
    return ()


def input_matches(path: str, pattern: str) -> bool:
    """PATH is one of PATTERN's files: a path (that file, or anything under that folder), or `DIR/**/GLOB` and
    `**/GLOB` (a file whose name matches GLOB anywhere under DIR, or anywhere)."""
    if "**/" in pattern:
        prefix, name = pattern.split("**/", 1)
        return path.startswith(prefix) and fnmatch.fnmatchcase(posixpath.basename(path), name)
    pattern = pattern.rstrip("/")
    return path == pattern or path.startswith(f"{pattern}/")


def piece_inputs(package: ScriptPackage, piece: str, read) -> tuple[str, ...]:
    """What a source-check piece declares it reads (declared_inputs()), for a `python3 [-I] SCRIPT.py` piece the
    hook may run (light_script: a guarded scripts/ path); () for any other piece."""
    argv = light_argv(piece)
    if not argv or argv[0] != "python3" or not light_script(package, argv):
        return ()
    script = next(word for word in argv[1:] if not word.startswith("-"))
    try:
        return declared_inputs(read(posixpath.normpath(posixpath.join(package.directory, script))))
    except (OSError, ValueError, SystemExit):  # SystemExit: git() on a path the commit does not have
        return ()


def input_pieces(repo: Path, package: ScriptPackage, files: list[str], read) -> list[str]:
    """The pieces of PACKAGE's check (`bun run NAME` resolved, as light_leaves() does) whose declared inputs FILES
    touch, in check order, each once."""
    scripts = package_scripts(repo, package, read)  # {} for a package.json that is missing or unreadable
    if not files or not scripts:
        return []
    leaves, _ = light_leaves(package, script_chain(scripts, "check"), scripts)
    prefetch = getattr(read, "prefetch", None)
    if callable(prefetch):
        to_fetch = []
        for piece in leaves:
            argv = light_argv(piece)
            if argv and argv[0] == "python3" and light_script(package, argv):
                script = next(word for word in argv[1:] if not word.startswith("-"))
                to_fetch.append(posixpath.normpath(posixpath.join(package.directory, script)))
        if to_fetch:
            prefetch(to_fetch)
    chosen = []
    for piece in leaves:
        inputs = piece_inputs(package, piece, read)
        if piece not in chosen and any(input_matches(f, pattern) for f in files for pattern in inputs):
            chosen.append(piece)
    return chosen


def untrusted_check_code(repo: Path, package: ScriptPackage, trusted_files: list[str], sha: str | None,
                         read, *, include_js_sources: bool = True) -> list[str]:
    """Why PACKAGE's check code in commit SHA is not the reviewed code ([] when it is): TRUSTED_FILES (every path
    changed since trust_base()) change it, or SHA holds a symlink or a node_modules at it, or (when INCLUDE_JS_SOURCES
    is True, i.e. the package's JS/TS check itself will run) it loads a module the change touches or that can't be
    told (executed_sources())."""
    risky = executed_changes(package, trusted_files)
    if sha:
        sources = tuple(f"{package.directory}/{d}" for d in SOURCE_DIRS)
        risky += [f"{path} (a symlink)" for path in
                  executed_symlinks(repo, sha, package.executed, sources, package_directories(package))]
        risky += [f"{path} (a tracked node_modules)" for path in
                  tracked_node_modules(repo, sha, package_directories(package)) if path not in risky]
        if include_js_sources:
            loaded, problems = executed_sources(repo, sha, package, package_scripts(repo, package, read))
            risky += [f for f in trusted_files if fold(f) in loaded and f not in risky] + problems
    return risky


# The folder the hook holds a reviewed copy of (--trusted-scripts-dir): the source-check scripts live here.
TRUSTED_FOLDER = "scripts/cmux-next/"


def piece_script(package: ScriptPackage, piece: str) -> str:
    """The repository path of a `python3 [-I] SCRIPT.py ARGS` piece's script."""
    argv = light_argv(piece) or []
    script = next((word for word in argv[1:] if not word.startswith("-")), "")
    return posixpath.normpath(posixpath.join(package.directory, script))


def trusted_reader(trusted: Path, read):
    """READ, with scripts/cmux-next/ paths read from the reviewed copy TRUSTED instead of the pushed commit."""
    def reader(rel: str) -> str:
        if rel.startswith(TRUSTED_FOLDER):
            return (trusted / rel[len(TRUSTED_FOLDER):]).read_text(encoding="utf-8")
        return read(rel)
    return reader


def trusted_pieces(repo: Path, package: ScriptPackage, files: list[str], risky: list[str], trusted: Path | None,
                   read) -> tuple[list[str], list[str]]:
    """(the declared source-check pieces the hook runs from its reviewed copy TRUSTED for a package it can't lint,
    the ones left out: the push changes their script, or the copy has none). Only when every executed file the push
    changes (RISKY) is under scripts/cmux-next/, the one folder the copy holds; their INPUTS are the copy's, and
    only pieces whose script is in that folder qualify."""
    # Every reason a change under scripts/cmux-next/, and none a symlink: a link there could walk a reviewed check
    # that reads that folder outside the tree.
    if (trusted is None or not trusted.is_dir() or not all(path.startswith(TRUSTED_FOLDER) for path in risky)
            or any(path.endswith(" (a symlink)") for path in risky)):
        return [], []
    run, skipped = [], []
    for piece in input_pieces(repo, package, files, trusted_reader(trusted, read)):
        script = piece_script(package, piece)
        if not script.startswith(TRUSTED_FOLDER):
            continue  # input_pieces read no INPUTS for it from the copy: trusted_reader reads other paths as pushed
        if script in risky or not (trusted / script[len(TRUSTED_FOLDER):]).is_file():
            skipped.append(piece)
        else:
            run.append(piece)
    return run, skipped


# Runs a reviewed check script (argv[2]) as if it sat at its own path (argv[3]) in the tree argv[1], so it reads
# that tree (each check finds its repository from __file__). No module or code file in the tree is imported or opened
# as code, and no program in the tree is started:
# * -I keeps the environment and the user site out; '' and the working directory (the pushed package) leave sys.path
#   before anything is imported, so no pushed module can stand in for the stdlib;
# * a finder first on sys.meta_path refuses any module whose file is in the tree (the import statement,
#   __import__ and importlib.import_module all ask it), and the `import` audit event refuses one while sys.path
#   names the tree or a folder in it;
# * the `open` audit event refuses to open a code file in the tree (.py, .pyc, .so, .zip, .pth ...), which is how
#   runpy, spec_from_file_location/exec_module and zipimport read one; `ctypes.dlopen` of a tree path is refused;
# * a check may start only the programs in TRUSTED_PROGRAMS, found outside the tree: every subprocess, os.exec*,
#   os.spawn*, os.posix_spawn* and os.system is resolved to every file the system may run for it (for subprocess, a
#   bare name through the PATH of the env it is given; os.exec names its final path, which a bare name reads from the
#   folder it starts in; posix_spawn and posix_spawnp raise the same event, so both readings; an empty or relative
#   PATH entry and a relative path from the start folder), and refused unless each of those that exists is one of
#   them, found in a folder outside the tree and resolving, symlinks followed, outside it too. A shell (shell=True, os.system, os.popen) or an
#   interpreter is never one, so neither a tree program nor a tree script can start. Out of reach, like exec of text
#   a check reads: a C call that raises no audit event (ctypes calling libc's system()).
# Out of reach for any in-process guard: a reviewed check that execs text it reads (open() and io.open_code() raise
# the same audit event). That is a review rule: a check never executes what it reads.
# The reviewed script is read and compiled before the guards go in: the hook's copy lives in the checkout's git
# directory, which is inside the tree when the lint runs in place. A refusal is an ImportError that fails the check
# loudly; a check reads data files in the tree (not files with a code suffix) as it likes.
# The programs a reviewed check run from the hook's copy may start (check-xcstrings-keys lists files with git).
TRUSTED_PROGRAMS = ("git",)
TRUSTED_RUNNER = (
    "import sys\n"
    "sys.path[:] = [p for p in sys.path if p not in ('', '.')]\n"
    "import os\n"
    "sys.path[:] = [p for p in sys.path if os.path.abspath(p) != os.getcwd()]\n"
    "import importlib.machinery, shutil\n"
    "root, script, path, *args = sys.argv[1:]\n"
    "with open(script, encoding='utf-8') as handle:\n"
    "    code = compile(handle.read(), path, 'exec')\n"
    "inside = os.path.realpath(root)\n"
    f"ALLOWED = {TRUSTED_PROGRAMS!r}\n"
    "CODE = ('.py', '.pyc', '.pyo', '.pyw', '.so', '.pyd', '.dylib', '.zip', '.egg', '.whl', '.pth')\n"
    "def in_tree(entry):\n"
    "    real = os.path.realpath(os.fsdecode(entry) or '.')\n"
    "    return real == inside or real.startswith(inside + os.sep)\n"
    "RUNNER = os.getpid()\n"
    "def stop(message):\n"
    "    # In a forked child (os.spawnv forks, then execs) an exception ends only the child, and the check goes on:\n"
    "    # the child says why and ends the runner (the check) as well, so the refusal fails the check.\n"
    "    if os.getpid() != RUNNER:\n"
    "        os.write(2, (message + '\\n').encode())\n"
    "        os.kill(RUNNER, 15)\n"
    "        os._exit(126)\n"
    "    raise ImportError(message)\n"
    "def no(what):\n"
    "    stop(f'web lint: {what} is in the pushed tree; the hook runs only its reviewed copy of the '\n"
    "         'check, so it must load no code from the tree')\n"
    "class TreeFinder:\n"
    "    @staticmethod\n"
    "    def find_spec(name, search=None, target=None):\n"
    "        spec = importlib.machinery.PathFinder.find_spec(name, search)\n"
    "        if spec is not None and spec.origin and spec.has_location and in_tree(spec.origin):\n"
    "            no(spec.origin)\n"
    "        return None\n"
    "def refuse(event, details):\n"
    "    if event == 'import' and any(in_tree(str(entry)) for entry in (details[2] or ())):\n"
    "        no(f'a sys.path entry for {details[0]}')\n"
    "    elif event == 'open' and isinstance(details[0], (str, bytes, os.PathLike)):\n"
    "        name = os.fsdecode(details[0])\n"
    "        if name.lower().endswith(CODE) and in_tree(name):\n"
    "            no(name)\n"
    "    elif event == 'ctypes.dlopen' and details[0] and in_tree(details[0]):\n"
    "        no(details[0])\n"
    "    elif event == 'os.system':\n"
    "        stop(f'web lint: refused to start a shell ({os.fsdecode(details[0])!r}): a check run from the '\n"
    "                          'hook\\'s reviewed copy may start only ' + ', '.join(ALLOWED) + ', from outside the tree')\n"
    "    elif event in ('subprocess.Popen', 'os.exec', 'os.posix_spawn', 'os.spawn'):\n"
    "        if event == 'subprocess.Popen':\n"
    "            program, args, cwd, env = details\n"
    "            if program is None:\n"
    "                program = args if isinstance(args, (str, bytes, os.PathLike)) else list(args)[0]\n"
    "        elif event == 'os.spawn':\n"
    "            program, cwd, env = details[1], None, details[3]\n"
    "        else:\n"
    "            program, cwd, env = details[0], None, details[2]\n"
    "        name = os.fsdecode(program)\n"
    "        start = os.fsdecode(cwd) if cwd else os.getcwd()\n"
    "        # Every file the system may run for this call; each one that exists must pass, and one must exist.\n"
    "        # os.exec always names the final path (exec*p raises one event per joined candidate) and the kernel reads a\n"
    "        # bare one from the current folder; posix_spawn and posix_spawnp raise the same event, so both readings.\n"
    "        candidates = []\n"
    "        if os.sep in name or event in ('os.exec', 'os.posix_spawn', 'os.spawn'):\n"
    "            candidates.append(os.path.join(start, name))\n"
    "        if os.sep not in name and event != 'os.exec':\n"
    "            own = event in ('os.posix_spawn', 'os.spawn') or env is None\n"
    "            path = os.environ.get('PATH') if own else env.get('PATH', env.get(b'PATH'))\n"
    "            path = os.fsdecode(path) if path is not None else os.defpath\n"
    "            # An empty or relative PATH entry is looked up from the folder the program starts in, as exec does.\n"
    "            entries = [os.path.join(start, entry) for entry in path.split(os.pathsep)]\n"
    "            candidates.append(shutil.which(name, path=os.pathsep.join(entries)))\n"
    "        existing = [c for c in candidates if c and os.path.lexists(c)]\n"
    "        bad = not existing or any(in_tree(os.path.realpath(c)) or in_tree(os.path.dirname(os.path.abspath(c)))\n"
    "                                  or os.path.basename(c) not in ALLOWED for c in existing)\n"
    "        found = existing[0] if existing else None\n"
    "        if bad:\n"
    "            stop(f'web lint: refused to start {name!r} (found at {found}): a check run from the '\n"
    "                              'hook\\'s reviewed copy may start only ' + ', '.join(ALLOWED) + ', from outside the tree')\n"
    "sys.meta_path.insert(0, TreeFinder)\n"
    "sys.addaudithook(refuse)\n"
    "sys.argv = [path, *args]\n"
    "exec(code, {'__name__': '__main__', '__file__': path, '__builtins__': __builtins__})\n"
)


def trusted_check_argv(tree: Path, trusted: Path, package: ScriptPackage, piece: str) -> list[str]:
    """The argument list that runs PIECE's script from the reviewed copy TRUSTED on TREE, with PIECE's own
    arguments, under this interpreter (never a `python3` found on the package's PATH)."""
    argv = light_argv(piece)
    script = piece_script(package, piece)
    args = argv[argv.index(next(word for word in argv[1:] if not word.startswith("-"))) + 1:]
    return [sys.executable, "-I", "-c", TRUSTED_RUNNER, str(tree), str(trusted / script[len(TRUSTED_FOLDER):]),
            str(tree / script), *args]


def make_plan(repo: Path, files: list[str], guard_executed: bool, exists=None, trusted_files: list[str] | None = None,
              sha: str | None = None, read=None, trusted: Path | None = None) -> Plan:
    """What to lint for FILES. With GUARD_EXECUTED (the hook), a package whose check code is not the reviewed code
    (untrusted_check_code(): TRUSTED_FILES, default FILES, the hook passes every path changed since trust_base(),
    change it, or commit SHA holds a symlink or a node_modules at it, or it loads such a module) is not linted: the
    hook never runs code a push controls. TRUSTED: the hook's reviewed copy of scripts/cmux-next, which still runs
    such a package's declared source checks, from that copy, when every reason is a change under scripts/cmux-next/
    (trusted_pieces())."""
    exists = exists or (lambda rel: (repo / rel).is_file())
    read = read or (lambda rel: (repo / rel).read_text(encoding="utf-8"))
    trusted_files = files if trusted_files is None else trusted_files
    plan = Plan(trusted=trusted)
    for package in SCRIPT_PACKAGES:
        if not exists(f"{package.directory}/package.json"):
            continue
        triggered = any(under(f, package.triggers) for f in files)
        # No trigger: only the pieces that declare an input the change touches (#34046), run alone.
        pieces = [] if triggered else input_pieces(repo, package, files, read)
        if not triggered and not pieces:
            continue
        # Lone python3 source-check pieces never invoke bun/node/vite/oxlint or JS/TS modules; they only run reviewed
        # scripts under scripts/ (guarded by executed_changes, executed_symlinks, tracked_node_modules, and
        # refuse_escapes). Skipping the JS/TS module-closure walk avoids scanning 1,500+ webviews modules on
        # Swift-only pushes and avoids falsely refusing Python pieces over dynamic JS imports in webviews.
        python_pieces_only = (
            not triggered
            and bool(pieces)
            and all(
                (argv := light_argv(piece)) is not None
                and argv[0] == "python3"
                and light_script(package, argv)
                for piece in pieces
            )
        )
        # The same trust checks hold for both: check code changed since the reviewed base (an earlier push of the
        # branch included), reached through a symlink or a tracked node_modules, or loaded as a module.
        risky = (untrusted_check_code(repo, package, trusted_files, sha, read,
                                      include_js_sources=not python_pieces_only)
                 if guard_executed else [])
        if risky:
            plan.untrusted.append((package.directory, risky))
            run, skipped = trusted_pieces(repo, package, files, risky, trusted, read)
            if run:
                plan.trusted_pieces[package.directory] = run
            if skipped:
                plan.trusted_skipped[package.directory] = skipped
        elif pieces:
            plan.script_pieces[package.directory] = pieces
        else:
            plan.script_packages.append(package)
    for package in ESLINT_PACKAGES:
        if not exists(f"{package.directory}/package.json"):
            continue
        targets = [f for f in files if f.startswith(f"{package.directory}/") and f.endswith(ESLINT_EXTENSIONS)
                   and exists(f)]
        if not targets:
            continue
        risky = eslint_executed_changes(package, trusted_files) if guard_executed else []
        if guard_executed and sha:
            risky += [f"{path} (a symlink)" for path in
                      executed_symlinks(repo, sha, package.executed, (), package_directories(package))]
            risky += [f"{path} (a tracked node_modules)" for path in
                      tracked_node_modules(repo, sha, package_directories(package)) if path not in risky]
        if risky:
            plan.untrusted.append((package.directory, risky))
        else:
            plan.eslint_files[package.directory] = targets
    return plan


def script_chain(scripts: dict, script: str) -> list[str]:
    """The `&&` pieces of SCRIPT in a package.json's SCRIPTS. webviews' `check` runs its `check:pieces` chain
    through run-check-pieces.py; the pieces are the list."""
    body = scripts.get(f"{script}:pieces") or scripts.get(script)
    if not isinstance(body, str):
        return []
    return [piece.strip() for piece in body.split("&&") if piece.strip()]


def check_pieces(repo: Path, package: ScriptPackage, script: str, read=None) -> list[str]:
    read = read or (lambda rel: (repo / rel).read_text(encoding="utf-8"))
    return script_chain(json.loads(read(f"{package.directory}/package.json")).get("scripts", {}), script)


def package_scripts(repo: Path, package: ScriptPackage, read=None) -> dict[str, str]:
    read = read or (lambda rel: (repo / rel).read_text(encoding="utf-8"))
    try:
        scripts = json.loads(read(f"{package.directory}/package.json")).get("scripts", {})
    except (OSError, ValueError, SystemExit):
        return {}
    return scripts if isinstance(scripts, dict) else {}


def light_argv(piece: str) -> list[str] | None:
    """PIECE as an argument list, or None when it holds anything a shell would read as more than one plain
    command (`;`, `|`, `&`, `$`, backticks, redirections, globs, quotes, escapes, newlines). An allowlisted piece
    runs as this list with no shell, so nothing after its leading words can start another command."""
    if any(ch in SHELL_SYNTAX for ch in piece):
        return None
    try:
        return shlex.split(piece)
    except ValueError:
        return None


def light_script(package: ScriptPackage, argv: list[str]) -> bool:
    """ARGV runs a source-check script: `python3 [-I] PATH.py ARGS` or `bun PATH.ts ARGS`, PATH (relative to the
    package) inside a `scripts/` folder, and a path the hook refuses to lint when a push changes it: the same
    executed_changes() test the hook applies, so a script under the package's src/, test/ or tests/ (which a push
    may change and still be linted) is never light (review of bead8b5: `bun src/scripts/evil.ts`)."""
    tool = LIGHT_SCRIPT_TOOLS.get(argv[0]) if argv else None
    if tool is None:
        return False
    suffix, flags = tool
    rest = argv[1:]
    while rest and rest[0] in flags:
        rest = rest[1:]
    if not rest or rest[0].startswith("-") or not rest[0].endswith(suffix):
        return False
    if rest[0].startswith("/"):
        return False
    path = posixpath.normpath(posixpath.join(package.directory, rest[0]))
    return (not path.startswith("../") and "scripts" in path.split("/")[:-1]
            and executed_changes(package, [path]) == [path])


def is_light(piece: str, package: ScriptPackage) -> bool:
    """PIECE is on the allowlist a host that runs no heavy checks runs, as one plain command: an exact
    LIGHT_COMMANDS list or a guarded source-check script (light_script)."""
    argv = light_argv(piece)
    if not argv:
        return False
    return tuple(argv) in LIGHT_COMMANDS or light_script(package, argv)


def light_leaves(package: ScriptPackage, pieces: list[str], scripts: dict[str, str],
                 depth: int = 0) -> tuple[list[str], list[str]]:
    """(the allowlisted commands PIECES come to, the rest): `bun run NAME` is replaced by NAME's own pieces
    (`NAME:pieces` when it has one); an unknown or too deep NAME is in the rest, whole."""
    light, rest = [], []
    for piece in pieces:
        words = piece.split()
        if tuple(words[:2]) == SCRIPT_RUNNER and len(words) == 3:
            # A NAME run through run-check-pieces.py (webviews' `check`) is resolved to its `NAME:pieces` chain,
            # as check_pieces() does, never run whole as one opaque runner command.
            body = scripts.get(f"{words[2]}:pieces") or scripts.get(words[2])
            if isinstance(body, str) and depth < MAX_SCRIPT_DEPTH:
                inner = light_leaves(package, [p.strip() for p in body.split("&&") if p.strip()], scripts, depth + 1)
                light += inner[0]
                rest += inner[1]
                continue
        (light if is_light(piece, package) else rest).append(piece)
    return light, rest


def light_pieces(repo: Path, package: ScriptPackage, script: str, mode: str, read=None) -> list[str]:
    """The allowlisted commands package SCRIPT comes to, saying which pieces this host leaves to CI."""
    light, rest = light_leaves(package, check_pieces(repo, package, script, read), package_scripts(repo, package, read))
    if rest:
        print(f"{mode}: {package.directory}: not run on this host ({LOCAL_HEAVY_ENV}=0): {', '.join(rest)}. "
              "CI's `web lint` job and the pull request's fast gates run them; to run them before the push, "
              f"use a build box: cmux-ci test -- bash -c 'cd {package.directory} && bun install --frozen-lockfile "
              f"&& bun run {script}'.", file=sys.stderr)
    return light


def local_heavy_checks(mode: str = "web lint") -> bool:
    """False when the host said it runs no heavy piece (CMUX_LOCAL_HEAVY_CHECKS=0), unless it also set
    CMUX_LOCAL_HEAVY_WHEN_FREE_GB and free_memory_heavy() lets it. CI always runs every piece: a runner that inherits
    the host setting still runs the full type-aware check. "1" (true/yes/on) runs them whatever the memory. Unset:
    only with free memory for the type-aware lint's peak (HEAVY_PEAK_GIB) and one such push per host (HEAVY_LOCK):
    a push whose shell never set the variable ran tsgolint at 5.8 GB on a 16 GB Mac already deep in swap, and the
    Mac reset (2026-12-13). Where free memory cannot be read it runs, as before."""
    if in_ci():
        return True
    value = os.environ.get(LOCAL_HEAVY_ENV, "").strip().lower()
    if value in ("0", "false", "no", "off", "skip"):
        return free_memory_heavy(mode)
    if value:
        return True
    return free_memory_heavy(mode, default_floor=HEAVY_PEAK_GIB)


def cgroup_headroom_gib(proc_cgroup: str = "/proc/self/cgroup", root: str = "/sys/fs/cgroup") -> float | None:
    """The least memory.max - memory.current over this process's cgroup v2 and its parents, in GiB; None when no
    level sets a limit (or there is no cgroup v2). An acpmux session runs in a slice capped at 16 GiB on a 64 GiB
    lane VM: MemAvailable said 56 GiB while the slice's OOM killer stopped tsgolint at 5.6 GiB (2026-11-28,
    receipt 2fbf846289c: web lint red twice on a push with no web file)."""
    try:
        line = next((ln for ln in Path(proc_cgroup).read_text().splitlines() if ln.startswith("0::")), None)
    except OSError:
        return None
    if line is None:
        return None
    best = None
    top = Path(root)
    level = top / line[3:].strip().lstrip("/")
    while True:
        try:
            limit = (level / "memory.max").read_text().strip()
            if limit != "max":
                room = (int(limit) - int((level / "memory.current").read_text().strip())) / (1024 ** 3)
                best = room if best is None else min(best, room)
        except (OSError, ValueError):
            pass
        if level == top or top not in level.parents:
            break
        level = level.parent
    return None if best is None else max(0.0, best)


def vm_stat_text() -> str:
    """vm_stat's output on macOS, or "" (no vm_stat, or it failed)."""
    if sys.platform != "darwin":
        return ""
    try:
        return subprocess.run(["vm_stat"], capture_output=True, text=True, timeout=5).stdout
    except (OSError, subprocess.SubprocessError):
        return ""


def vm_stat_available_gib(text: str) -> float | None:
    """Free memory on macOS in GiB from vm_stat's output: free, inactive and speculative pages (what the kernel hands
    out before it compresses or swaps), times its page size; None when the text is not vm_stat's."""
    size = re.search(r"page size of (\d+) bytes", text)
    if not size:
        return None
    pages = 0
    for name in ("free", "inactive", "speculative"):
        found = re.search(rf"^Pages {name}:\s+(\d+)\.", text, re.M)
        if not found:
            return None
        pages += int(found.group(1))
    return pages * int(size.group(1)) / (1024 ** 3)


def sysctl_text(name: str) -> str:
    """`sysctl -n NAME` on macOS, or "" (not macOS, no sysctl, or it failed)."""
    if sys.platform != "darwin":
        return ""
    try:
        return subprocess.run(["sysctl", "-n", name], capture_output=True, text=True, timeout=5).stdout.strip()
    except (OSError, subprocess.SubprocessError):
        return ""


def swap_used_gib(text: str) -> float | None:
    """Swap in use in GiB from `sysctl vm.swapusage` ("total = ...M  used = 6144.00M  free = ...M"), or None."""
    found = re.search(r"used = ([0-9.]+)([KMG])", text)
    if not found:
        return None
    return float(found.group(1)) / {"K": 1024 ** 2, "M": 1024, "G": 1}[found.group(2)]


def mac_memory_pressure() -> str:
    """Why this Mac has no room for the type-aware lint even when vm_stat shows free pages ("" when it has, or
    nothing can be read): swap in use at HEAVY_SWAP_MAX_GIB or more, or a kernel memory pressure level other than
    normal (1; 2 is warn, 4 critical)."""
    swap = swap_used_gib(sysctl_text("vm.swapusage"))
    if swap is not None and swap >= HEAVY_SWAP_MAX_GIB:
        return f"swap in use {swap:.1f} GiB is at or over {HEAVY_SWAP_MAX_GIB:g} GiB"
    level = sysctl_text("kern.memorystatus_vm_pressure_level")
    if level.isdigit() and int(level) != 1:
        return f"memory pressure is {({2: 'warn', 4: 'critical'}).get(int(level), level)}, not normal"
    return ""


def available_gib(meminfo: str = "/proc/meminfo", cgroup: bool = True) -> float | None:
    """MemAvailable in GiB, or the cgroup's headroom when that is less (cgroup_headroom_gib()); where there is no
    /proc/meminfo, macOS's vm_stat (vm_stat_available_gib()); None where none can be read."""
    free = None
    try:
        with open(meminfo) as handle:
            for line in handle:
                if line.startswith("MemAvailable:"):
                    free = int(line.split()[1]) / (1024 * 1024)
                    break
    except (OSError, ValueError, IndexError):
        free = None
    if free is None:
        free = vm_stat_available_gib(vm_stat_text())
    room = cgroup_headroom_gib() if cgroup else None
    if room is None:
        return free
    return room if free is None else min(free, room)


def memory_caps(proc_cgroup: str = "/proc/self/cgroup", root: str = "/sys/fs/cgroup") -> list[tuple[str, int]]:
    """Every cgroup v2 level over this process's cgroup and its parents that sets memory.max, outermost first, with
    that limit in bytes: each is a kill domain every process under it shares. An acpmux background task has two, its
    own scope (2.7 GiB) inside the session's tasks slice (7.3 GiB, 2026-11-30), so two tasks share the outer one."""
    try:
        line = next((ln for ln in Path(proc_cgroup).read_text().splitlines() if ln.startswith("0::")), None)
    except OSError:
        return []
    if line is None:
        return []
    caps = []
    top = Path(root)
    level = top / line[3:].strip().lstrip("/")
    while True:
        try:
            limit = (level / "memory.max").read_text().strip()
            if limit != "max":
                caps.append((str(level.relative_to(top)), int(limit)))
        except (OSError, ValueError):
            pass
        if level == top or top not in level.parents:
            break
        level = level.parent
    return caps[::-1]


def memory_cap(proc_cgroup: str = "/proc/self/cgroup", root: str = "/sys/fs/cgroup") -> tuple[str, int] | None:
    """The memory_caps() level with the least limit, or None when no level sets one."""
    caps = memory_caps(proc_cgroup, root)
    return min(caps, key=lambda cap: cap[1]) if caps else None


# The fast gates run their lanes side by side (cmux_next_fast_gates.py's run_gate_batch): web lint and the webviews
# checks each sized their weighty checks alone, from the headroom each saw when it started, so in a 7.3 GiB acpmux
# tasks slice web lint's tsgolint (6.2 GB) ran beside the webviews type check's tsgolint and the bundle matrix's
# esbuild, and the slice's OOM killer stopped them, on the merge and again on the base (2026-11-30, #68407's push:
# 7 tsgolint, 2 esbuild kills in 20 min). Two caps that each fit sum past the one they share (hq handbook
# an-agent-shares-its-memory-cap-with-what-it-starts). Every weighty check under one cgroup limit, from any gate
# process, now takes one of each limit's pool_slots() first: flock'd files keyed by the limiting cgroup, released by
# the kernel when the holder exits however it exits.
HEAVY_POOL_DIR_ENV = "CMUX_HEAVY_POOL_DIR"


# A host with no cgroup limit (macOS minis, where /proc/meminfo is absent too) had no pool and no memory bound:
# heavy_slots() went by cores alone, so a 16 GiB Mac ran a lane's `vp lint` and `vp check` side by side, two
# tsgolint at 6 GB each, and swap (on the same APFS container as the data volume) took free disk from 17 to 8 GiB in
# 60 s, a 4-to-29 GiB swing. Outside CI such a host pools on its physical memory, one pool per host.
HOST_POOL = "host"


def host_memory_bytes() -> int | None:
    """Physical memory in bytes, or None where sysconf can't say."""
    try:
        return int(os.sysconf("SC_PAGE_SIZE")) * int(os.sysconf("SC_PHYS_PAGES"))
    except (ValueError, OSError, AttributeError):
        return None


def pool_caps() -> list[tuple[str, int]]:
    """The limits a weighty check takes a slot of: memory_caps(), or outside CI with no cgroup limit, the host's
    physical memory (HOST_POOL)."""
    caps = memory_caps()
    if caps or in_ci():
        return caps
    memory = host_memory_bytes()
    return [(HOST_POOL, memory)] if memory else []


def pool_directory(where: str) -> Path:
    """The slot files of WHERE's pool. The host pool is under /tmp, never TMPDIR: each lane on a Mac has its own
    TMPDIR, and a pool under it bounds that lane alone."""
    base = os.environ.get(HEAVY_POOL_DIR_ENV) or ("/tmp" if where == HOST_POOL else tempfile.gettempdir())
    return Path(base) / f"cmux-heavy-pool-{os.getuid()}" / hashlib.sha1(where.encode()).hexdigest()[:16]


def pool_slots(limit_bytes: int) -> int:
    """How many weighty checks run at once under a cgroup limit of LIMIT_BYTES, across every process: one per
    HEAVY_PEAK_GIB of the limit and one per two cores, at least one."""
    return max(1, min(usable_cores() // 2, int(limit_bytes / 1024 ** 3 // HEAVY_PEAK_GIB)))


@contextlib.contextmanager
def heavy_pool_slot(what: str = "", cap: tuple[str, int] | None | bool = True, poll: float = 0.5):
    """Hold one slot (pool_slots()) of every cgroup limit over this process (memory_caps(), outermost first, so two
    holders never wait on each other in opposite orders) for the with-block; CAP names one limit instead, None none.
    With no limit there is no pool and it holds nothing."""
    caps = pool_caps() if cap is True else [cap] if cap else []
    with contextlib.ExitStack() as stack:
        for one in caps:
            stack.enter_context(one_pool_slot(what, one, poll))
        yield


@contextlib.contextmanager
def one_pool_slot(what: str, cap: tuple[str, int], poll: float):
    """One of CAP's pool_slots(): flock'd files keyed by the cgroup, released by the kernel when the holder exits
    however it exits. Says once when it waits."""
    where, limit = cap
    slots = pool_slots(limit)
    directory = pool_directory(where)
    directory.mkdir(parents=True, exist_ok=True)
    said = False
    while True:
        for slot in range(slots):
            handle = open(directory / f"slot-{slot}", "a")
            try:
                fcntl.flock(handle, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except OSError:
                handle.close()
                continue
            try:
                yield
            finally:
                handle.close()
            return
        if not said:
            print(f"heavy pool: {what or 'a weighty check'} waits for one of {slots} slot(s) of {where}'s "
                  f"{limit / 1024 ** 3:.1f} GiB limit (another gate's check holds it)", file=sys.stderr, flush=True)
            said = True
        time.sleep(poll)


# A tool that died of a signal (the cgroup's OOM killer, a timeout) prints no finding, only how it died, and that text
# differs between two runs (paths, pids, which worker died), so the base comparison charged it as "1 finding(s) this
# change adds" (#68407's push, 2026-11-30: `Error running tsgolint: "exit status: exit status: 1"`, `signal:
# 'SIGKILL'`, esbuild's `The service was stopped: EPIPE`). Such a red runs again alone once; a second crash is an
# infra error, named as one, never this change's finding.
TOOL_CRASH = re.compile(
    r"Linting could not start|signal: '?SIGKILL'?|^Killed\b|The service was stopped: EPIPE"
    r"|exit status: signal: killed|JavaScript heap out of memory|fatal error: runtime: out of memory",
    re.MULTILINE)


def tool_crashed(output: str) -> bool:
    return bool(TOOL_CRASH.search(output or ""))


def oom_kills(vmstat: str = "/proc/vmstat") -> int | None:
    """The kernel's OOM kill count (memory cgroup kills included), or None where it can't be read."""
    try:
        with open(vmstat) as handle:
            for line in handle:
                if line.startswith("oom_kill "):
                    return int(line.split()[1])
    except (OSError, ValueError, IndexError):
        return None
    return None


OOM_KILLS_AT_START = oom_kills()


def crash_note(what: str) -> str:
    """One line: WHAT was killed twice, how many OOM kills the kernel counted since this process started, and the
    cgroup limit it ran under: an infra error, not a finding of the change."""
    now = oom_kills()
    kills = (f"{now - OOM_KILLS_AT_START} OOM kill(s) on this host since the gate started"
             if now is not None and OOM_KILLS_AT_START is not None else "OOM kills unknown")
    cap = memory_cap()
    limit = f"cgroup {cap[0]} capped at {cap[1] / 1024 ** 3:.1f} GiB" if cap else "no cgroup memory limit"
    return (f"{what} was killed twice, alone the second time ({kills}; {limit}): an infra error, likely out of "
            "memory, not a finding of this change; free memory or rerun the gate")


def free_memory_heavy(mode: str, meminfo: str = "/proc/meminfo", default_floor: float | None = None) -> bool:
    """True when CMUX_LOCAL_HEAVY_WHEN_FREE_GB (else DEFAULT_FLOOR, the unset default's) names a floor this host's
    free memory meets and no other push on the host holds HEAVY_LOCK; this process then holds it until it exits.
    With DEFAULT_FLOOR, memory that cannot be read does not stop it. Says which way it went, either way."""
    global _heavy_lock
    if _heavy_lock is not None:
        return True
    raw = os.environ.get(LOCAL_HEAVY_FREE_ENV, "").strip()
    if not raw and default_floor is None:
        return False
    try:
        floor = float(raw) if raw else default_floor
    except ValueError:
        print(f"{mode}: {LOCAL_HEAVY_FREE_ENV}={raw!r} is not a number of GiB; type check left to CI.", file=sys.stderr)
        return False
    free = available_gib(meminfo)
    # Unread memory stops only a floor the host named; the unset default (not raw) runs, as before.
    if (free is None and raw) or (free is not None and free < floor):
        shown = "unknown" if free is None else f"{free:.1f} GiB"
        print(f"{mode}: free memory {shown} is under {floor:g} GiB; the type check and Oxlint are left to CI.",
              file=sys.stderr)
        return False
    pressure = mac_memory_pressure()
    if pressure:
        print(f"{mode}: {pressure}; the type check and Oxlint are left to CI.", file=sys.stderr)
        return False
    path = Path(os.environ.get("XDG_RUNTIME_DIR") or tempfile.gettempdir()) / HEAVY_LOCK
    try:
        handle = open(path, "a")
        fcntl.flock(handle, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except OSError:
        print(f"{mode}: another push on this host is running the type check; this one leaves it to CI.",
              file=sys.stderr)
        return False
    _heavy_lock = handle
    shown = "free memory unknown" if free is None else f"{free:.1f} GiB free"
    print(f"{mode}: {shown} (floor {floor:g}): running the type check and Oxlint here.", file=sys.stderr)
    return True


def in_ci() -> bool:
    return os.environ.get("GITHUB_ACTIONS") == "true" or os.environ.get("CI", "").lower() in ("1", "true")


def usable_cores() -> int:
    """The cores this process may run on (its affinity, which a VM, cgroup or taskset narrows), at least one."""
    cores = len(os.sched_getaffinity(0)) if hasattr(os, "sched_getaffinity") else (os.cpu_count() or 2)
    return max(1, cores)


def capped_env(env: dict[str, str] | None) -> dict[str, str]:
    """ENV outside CI: half the cores (at most 8) for Go, a soft Go heap goal, a capped Node heap. A value the
    caller already set is kept."""
    env = dict(os.environ if env is None else env)
    env.setdefault("GOMAXPROCS", str(max(1, min(8, usable_cores() // 2))))
    env.setdefault("GOMEMLIMIT", HEAVY_GOMEMLIMIT)
    node = env.get("NODE_OPTIONS", "")
    if "--max-old-space-size" not in node:
        env["NODE_OPTIONS"] = f"{node} --max-old-space-size={HEAVY_NODE_HEAP_MB}".strip()
    return env


# Bun's preload flags that take a path. In BUN_OPTIONS, Bun reads `--preload PATH` (a space, not `=`) as a script
# path, so every `bun install` failed with 'Script not found "install"' and the pre-push lint stopped every push
# (a shell profile that adds a Claude Code preload, 2026-11-07). The `--flag=PATH` form means the same and installs.
BUN_PATH_FLAGS = {"--preload": "--preload", "--require": "--require", "--import": "--import", "-r": "--preload"}


def bun_options_joined(value: str) -> str:
    """BUN_OPTIONS with each path-taking preload flag joined to its path (`--preload=PATH`), the rest as given."""
    words = value.split()
    joined: list[str] = []
    index = 0
    while index < len(words):
        flag = BUN_PATH_FLAGS.get(words[index])
        if flag and index + 1 < len(words) and not words[index + 1].startswith("-"):
            joined.append(f"{flag}={words[index + 1]}")
            index += 2
        else:
            joined.append(words[index])
            index += 1
    return " ".join(joined)


def spawn(command: list[str] | str, cwd: Path, env: dict[str, str] | None):
    """The one way this script starts a tool (git aside): installs, builds and checks alike. Outside CI it runs
    under `nice` with capped_env, so no path spawns an uncapped type check or build. A BUN_OPTIONS preload is
    joined to its path (bun_options_joined), so the person's Bun preload never breaks `bun install`."""
    env = dict(os.environ if env is None else env)
    if env.get("BUN_OPTIONS"):
        env["BUN_OPTIONS"] = bun_options_joined(env["BUN_OPTIONS"])
    if not in_ci():
        env = capped_env(env)
        nice = shutil.which("nice")
        if nice:
            # A shell string runs as `nice sh -c STRING`: the shell itself is niced, so a leading VAR=value and every
            # command of a compound string keep their meaning and inherit the priority.
            argv = ["/bin/sh", "-c", command] if isinstance(command, str) else list(command)
            return subprocess.run([nice, "-n", str(HEAVY_NICE), *argv], cwd=cwd, env=env, text=True,
                                  capture_output=True)
    return subprocess.run(command, cwd=cwd, env=env, text=True, capture_output=True,
                          shell=isinstance(command, str))


def package_env(repo: Path, directory: str) -> dict[str, str]:
    # A hook's GIT_DIR names the checkout's repository; a check run in a lint tree must see that tree.
    env = {k: v for k, v in os.environ.items() if k not in ("GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE")}
    env["PATH"] = f"{repo / directory / 'node_modules' / '.bin'}{os.pathsep}{env.get('PATH', '')}"
    return env


def run_leaving_no_lockfile(command: list[str], cwd: Path, env: dict[str, str] | None = None):
    """Run `command`; remove a bun.lock it wrote where there was none (bun writes one when it migrates a
    package-lock.json, even with --no-save), so a lint leaves the checkout as it found it."""
    lock = cwd / "bun.lock"
    had_lock = lock.exists()
    try:
        return spawn(command, cwd, env)
    finally:
        if not had_lock:
            lock.unlink(missing_ok=True)


@dataclass(frozen=True)
class TreeState:
    """What the tree a run happens in holds before it starts: setup_steps() reads it, so a --dry-run plans the run's
    own tree. in_place_state() reads a real tree; lint_tree_state() predicts the fresh worktree tree_of() makes."""

    locked: Callable[[str], bool]  # the area has a bun.lock
    has_modules: Callable[[str], bool]  # the area has node_modules (its own, or the checkout's linked in)
    build_current: Callable[[LocalBuild], bool]  # the local build's output was built from its current inputs
    installed: Callable[[str, LocalBuild], str | None]  # the build digest the area's node_modules copy came from


def in_place_state(repo: Path) -> TreeState:
    return TreeState(locked=lambda d: (repo / d / "bun.lock").is_file(),
                     has_modules=lambda d: (repo / d / "node_modules").is_dir(),
                     build_current=lambda build: build_current(repo, build),
                     installed=lambda d, build: read_stamp(installed_stamp(repo, d, build)))


def lint_tree_state(exists, shared: set[str]) -> TreeState:
    """The fresh worktree of a commit (EXISTS: its files): no build output (dist/ is never committed), and
    node_modules only where tree_of() links the checkout's in (SHARED); a linked copy is never one a build installs
    into (tree_of() does not link a package with local builds on a host that builds)."""
    return TreeState(locked=lambda d: exists(f"{d}/bun.lock"), has_modules=lambda d: d in shared,
                     build_current=lambda build: False, installed=lambda d, build: None)


def deps_command(repo: Path, directory: str, force: bool = False, state: TreeState | None = None) -> list[str] | None:
    """The `bun install` ensure_deps runs for DIRECTORY, or None when it runs none: a package with no lockfile keeps
    the node_modules it has (unless FORCE). `bun` stays a bare name when bun is not on PATH (ensure_deps reports it)."""
    state = state or in_place_state(repo)
    locked = state.locked(directory)
    if not locked and not force and state.has_modules(directory):
        return None
    command = ["install", "--frozen-lockfile", "--silent"] if locked else ["install", "--silent", "--no-save"]
    return [shutil.which("bun") or "bun", *command]


@contextlib.contextmanager
def phase(name: str):
    """With PHASES on: `web-lint: NAME: started` now and `web-lint: NAME: N.Ns` when it ends, flushed."""
    if not PHASES:
        yield
        return
    print(f"web-lint: {name}: started", file=sys.stderr, flush=True)
    started = time.monotonic()
    try:
        yield
    finally:
        print(f"web-lint: {name}: {time.monotonic() - started:.1f}s", file=sys.stderr, flush=True)


def ensure_deps(repo: Path, directory: str, force: bool = False) -> Result | None:
    """Install the package's pinned dependencies (fast when they are current), with deps_command's command."""
    command = deps_command(repo, directory, force)
    if command is None:
        return None
    if shutil.which(command[0]) is None:  # a relative PATH entry (node_modules/.bin/bun) is a real bun
        return Result(directory, "bun install", 127, f"{NO_BUN}; install bun 1.4 to run the web lint.", 0)
    started = time.monotonic()
    with phase(f"{directory}: bun install"):
        result = run_leaving_no_lockfile(command, repo / directory)
    if result.returncode == 0:
        return None
    return Result(directory, f"bun {' '.join(c for c in command[1:] if c != '--silent')}", result.returncode,
                  result.stdout + result.stderr, time.monotonic() - started)


def build_digest(repo: Path, build: LocalBuild) -> str:
    """A hash of the build's inputs: their paths and contents."""
    root = repo / build.directory
    digest = hashlib.sha256()
    for item in build.inputs:
        path = root / item
        if path.is_dir():
            base_rel = path.relative_to(root).as_posix()
            init_prefix = "" if base_rel == "." else f"{base_rel}/"
            found: list[tuple[str, str]] = []
            stack = [(os.fspath(path), init_prefix)]
            while stack:
                cur, prefix = stack.pop()
                try:
                    with os.scandir(cur) as it:
                        for entry in it:
                            try:
                                if entry.is_dir(follow_symlinks=False):
                                    stack.append((entry.path, f"{prefix}{entry.name}/"))
                                elif entry.is_file(follow_symlinks=True):
                                    found.append((f"{prefix}{entry.name}", entry.path))
                            except OSError:
                                pass
                except OSError:
                    pass
            found.sort(key=lambda pair: pair[0].split("/"))
            for rel, full_path in found:
                with open(full_path, "rb") as fh:
                    digest.update(rel.encode() + b"\0" + fh.read() + b"\0")
        elif path.is_file():
            digest.update(path.relative_to(root).as_posix().encode() + b"\0" + path.read_bytes() + b"\0")
    return digest.hexdigest()


def read_stamp(path: Path) -> str | None:
    return path.read_text(encoding="utf-8").strip() if path.is_file() else None


def installed_stamp(repo: Path, directory: str, build: LocalBuild) -> Path:
    return repo / directory / "node_modules" / INSTALLED_STAMPS / build.name


def build_commands() -> list[list[str]]:
    """The commands ensure_build runs for a local build that is not current: npm's, else bun's; [] without either."""
    npm, bun = shutil.which("npm"), shutil.which("bun")
    if npm:  # what CI runs (cmux-tui.yml, "Build TypeScript SDK")
        return [[npm, "ci", "--no-audit", "--no-fund"], [npm, "run", "build"]]
    if bun:  # tsc's node shebang runs on bun
        return [[bun, "install", "--silent", "--no-save"], [bun, "run", "--bun", "build"]]
    return []


def build_current(repo: Path, build: LocalBuild) -> bool:
    return read_stamp(repo / build.directory / build.output / BUILD_STAMP) == build_digest(repo, build)


def setup_steps(repo: Path, plan: Plan, state: TreeState | None = None) -> list[tuple]:
    """run()-shaped (area, argv) steps prepare_builds() and install() will spawn for PLAN on a host that runs heavy
    checks, in their order, from the same deps_command() and build_commands(), for the tree STATE describes (default:
    REPO as it is): builds that are not current, then each area's install (forced where its copy of a build is
    stale)."""
    state = state or in_place_state(repo)
    steps, digests = [], {}
    for package in plan.script_packages:
        for build in package.builds:
            if build in digests:
                continue
            digests[build] = build_digest(repo, build)
            if not state.build_current(build):
                commands = build_commands()
                if not commands:  # ensure_build() fails here and the run stops: nothing after it runs
                    return [(build.directory, f"{NO_BUILD_TOOL}: refused, no check runs")]
                steps += [(build.directory, step) for step in commands]
    for directory in [p.directory for p in plan.script_packages] + list(plan.eslint_files):
        package = next((p for p in plan.script_packages if p.directory == directory), None)
        stale = package is not None and any(state.installed(directory, build) != digests[build]
                                            for build in package.builds)
        command = deps_command(repo, directory, force=stale, state=state)
        if command and shutil.which(command[0]) is None:  # ensure_deps() refuses it and the run stops after setup
            steps.append((directory, f"{NO_BUN}: refused, no check runs"))
        elif command:
            steps.append((directory, command))
    return steps


NO_BUILD_TOOL = "neither npm nor bun is on PATH"
NO_BUN = "bun is not on PATH"


def ensure_build(repo: Path, build: LocalBuild, dependents: list[str]) -> tuple[str | None, Result | None]:
    """Install and build `build` unless its output was built from the same inputs; returns (the digest of
    its inputs, failure). A failure is one Result that names the build and the checks it holds back."""
    root = repo / build.directory
    stamp = root / build.output / BUILD_STAMP
    digest = build_digest(repo, build)
    if build_current(repo, build):  # setup_steps() asks the same
        return digest, None
    held = f"Not checked until this builds: {', '.join(dependents)} (it imports {build.name} from this build)."
    steps = build_commands()
    if not steps:
        return None, Result(build.directory, "npm ci && npm run build", 127,
                             f"{NO_BUILD_TOOL}, so {build.directory} can't be built.\n{held}", 0)
    stamp.unlink(missing_ok=True)
    started = time.monotonic()
    env = package_env(repo, build.directory)
    for step in steps:  # spawn() nices and caps them outside CI: the build is tsc
        with phase(f"{build.directory}: {' '.join([Path(step[0]).name, *step[1:]])}"):
            result = run_leaving_no_lockfile(step, root, env)
        if result.returncode != 0:
            shown = " ".join([Path(step[0]).name, *(c for c in step[1:] if c != "--silent")])
            return None, Result(build.directory, f"{shown} (the {build.name} bindings)", result.returncode,
                                 f"{result.stdout}{result.stderr}\n{held}", time.monotonic() - started)
    stamp.parent.mkdir(parents=True, exist_ok=True)
    stamp.write_text(digest + "\n", encoding="utf-8")
    return digest, None


def prepare_builds(repo: Path, packages: list[ScriptPackage]) -> tuple[dict[str, dict[LocalBuild, str]], list[Result]]:
    """Build each local package the planned packages import; returns, per package to reinstall, the builds
    whose node_modules copy did not come from the current build (with that build's digest), and the failures."""
    builds: dict[LocalBuild, list[str]] = {}
    for package in packages:
        for build in package.builds:
            builds.setdefault(build, []).append(package.directory)
    digests, failures = {}, []
    for build, dependents in builds.items():
        digest, failure = ensure_build(repo, build, dependents)
        if failure:
            failures.append(failure)
        else:
            digests[build] = digest
    # bun copies a file: dependency into node_modules at install time, so a new build needs a new install;
    # a copy is current only when an install from this exact build succeeded.
    stale: dict[str, dict[LocalBuild, str]] = {}
    for package in packages:
        for build in package.builds:
            if build in digests and read_stamp(installed_stamp(repo, package.directory, build)) != digests[build]:
                stale.setdefault(package.directory, {})[build] = digests[build]
    return stale, failures


def install(repo: Path, directory: str, stale: dict[LocalBuild, str] | None) -> Result | None:
    """ensure_deps, forced when the package's copy of a local build is stale; that copy's stamp is
    cleared first and written back only once the install succeeds."""
    for build in stale or {}:
        installed_stamp(repo, directory, build).unlink(missing_ok=True)
    failure = ensure_deps(repo, directory, force=bool(stale))
    if failure is None:
        for build, digest in (stale or {}).items():
            path = installed_stamp(repo, directory, build)
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(digest + "\n", encoding="utf-8")
    return failure


def run(label: str, command: list[str] | str, cwd: Path, env: dict[str, str], shown: str | None = None) -> Result:
    if shown is None:
        shown = command if isinstance(command, str) else " ".join(command)
    started = time.monotonic()
    with phase(f"{label}: {shown}"):
        result = spawn(command, cwd, env)
    return Result(label, shown, result.returncode, result.stdout + result.stderr, time.monotonic() - started)


def eslint_command(repo: Path, directory: str, files: list[str], fix: bool, cache: bool = True) -> list[str]:
    relative = [f[len(directory) + 1:] for f in files]
    command = [str(repo / directory / "node_modules" / ".bin" / "eslint"), "--quiet", "--no-warn-ignored"]
    if cache:  # keyed by absolute path: a lint tree's random path would only miss and prune the checkout's
        command += ["--cache", "--cache-location", "node_modules/.cache/eslint-web-lint/"]
    if fix:
        command.append("--fix")
    return command + relative


def light_plan(repo: Path, plan: Plan, mode: str, has_modules=None) -> Plan:
    """PLAN for a host that runs no heavy check: no package is installed or built, so one with no node_modules yet
    (HAS_MODULES(directory), default: in REPO) is dropped with a note (CI checks it), and a package's local builds
    are skipped, said once."""
    has_modules = has_modules or (lambda directory: (repo / directory / "node_modules").is_dir())
    # Source checks need no node_modules.
    kept = Plan(untrusted=plan.untrusted, script_pieces=plan.script_pieces, trusted_pieces=plan.trusted_pieces,
                trusted_skipped=plan.trusted_skipped, trusted=plan.trusted)
    ci = f"CI's `web lint` job and the pull request's fast gates check it ({LOCAL_HEAVY_ENV}=0: no install or build here)"
    for package in plan.script_packages:
        if not has_modules(package.directory):
            print(f"{mode}: {package.directory}: not linted here, it has no node_modules; {ci}.", file=sys.stderr)
            continue
        for build in package.builds:
            print(f"{mode}: {build.directory}: not built here, so {package.directory} is checked against the "
                  f"bindings it already has; {ci}.", file=sys.stderr)
        kept.script_packages.append(package)
    for directory, files in plan.eslint_files.items():
        if not has_modules(directory):
            print(f"{mode}: {directory}: not linted here, it has no node_modules; {ci}.", file=sys.stderr)
            continue
        kept.eslint_files[directory] = files
    return kept


def check_jobs(repo: Path, plan: Plan, script: str, fix: bool, cache: bool, heavy: bool, mode: str,
               read=None) -> list[tuple]:
    """run()'s arguments for every command of PLAN's SCRIPT ("check" or "check:fix") and its ESLint runs: shell
    strings, or with heavy checks off the allowlisted pieces as argument lists (no shell). The one list both a run
    and a --dry-run use. With heavy checks off, PLAN is already light_plan()'s."""
    jobs = []
    for package in plan.script_packages:
        pieces = (check_pieces(repo, package, script, read) if heavy
                  else [light_argv(piece) for piece in light_pieces(repo, package, script, mode, read)])
        for piece in pieces:
            jobs.append((package.directory, piece, repo / package.directory, package_env(repo, package.directory)))
    if not fix:  # a source-check piece has nothing to fix; it runs as its argument list, no shell, either way
        for directory, pieces in plan.script_pieces.items():
            for piece in pieces:
                jobs.append((directory, light_argv(piece), repo / directory, package_env(repo, directory)))
        packages = {package.directory: package for package in SCRIPT_PACKAGES}
        for directory, pieces in plan.trusted_pieces.items():
            for piece in pieces:  # 5th: how it reads (the runner's argv carries its code)
                jobs.append((directory, trusted_check_argv(repo, plan.trusted, packages[directory], piece),
                             repo / directory, package_env(repo, directory), f"{piece} (the hook's reviewed copy)"))
    for directory, files in plan.eslint_files.items():
        jobs.append((directory, eslint_command(repo, directory, files, fix, cache), repo / directory,
                     package_env(repo, directory)))
    return jobs


def without_missing_modules(plan: Plan, has_modules, mode: str) -> Plan:
    """PLAN for the pre-push hook on a host that runs heavy checks: an area with no node_modules in the tree is left to
    CI, named, never installed there. A `bun install` of web/ into a fresh lint tree on a loaded 2-core VM, beside a
    full lint tree, held pushes 19-54 minutes (cmuxterm-hq#16030); a hook installs nothing it has not got."""
    kept = Plan(untrusted=plan.untrusted, script_pieces=plan.script_pieces, trusted_pieces=plan.trusted_pieces,
                trusted_skipped=plan.trusted_skipped, trusted=plan.trusted)
    ci = "CI's `web lint` job checks it (the hook installs nothing; `scripts/web-lint.sh` by hand does)"
    for package in plan.script_packages:
        if has_modules(package.directory):
            kept.script_packages.append(package)
        else:
            print(f"{mode}: {package.directory}: not linted here, it has no node_modules; {ci}.", file=sys.stderr)
    for directory, files in plan.eslint_files.items():
        if has_modules(directory):
            kept.eslint_files[directory] = files
        else:
            print(f"{mode}: {directory}: not linted here, it has no node_modules; {ci}.", file=sys.stderr)
    return kept


def plan_steps(repo: Path, plan: Plan, fix: bool, cache: bool, heavy: bool, mode: str, read=None,
               state: TreeState | None = None) -> tuple[Plan, list[tuple], list[tuple], list[tuple]]:
    """Everything a run of PLAN does, in order: (the plan it runs, setup steps, fix jobs, check jobs). With heavy
    checks off the plan is light_plan()'s (over the areas STATE says have node_modules) and there is no setup; with
    them on, setup_steps() lists the builds and installs STATE's tree needs (default: REPO as it is). run_plan()
    executes it and --dry-run prints it, so the two can't list different commands."""
    state = state or in_place_state(repo)
    if heavy:
        setup = setup_steps(repo, plan, state)
    else:
        plan, setup = light_plan(repo, plan, mode, state.has_modules), []
    if any(isinstance(step[1], str) for step in setup):  # a refused build or install stops the run before checks
        return plan, setup, [], []
    fixes = check_jobs(repo, plan, "check:fix", True, cache, heavy, mode, read) if fix else []
    return plan, setup, fixes, check_jobs(repo, plan, "check", False, cache, heavy, mode, read)


def shown(job: tuple) -> str:
    """How a check_jobs() job reads in a --dry-run and in a report: `<area>: <command>` (a job's own 5th element
    when it has one)."""
    if len(job) > 4:
        return f"{job[0]}: {job[4]}"
    command = job[1] if isinstance(job[1], str) else shlex.join(job[1])
    return f"{job[0]}: {command}"


def refuse_escapes(tree: Path, plan: Plan, mode: str, read=None) -> bool:
    """Drop from PLAN, saying so, each package whose check code does not resolve to itself in TREE (escaping_paths():
    its executed folders and every file its check names), and each lone source-check piece (Plan.script_pieces) whose
    script does not. False when nothing is left to run."""
    kept = []
    for package in plan.script_packages:
        scripts = package_scripts(tree, package, read)
        escaped = escaping_paths(tree, [p.rstrip("/") for p in package.executed]
                                 + named_scripts(package, scripts) + named_scripts(package, scripts, "check:fix"))
        if escaped:
            print(f"{mode}: {package.directory}: not linted here: its check code resolves outside itself in the "
                  f"tree ({', '.join(escaped[:5])}); the hook runs only the tree's own reviewed files. The `web lint` "
                  "CI job checks it.", file=sys.stderr)
        else:
            kept.append(package)
    plan.script_packages = kept
    for directory in list(plan.eslint_files):
        package = next(p for p in ESLINT_PACKAGES if p.directory == directory)
        escaped = escaping_paths(tree, list(package.executed))
        if escaped:
            print(f"{mode}: {directory}: not linted here: its check code resolves outside itself in the tree "
                  f"({', '.join(escaped)}). The `web lint` CI job checks it.", file=sys.stderr)
            del plan.eslint_files[directory]
    packages = {package.directory: package for package in SCRIPT_PACKAGES}
    for directory, pieces in list(plan.script_pieces.items()):
        package = packages[directory]
        kept_pieces = []
        for piece in pieces:
            script = posixpath.normpath(posixpath.join(directory, next(
                (word for word in (light_argv(piece) or [])[1:] if not word.startswith("-")), "")))
            escaped = escaping_paths(tree, [p.rstrip("/") for p in package.executed] + [script])
            if escaped:
                print(f"{mode}: {directory}: {piece}: not run here: its check code resolves outside itself in the "
                      f"tree ({', '.join(escaped[:5])}). The `web lint` CI job checks it.", file=sys.stderr)
            else:
                kept_pieces.append(piece)
        if kept_pieces:
            plan.script_pieces[directory] = kept_pieces
        else:
            del plan.script_pieces[directory]
    return bool(plan.script_packages or plan.script_pieces or plan.trusted_pieces or plan.eslint_files)


def weighty(piece: str, scripts: dict, seen: tuple[str, ...] = ()) -> bool:
    """PIECE runs a WEIGHTY tool, itself or through a `bun run NAME` script of SCRIPTS it names."""
    if WEIGHTY.search(piece):
        return True
    for name in re.findall(r"\bbun run ([\w:.-]+)", piece):
        body = scripts.get(name)
        if name not in seen and isinstance(body, str) and weighty(body, scripts, (*seen, name)):
            return True
    return False


def heavy_slots(free_gib: float | None = None) -> int:
    """How many WEIGHTY checks (and ESLint runs) run at once, in CI or not: one per two cores this process may use,
    and one per HEAVY_PEAK_GIB of free memory (available_gib(), which a cgroup limit lowers), at least one. nice
    lowers their priority, not the run queue: on a 2 vCPU lane VM with no bound the hook ran about 8 checks at once
    for 141 s at load 17.8 (2026-11-15). On a 32 vCPU lane VM in a 16 GiB session slice the core bound alone let 16
    type-aware checks start and the OOM killer stopped tsgolint (2026-11-28). A busy machine makes the hook slower,
    never makes it fail."""
    slots = max(1, usable_cores() // 2)
    free = available_gib() if free_gib is None else free_gib
    if free is None and not in_ci():
        # macOS: no /proc/meminfo. Bound by physical memory instead of not at all (HOST_POOL).
        memory = host_memory_bytes()
        free = memory / 1024 ** 3 if memory else None
    if free is not None:
        slots = min(slots, max(1, int(free // HEAVY_PEAK_GIB)))
    return slots


def check_slots() -> int:
    """How many check jobs run at once: one per core this process may use, at most 8."""
    return min(8, usable_cores())


def run_checks(repo: Path, plan: Plan, jobs: list[tuple]) -> list[Result]:
    """Every check job, at most check_slots() at once and the weighty ones at most heavy_slots() at once, started
    first; the results in JOBS' order."""
    scripts = {package.directory: package_scripts(repo, package) for package in plan.script_packages}
    weighs = [job[0] in plan.eslint_files or isinstance(job[1], str) and weighty(job[1], scripts.get(job[0], {}))
              for job in jobs]
    gate = threading.BoundedSemaphore(heavy_slots())
    cores = threading.BoundedSemaphore(check_slots())

    def check(index: int) -> Result:
        # A weighty check waits for its own slot before a core's, so a queued one never keeps a light check from
        # running; a check's phase starts once it holds its slots, so a queued one is never named as running.
        if not weighs[index]:
            with cores:
                return run(*jobs[index])
        # The cross-process pool before a core: a check waiting on another gate's tsgolint holds no core.
        with gate, heavy_pool_slot(f"{jobs[index][0]}: {jobs[index][1]}"), cores:
            return run(*jobs[index])

    order = sorted(range(len(jobs)), key=lambda index: not weighs[index])
    # A thread per job: the slots, not the pool, bound what runs, so weighty jobs waiting on the gate never hold every
    # worker while light ones queue behind them.
    with concurrent.futures.ThreadPoolExecutor(max_workers=max(1, len(jobs))) as pool:
        futures = {index: pool.submit(check, index) for index in order}
        return [futures[index].result() for index in range(len(jobs))]


def run_plan(repo: Path, plan: Plan, fix: bool, cache: bool = True, heavy: bool = True,
             mode: str = "web-lint") -> list[Result]:
    # With heavy checks off: no install or build (the bindings build is `npm ci` plus tsc), only the allowlist,
    # against the node_modules a package already has; a package with none is left to CI, named.
    plan, setup, fixes, jobs = plan_steps(repo, plan, fix, cache, heavy, mode)
    # Always, with heavy checks on, even when setup_steps() spawns nothing: prepare_builds() is the build-freshness
    # check, and a stale build that can't be rebuilt must fail here, not let the checks see the old build.
    if heavy:  # the steps setup_steps() listed, run with their stamp bookkeeping
        stale, failures = prepare_builds(repo, plan.script_packages)
        if failures:
            return failures
        directories = [p.directory for p in plan.script_packages] + list(plan.eslint_files)
        with concurrent.futures.ThreadPoolExecutor(max_workers=max(1, min(check_slots(), len(directories)))) as pool:
            installs = [r for r in pool.map(lambda d: install(repo, d, stale.get(d)), directories) if r]
        if installs:
            return installs
    for job in fixes:
        run(*job)
    return run_checks(repo, plan, jobs)


def piece_tree_paths(repo: Path, sha: str | None, plan: Plan, read) -> list[str] | None:
    """The files of commit SHA a lint tree needs when PLAN runs lone source-check pieces only (a Swift-only push:
    Plan.script_pieces and trusted_pieces, no package check, no ESLint), or None when the tree must be the whole
    commit. They are what the pieces declare they read (INPUTS, the same declaration that chose them), the
    package's package.json (the folder a piece starts in) and its other executed folders (scripts/cmux-next/, where
    the scripts and the modules they import are).

    A full lint tree is every file of the commit: 49,011 files on 2026-11-10, written by `git worktree add`, which
    took 7 s of a Swift-only push's 11 s of web lint on an idle Mac and 2-6 minutes on a loaded one, for three
    checks that read 14,791 of them and run for 2 s.

    None also when a piece declares nothing, or when a symlink or a submodule lies in what a piece reads: a link
    would be read through to a file this tree does not hold."""
    if sha is None or plan.script_packages or plan.eslint_files or not (plan.script_pieces or plan.trusted_pieces):
        return None
    packages = {package.directory: package for package in SCRIPT_PACKAGES}
    readers = ((plan.script_pieces, read),
               (plan.trusted_pieces, trusted_reader(plan.trusted, read) if plan.trusted else read))
    patterns: list[str] = []
    for pieces_of, reader in readers:
        for directory, pieces in pieces_of.items():
            package = packages[directory]
            for piece in pieces:
                inputs = piece_inputs(package, piece, reader)
                if not inputs:
                    return None
                patterns += inputs
            patterns += [f"{directory}/package.json", *(path for path in package.executed if path != f"{directory}/")]
    idx = _tree_index(repo, sha)
    # Where each pattern reads: the folder a `DIR/**/GLOB` walks, or the path itself.
    roots = [pattern.split("**/", 1)[0] if "**/" in pattern else pattern.rstrip("/") + "/" for pattern in patterns]
    for path in idx.special:
        if any(f"{path}/".startswith(root) or root.startswith(f"{path}/") for root in roots):
            return None
    return [path for path in idx.regular_blobs if any(input_matches(path, pattern) for pattern in patterns)]


def export_files(repo: Path, sha: str, paths: list[str], tree: Path, work: Path) -> None:
    """PATHS of commit SHA written under TREE (a new folder), from git objects through a throwaway index in WORK.
    No worktree is registered, so nothing here takes the clone's shared worktree list, which `git worktree add`
    and `remove` both lock (nine hooks at once waited minutes on each, 2026-11-10). The index is filled from the
    paths' own tree entries, never `git read-tree`: that applies a sparse checkout's rules and would leave files
    out. Raises when a path was not written: a check must never pass on a tree short of a file it reads."""
    wanted = set(paths)
    listed = subprocess.run(["git", "-C", str(repo), "ls-tree", "-r", "-z", sha], capture_output=True)
    if listed.returncode != 0:
        raise SystemExit(f"web-lint: git ls-tree {sha} failed: {listed.stderr.decode(errors='replace').strip()}")
    entries = [entry for entry in listed.stdout.split(b"\0")
               if entry and entry.partition(b"\t")[2].decode("utf-8", "surrogateescape") in wanted]
    # Through a file, never a pipe: on a Mac short of pipe memory a write into a pipe blocks for good (git_batch.py).
    info = work / "index-info"
    info.write_bytes(b"".join(entry + b"\0" for entry in entries))
    env = {**os.environ, "GIT_INDEX_FILE": str(work / "index")}
    tree.mkdir()
    for command, stdin in ((["update-index", "-z", "--index-info"], info),
                           (["checkout-index", "--all", f"--prefix={tree}{os.sep}"], None)):
        with open(stdin or os.devnull, "rb") as handle:
            done = subprocess.run(["git", "-C", str(repo), *command], env=env, stdin=handle, capture_output=True)
        if done.returncode != 0:
            raise SystemExit(f"web-lint: git {command[0]} for the lint tree of {sha[:12]} failed: "
                             f"{done.stderr.decode(errors='replace').strip()}; nothing was linted")
    missing = [path for path in paths if not (tree / path).is_file()]
    if missing:
        raise SystemExit(f"web-lint: the lint tree of {sha[:12]} lacks {len(missing)} file(s) the checks read "
                         f"({', '.join(missing[:3])}); nothing was linted")


def in_place_cache(repo: Path, head: str | None) -> bool:
    """ESLint's cache is used only in the checkout itself, as run_plan's caller decides (cache=tree == repo)."""
    return head is None or is_checked_out(repo, head)


def missing_objects(repo: Path, sha: str) -> int:
    """How many objects of commit SHA's tree this clone lacks (a partial, blobless clone fetches them on first read).
    One `git rev-list --missing=print` over the commit's tree, which fetches nothing: 0.1 s for 59,562 objects."""
    listed = subprocess.run(["git", "-C", str(repo), "rev-list", "--objects", "--no-walk", "--missing=print", sha],
                            capture_output=True)
    if listed.returncode != 0:
        return 0  # an older git: the lint tree reads as it always did, under the hook's time limit
    return sum(1 for line in listed.stdout.splitlines() if line.startswith(b"?"))


def is_checked_out(repo: Path, sha: str) -> bool:
    """The checkout is exactly `sha`: HEAD is it, nothing is modified or untracked, and no file is left out by a
    sparse checkout (git status is clean in one that lacks most of the commit). A clone with no work tree (a bare
    mirror the hook pushes from, REPO its git dir) is never checked out: its commits are linted in a tree of their
    own, and `git status` there dies with "must be run in a work tree"."""
    if not has_work_tree(repo):
        return False
    return (git(repo, "rev-parse", "HEAD").strip() == git(repo, "rev-parse", f"{sha}^{{commit}}").strip()
            and not git(repo, "status", "--porcelain", "--untracked-files=normal").strip()
            and not is_sparse(repo))


def has_work_tree(repo: Path) -> bool:
    """REPO is a checkout, not a clone with no work tree (a bare mirror or core.bare clone root, REPO its git dir)."""
    return git(repo, "rev-parse", "--is-inside-work-tree", check=False).strip() == "true"


def is_sparse(repo: Path) -> bool:
    """The checkout leaves files of the index out: an index entry has the skip-worktree bit (`git ls-files -t`
    tags it S). Not core.sparseCheckout: a shared config can say true for a checkout that holds every file. A clone
    with no work tree has no checkout to leave files out of (its index is not one)."""
    if not has_work_tree(repo):
        return False
    return any(entry.startswith("S ") for entry in git(repo, "ls-files", "-t", "-z").split("\0"))


def sparse_refusal(plan: Plan, mode: str) -> str:
    """What a lint of a sparse checkout's own working tree (--fix, or no --head) is told: the checks read the whole
    repository, which the working tree does not hold. A pushed commit never gets this: tree_of() writes it whole."""
    areas = sorted({package.directory for package in plan.script_packages} | set(plan.eslint_files))
    return (f"{mode}: nothing was linted. This worktree is a sparse checkout, and the "
            f"{', '.join(area + '/' for area in areas)} checks read the whole repository, which it does not hold. "
            "Lint a commit instead (`scripts/web-lint.sh --head HEAD`), which is written whole from git's objects.")


HOLDER_PREFIX = "cmux-web-lint-"
HOLDER_OWNER = ".owner-pid"
HOLDER_LOCK = ".owner-lock"
HOLDER_NS = ".owner-ns"
HOLDER_STALE_SECONDS = 2 * 3600.0
_HELD_LOCKS: dict[str, int] = {}


# The owner of a holder is judged by an flock it holds for the holder's life, not by its pid: Claude Code's sandboxed
# Bash runs each command in its own PID namespace, and os.kill(pid, 0) from one said ProcessLookupError for another's
# live lint, whose tree was then deleted mid-lint (2026-12-01). The same rules as scripts/ci/ci_scratch.py's claim()
# and owner_gone() (this file is installed alone into the hook folder, so it keeps its own copy; the holder tests run
# both on the same cases).
def namespace_id() -> str:
    try:
        ns = os.readlink("/proc/self/ns/pid")
    except OSError:
        ns = "?"
    try:
        boot = Path("/proc/sys/kernel/random/boot_id").read_text().strip()
    except OSError:
        boot = "?"
    return f"{ns} {boot}"


def claim_holder(holder: Path) -> Path:
    pending = holder / f"{HOLDER_LOCK}.{os.getpid()}"
    try:
        fd = os.open(pending, os.O_RDWR | os.O_CREAT | os.O_CLOEXEC, 0o644)
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            os.write(fd, f"{os.getpid()} {namespace_id()}\n".encode())
            os.rename(pending, holder / HOLDER_LOCK)
        except OSError:
            os.close(fd)
            pending.unlink(missing_ok=True)
        else:
            _HELD_LOCKS[str(holder / HOLDER_LOCK)] = fd
    except OSError:
        pass
    (holder / HOLDER_NS).write_text(namespace_id())
    (holder / HOLDER_OWNER).write_text(str(os.getpid()))
    return holder


def holder_owner_gone(holder: Path, grace_seconds: float = 600.0,
                      stale_seconds: float = HOLDER_STALE_SECONDS) -> bool:
    try:
        fd = os.open(holder / HOLDER_LOCK, os.O_RDONLY | os.O_CLOEXEC)
    except OSError:
        fd = None
    if fd is not None:
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            return True
        except OSError as error:
            if error.errno in (errno.EWOULDBLOCK, errno.EAGAIN, errno.EACCES):
                return False
        finally:
            os.close(fd)
    try:
        age = time.time() - holder.stat().st_mtime
    except OSError:
        return False
    try:
        owner = int((holder / HOLDER_OWNER).read_text().strip())
    except (OSError, ValueError):
        return age > grace_seconds
    try:
        recorded = (holder / HOLDER_NS).read_text().strip()
    except OSError:
        recorded = ""
    mine = namespace_id()
    if recorded and recorded.split(" ")[-1] != mine.split(" ")[-1] and "?" not in (recorded + mine):
        return True
    if recorded != mine or "?" in mine:
        return age > stale_seconds
    try:
        os.kill(owner, 0)
    except ProcessLookupError:
        return True
    except OSError:
        return False
    return False


def sweep_orphan_holders(repo: Path, grace_seconds: float = 600.0) -> int:
    """Remove lint-tree holders (cmux-web-lint-*, ~1.9 GB each) in the temp folder whose owner process is gone: a
    lint killed by SIGKILL, a timeout or a closed terminal never reached tree_of()'s finally, and acpmux keeps the
    session TMPDIR they sit in (fs-agent-lane-40, 2026-11-27: +39 GB/day in /tmp/acpmux-*/t). Gone means
    holder_owner_gone(): its owner's lock is free (or, for a holder of an older version, see there). A holder with no
    owner file is judged by age (grace_seconds) so one still being made is kept. Returns how many were removed."""
    root = Path(tempfile.gettempdir())
    removed = 0
    try:
        entries = [p for p in root.iterdir() if p.name.startswith(HOLDER_PREFIX) and p.is_dir() and not p.is_symlink()]
    except OSError:
        return 0
    for holder in entries:
        if holder_owner_gone(holder, grace_seconds):
            shutil.rmtree(holder, ignore_errors=True)
            removed += 1
    if removed and has_work_tree(repo):
        git(repo, "worktree", "prune", check=False)  # the removed holders' worktree registrations
    return removed


@contextlib.contextmanager
def terminate_cleanly():
    """SIGTERM/SIGHUP raise SystemExit while inside, so the `finally` that removes a lint tree runs (Python's default
    action ends the process with no cleanup). Only from the main thread, and only over the default action."""
    saved = {}
    if threading.current_thread() is threading.main_thread():
        def stop(signum, _frame):
            raise SystemExit(128 + signum)
        for sig in (signal.SIGTERM, signal.SIGHUP):
            if signal.getsignal(sig) == signal.SIG_DFL:
                saved[sig] = signal.SIG_DFL
                signal.signal(sig, stop)
    try:
        yield
    finally:
        for sig, handler in saved.items():
            signal.signal(sig, handler)


def make_holder(repo: Path) -> Path:
    sweep_orphan_holders(repo)
    return claim_holder(Path(tempfile.mkdtemp(prefix=HOLDER_PREFIX)))


@contextlib.contextmanager
def tree_of(repo: Path, sha: str | None, directories: list[str], only: list[str] | None = None):
    if sha is None or is_checked_out(repo, sha):
        yield repo
        return
    with terminate_cleanly():
        with tree_of_holder(repo, sha, directories, only) as tree:
            yield tree


@contextlib.contextmanager
def tree_of_holder(repo: Path, sha: str | None, directories: list[str], only: list[str] | None = None):
    """A directory holding exactly commit `sha` (the checkout when it already is), or the checkout for None.
    Full, not sparse: the webviews checks read the whole repository (check-dialog-key-hints.py ..). Except with
    ONLY (piece_tree_paths(): a plan of lone source-check pieces): then just those files of the commit."""
    if sha is None or is_checked_out(repo, sha):
        yield repo
        return
    holder = make_holder(repo)
    tree = holder / "tree"
    if only is not None:
        try:
            with phase(f"lint tree at {sha[:12]} ({len(only)} files the checks read)"):
                export_files(repo, sha, only, tree, holder)
            yield tree
        finally:
            shutil.rmtree(holder, ignore_errors=True)
        return
    try:
        # No hooks: a checkout hook must not run for a lint tree. Not sparse: `git worktree add` from a sparse
        # worktree copies its sparse-checkout rules into the new one (git 2.36+, extensions.worktreeConfig), and
        # its checkout leaves out what the cone does (2,651 of cmux's files from a `wt new` worktree, 2026-11-23);
        # core.sparseCheckout=false on the command line reaches that checkout and wins over the copied config.
        with phase(f"lint tree at {sha[:12]}"):
            git(repo, "-c", "core.hooksPath=/dev/null", "-c", "core.sparseCheckout=false",
                "worktree", "add", "--quiet", "--detach", str(tree), sha)
        if is_sparse(tree):
            raise SystemExit(f"web-lint: the lint tree of {sha[:12]} leaves files of the commit out (a sparse "
                             "checkout); nothing was linted. The `web lint` CI job checks this commit.")
        for directory in directories:
            if (tree / directory).is_dir() and shares_deps(repo, sha, directory):
                if os.path.lexists(tree / directory / "node_modules"):
                    # make_plan() refuses a package whose commit holds a node_modules (in_node_modules()); never link
                    # over one, and never run with it.
                    raise SystemExit(f"web-lint: {sha[:12]} holds {directory}/node_modules, which the lint would "
                                     "run; nothing was linted. The `web lint` CI job checks this commit.")
                (tree / directory / "node_modules").symlink_to(repo / directory / "node_modules")
        yield tree  # a package that can't share gets its own install (ensure_deps)
    finally:
        if tree.exists():
            git(repo, "worktree", "remove", "--force", str(tree), check=False)
        shutil.rmtree(holder, ignore_errors=True)


def shares_deps(repo: Path, sha: str, directory: str) -> bool:
    """The checkout's node_modules for `directory` holds what commit `sha` would install: the same
    package.json and bun.lock (or neither), and each file: dependency's folder as the commit has it."""
    if not (repo / directory / "node_modules").is_dir():
        return False
    for name in ("package.json", "bun.lock"):
        mine = repo / directory / name
        theirs = subprocess.run(["git", "-C", str(repo), "show", f"{sha}:{directory}/{name}"], capture_output=True)
        if (theirs.returncode == 0) != mine.is_file() or (mine.is_file() and mine.read_bytes() != theirs.stdout):
            return False
    try:
        manifest = json.loads((repo / directory / "package.json").read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return False
    for group in ("dependencies", "devDependencies", "optionalDependencies"):
        for spec in (manifest.get(group) or {}).values():
            if isinstance(spec, str) and spec.startswith(("file:", "link:")):
                target = os.path.relpath((repo / directory / spec.split(":", 1)[1]).resolve(), repo.resolve())
                if target.startswith("..") or subprocess.run(
                        ["git", "-C", str(repo), "diff", "--quiet", sha, "--", target]).returncode != 0:
                    return False
    return True


def load_compare():
    import importlib.util  # noqa: PLC0415  (only --new-only needs it; the hook's trusted copy never does)
    path = Path(__file__).resolve().parent / "ci" / "fast_gate_webviews_checks.py"
    module = sys.modules.get("fast_gate_webviews_checks")  # one module object per file, whichever loads it first (tests/test_script_module_loads.py)
    if module is None:
        spec = importlib.util.spec_from_file_location("fast_gate_webviews_checks", path)
        module = importlib.util.module_from_spec(spec)
        sys.modules["fast_gate_webviews_checks"] = module
        spec.loader.exec_module(module)
    return module


# --new-only: the file (one repo-relative path per line) of the paths the change touches, for a check that is a pure
# function of each file (webviews' check:compiler-bails) to read only those. Its findings on the other files are the
# base's, which a full run on every feat-cmux-next push (cmux-next-web-lint.yml, no --new-only) already holds. The
# merge and the --new-only base run read the same list. check:compiler-bails compiled all 2,977 agent-chat files
# serially on every pull request: 65 s of the fast gates' 159 s step (job 136902872282, 2026-11-21).
CHANGED_FILES_ENV = "CMUX_WEB_LINT_CHANGED_FILES"


@contextlib.contextmanager
def changed_files_env(files: list[str] | None):
    """CHANGED_FILES_ENV naming a file of FILES while the checks run; unset (every check reads every file) when None."""
    if files is None:
        yield
        return
    handle, name = tempfile.mkstemp(prefix="web-lint-changed-", suffix=".txt")
    previous = os.environ.get(CHANGED_FILES_ENV)
    try:
        with os.fdopen(handle, "w") as out:
            out.write("".join(f"{path}\n" for path in files))
        os.environ[CHANGED_FILES_ENV] = name
        yield
    finally:
        if previous is None:
            os.environ.pop(CHANGED_FILES_ENV, None)
        else:
            os.environ[CHANGED_FILES_ENV] = previous
        Path(name).unlink(missing_ok=True)


def charge_new_only(repo: Path, base: str, plan: Plan, tree: Path, results: list[Result], heavy: bool = True) -> None:
    """--new-only: each failed package check runs again on BASE. A red whose every finding BASE has too passes
    with a warning; otherwise the result keeps only the findings it adds. A host that runs no heavy checks makes
    no base tree and runs nothing again: every red stays the change's."""
    packages = {p.directory for p in plan.script_packages} | set(plan.script_pieces)
    failed = [r for r in results if r.returncode != 0 and r.label in packages]
    if not failed:
        return
    if not heavy:
        print(f"::warning title=web lint::no base comparison on this host ({LOCAL_HEAVY_ENV}=0); every red counts",
              file=sys.stderr)
        return
    compare = load_compare()
    with tree_of(repo, base, sorted({r.label for r in failed})) as base_tree:
        # One install and one strings pass per package, then every rerun side by side with run_checks' slots: on
        # 2026-11-26 a webviews pull request over a base red on 13 checks ran them here one at a time, each after its
        # own `bun install`, 128 s of the fast gates' 290 s job (job 139919568161), when the head's 37 ran at once.
        ready: dict[str, bool] = {}
        reruns: list[Result] = []
        for result in failed:
            # A ratchet that lands with its own script and baseline: the base cannot run it, so every finding on
            # the merge (base's own moves since the baseline was written included) would be charged here. The
            # same rule as the webviews checks gate (NEW_CHECK_SCRIPTS); later PRs compare normally.
            script = compare.NEW_CHECK_SCRIPTS.get(result.command.removeprefix("bun run ").strip())
            if script and not (base_tree / result.label / script).is_file():
                print(f"::warning title=web lint (new check)::{result.label}: {result.command} is new; the base "
                      f"{base[:12]} has no {script}, so this transition is not charged", file=sys.stderr)
                result.returncode = 0
                continue
            if result.label not in plan.script_pieces and result.label not in ready:  # a lone piece needs no install
                ready[result.label] = ensure_deps(base_tree, result.label) is None
                if ready[result.label]:
                    compare.generate_strings(base_tree / result.label)
            if ready.get(result.label, True):  # else no base to compare with: the red stays this change's
                reruns.append(result)
        agains = run_checks(base_tree, plan, [(r.label, r.command, base_tree / r.label,
                                               package_env(base_tree, r.label)) for r in reruns])
        for result, again in zip(reruns, agains):
            if tool_crashed(result.output) or again.returncode and tool_crashed(again.output):
                # Killed, not failed: run the killed side again alone, then compare as usual or call it infra.
                print(f"::warning title=web lint (crashed)::{result.label}: {result.command} was killed; it runs "
                      "again alone", file=sys.stderr)
                if tool_crashed(result.output):
                    head = run_checks(tree, plan, [(result.label, result.command, tree / result.label,
                                                    package_env(tree, result.label))])[0]
                    result.returncode, result.output = head.returncode, head.output
                    if result.returncode == 0:
                        continue
                if again.returncode and tool_crashed(again.output):
                    again = run_checks(base_tree, plan, [(again.label, again.command, base_tree / again.label,
                                                          package_env(base_tree, again.label))])[0]
                if tool_crashed(result.output) or again.returncode and tool_crashed(again.output):
                    side = "on the merge" if tool_crashed(result.output) else f"on the base {base[:12]}"
                    result.infra = True
                    result.output = (crash_note(f"{result.label}: {result.command} ({side})") + "\n"
                                     + result.output.rstrip()[-2000:])
                    continue
            if again.returncode == 0:
                continue
            new, old = compare.compare(result.output, again.output, str(tree), str(base_tree))
            if old:
                print(f"::warning title=web lint (base)::{result.label}: {result.command}: {len(old)} finding(s) "
                      f"the base {base[:12]} has too", file=sys.stderr)
            if not new and not old:  # both red with no finding to compare: unexplained, so the change's
                new = [f"{result.command} failed (exit {result.returncode}) and printed no finding to compare "
                       "with the base"]
            if not new:
                result.returncode = 0
                continue
            result.output = f"{len(new)} finding(s) this change adds over the base {base[:12]}:\n" + "\n".join(
                f"  {line}" for line in new)


def report(results: list[Result], seconds: float, mode: str, timings: bool = False) -> int:
    failed = [r for r in results if r.returncode != 0]
    if timings:
        for result in sorted(results, key=lambda r: -r.seconds):
            print(f"  {result.seconds:5.1f}s  {result.label}: {result.command}", file=sys.stderr)
    areas = sorted({r.label for r in results})
    if not failed:
        print(f"{mode}: web lint passed in {seconds:.1f}s ({', '.join(areas)}).", file=sys.stderr)
        return 0
    for result in failed:
        print(f"\n--- {result.label}: {result.command} (exit {result.returncode}, {result.seconds:.1f}s)",
              file=sys.stderr)
        print(result.output.rstrip()[-6000:], file=sys.stderr)
        if result.infra:
            print(f"::error title=web lint (infra)::{result.output.splitlines()[0]}", file=sys.stderr)
    if all(r.infra for r in failed):
        print(f"\n{mode}: web lint could not run in {seconds:.1f}s (a tool was killed, not a finding): "
              + ", ".join(f"{r.label}: {r.command}" for r in failed), file=sys.stderr)
        return 1
    print(f"\n{mode}: web lint failed in {seconds:.1f}s: "
          + ", ".join(f"{r.label}: {r.command}" for r in failed), file=sys.stderr)
    print(f"Fix: run `{FIX_COMMAND}`, review and commit the changes, then push again.", file=sys.stderr)
    print("     It autofixes formatting and fixable lint rules; type errors and source checks need a manual edit.",
          file=sys.stderr)
    print("     Reproduce one failure: (cd <area> && bun run check), or for web/: (cd web && bunx eslint <file>).",
          file=sys.stderr)
    return 1


def add_installed_bun_to_path(environ=os.environ, home: Path | None = None) -> bool:
    """With no bun on PATH, put the bun installer's default bin directory ($BUN_INSTALL/bin, else ~/.bun/bin) at
    PATH's front when it holds a bun, so a shell that never sourced the installer's profile line still lints. True
    when it added one. Every later shutil.which("bun") and every child process sees it."""
    if shutil.which("bun", path=environ.get("PATH", "")):
        return False
    root = Path(environ["BUN_INSTALL"]) if environ.get("BUN_INSTALL") else (home or Path.home()) / ".bun"
    bun = root / "bin" / "bun"
    if not (bun.is_file() and os.access(bun, os.X_OK)):
        return False
    environ["PATH"] = os.pathsep.join(p for p in (str(bun.parent), environ.get("PATH", "")) if p)
    return True


def main(argv: list[str] | None = None) -> int:
    add_installed_bun_to_path()
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--repo", type=Path, help="checkout root (default: the current one)")
    parser.add_argument("--base", help="base ref (default: the push's own range, scripts/cmux-next/push_range.py)")
    parser.add_argument("--head", help="head ref (default: the working tree, uncommitted edits included)")
    parser.add_argument("--fix", action="store_true", help="autofix what the tools can, then re-check")
    parser.add_argument("--pre-push", action="store_true", help="read pre-push stdin (used by the hook)")
    parser.add_argument("--remote", default="origin", help="the pushed remote (the hook's first argument)")
    parser.add_argument("--trusted-scripts-dir", type=Path,
                        help="the installed cmux-next-checks snapshot that holds push_range.py (the hook passes it)")
    parser.add_argument("--dry-run", action="store_true", help="print what would run, run nothing")
    parser.add_argument("--timings", action="store_true",
                        help="name each step (lint tree, install, build, check) as it starts and ends; each check's time")
    parser.add_argument("--all", action="store_true",
                        help="run every package check, whatever changed (CI, when the push base is unknown)")
    parser.add_argument("--new-only", action="store_true",
                        help="fail only on findings --base does not have (a pull request merged with its base)")
    args = parser.parse_args(argv)
    global PHASES
    PHASES = args.timings
    if args.pre_push:
        # The hook stops a lint past its time limit with SIGTERM to the whole group: exit through the `finally`s, so a
        # lint tree is removed (tree_of()) before the hook's SIGKILL a few seconds later.
        signal.signal(signal.SIGTERM, lambda number, frame: sys.exit(128 + number))

    mode = "pre-push" if args.pre_push else "web-lint"
    if args.pre_push:
        remote = os.environ.get("CMUX_WEB_LINT_REMOTE", "").strip().lower() in ("1", "true", "yes", "on")
        if remote and os.environ.get("CMUX_WEB_LINT_STRICT", "").strip() != "1":
            print("pre-push: web lint runs remotely on this host (CMUX_WEB_LINT_REMOTE=1): the pull request's "
                  "`web lint (fast)` job and feat-cmux-next's web lint run it; nothing runs here.", file=sys.stderr)
            return 0
        reason = os.environ.get("CMUX_WEB_LINT_SKIP_REASON", "").strip()
        if reason:
            if len(reason) < MIN_SKIP_REASON:
                print(f"pre-push: CMUX_WEB_LINT_SKIP_REASON must be a sentence of at least {MIN_SKIP_REASON} "
                      "characters that names the evidence (the failing check and the base SHA).", file=sys.stderr)
                return 1
            print(f"pre-push: web lint skipped: {reason}", file=sys.stderr)
            return 0

    repo = (args.repo or Path(git(Path.cwd(), "rev-parse", "--show-toplevel").strip())).resolve()
    if args.new_only and (not args.base or args.pre_push or args.fix):
        parser.error("--new-only needs --base and no --pre-push or --fix")
    # One lint per pushed commit, in a tree holding exactly that commit. --fix edits the working tree itself.
    heads: dict[str | None, list[str]] = {}
    if args.base:
        heads[None if args.fix else args.head] = changed_files(repo, args.base, args.head)
    elif args.all and not args.pre_push:
        # Every package is checked, whatever changed (below), so no push range is needed: in CI's shallow checkout
        # of a commit no remote ref names, that range cannot be told, and asking for it refused the whole run
        # (cmux-ci test, run 44991179215: "nothing was linted").
        heads[None if args.fix else args.head] = []
    else:
        push_range = load_push_range(args.trusted_scripts_dir.resolve() if args.trusted_scripts_dir else None)
        try:
            if args.pre_push:
                ranges, errors = push_range.pushed_ranges(repo, sys.stdin.read().splitlines(), args.remote)
            else:
                # The working tree (no --head) is linted over the own range of HEAD.
                # Fetching the shared base first, as a push does (manual_range; an older installed copy lacks it).
                manual = getattr(push_range, "manual_range", None)
                ranges, errors = [manual(repo, args.head or "HEAD", remote=args.remote) if manual
                                  else push_range.own_range(repo, args.head or "HEAD", remote=args.remote)], []
        except ValueError as error:  # a git call failed (a commit gone between two reads)
            ranges, errors = [], [str(error)]
        fallback = None
        if errors and not args.pre_push and is_shallow(repo):
            # A run by hand in a shallow clone: cmux-ci's fast-checks checkout of a snapshot (depth 2) is one nobody
            # pushes, so "fetch and push again" was no step anyone could take (run 45105207823: refused in 0.08 s,
            # nothing linted). Deepen the clone to the shared base here, then read the range again.
            head = args.head or "HEAD"
            print(f"{mode}: this shallow clone cannot tell which commits are its own yet; fetching "
                  f"{push_range.UPSTREAM.split('/', 2)[-1]} and deepening HEAD ({', '.join(map(str, DEEPEN_STEPS))} commits "
                  "at most)", file=sys.stderr)
            failures = deepen_to_base(repo, push_range, args.remote, head)
            try:
                ranges, errors = [push_range.own_range(repo, head, remote=args.remote)], []
            except ValueError as error:
                errors = [str(error)] + [f"fetch {failure}" for failure in failures]
            if errors:
                # The fetch could not reach the base: lint what this clone has below HEAD instead of nothing.
                oldest, depth = shallow_fallback(repo, head)
                for error in errors:
                    print(f"{mode}: still cannot tell this branch's own commits: {error}", file=sys.stderr)
                if oldest:
                    print(f"{mode}: linting every file changed over {head}~{depth} ({oldest[:12]}), the oldest commit "
                          "this shallow clone has: files that commit's base already had are not linted, and files "
                          "a base merge brought in count as this branch's", file=sys.stderr)
                    fallback = changed_files(repo, oldest, args.head)
                else:
                    print(f"{mode}: this clone holds HEAD alone: linting every package (as --all)", file=sys.stderr)
                    args.all = True
                    fallback = []
                errors, ranges = [], []
        if fallback is not None:
            heads[None if args.fix else args.head] = fallback
        if errors:
            for error in errors:
                print(f"{mode}: cannot tell which commits are this push's own: {error}", file=sys.stderr)
            print(f"{mode}: refused; nothing was linted. Fix the clone as said above and push again.", file=sys.stderr)
            return 1
        for own in ranges:
            # The range's note says how its base was chosen, and that a base the refresh could not fetch is this
            # clone's stale copy (push_range.refresh_base): files a newer base brought in then count as the push's.
            print(f"{mode}: linting {own.describe()}", file=sys.stderr)
            head = own.head if args.pre_push else args.head
            heads.setdefault(None if args.fix else head, []).extend(own_files(repo, own, head))

    started = time.monotonic()
    heavy = local_heavy_checks(mode)
    results: list[Result] = []
    for head, changed in heads.items():
        files = sorted(set(changed))
        if args.all:
            files = [f"{package.directory}/package.json" for package in SCRIPT_PACKAGES]
        # Planned from the commit's objects: a full lint tree is written only when something needs linting.
        exists, read = snapshot(repo, head)
        trusted = args.trusted_scripts_dir.resolve() if args.pre_push and args.trusted_scripts_dir else None
        trusted_files = None
        if args.pre_push and head is not None:
            # Check code is measured from where the commit meets the reviewed branches, never from the branch's last
            # pushed head: an earlier push that changed it keeps this one out too. No reviewed branch in the clone:
            # every own file and, failing closed, every path the commit has.
            base = trust_base(repo, head)
            trusted_files = (trust_files(repo, base, head) if base else
                             git(repo, "ls-tree", "-r", "--name-only", head).splitlines())
        plan = make_plan(repo, files, guard_executed=args.pre_push, exists=exists, trusted_files=trusted_files,
                         sha=head if args.pre_push else None, read=read, trusted=trusted)
        for directory, risky in plan.untrusted:
            print(f"{mode}: {directory}: not linted here: this push changes, or reaches through a symlink, code the "
                  f"lint runs ({', '.join(risky[:5])}{' …' if len(risky) > 5 else ''}), and the hook never runs code a "
                  f"push changes. The `web lint` CI job checks it; run `{FIX_COMMAND}` yourself if you trust this "
                  "branch.", file=sys.stderr)
            if plan.trusted_pieces.get(directory):
                print(f"{mode}: {directory}: still run, from the hook's reviewed copy of {TRUSTED_FOLDER} on the "
                      f"pushed files: {', '.join(plan.trusted_pieces[directory])}.", file=sys.stderr)
            if plan.trusted_skipped.get(directory):
                print(f"{mode}: {directory}: not run, because this push changes its script or the hook's copy has "
                      "none: "
                      f"{', '.join(plan.trusted_skipped[directory])}.", file=sys.stderr)
        if not (plan.script_packages or plan.script_pieces or plan.trusted_pieces or plan.eslint_files):
            if args.dry_run:
                print("nothing to lint")
            continue
        # A package that imports a local build gets its own install in a lint tree: bun copies the build
        # into node_modules, so the checkout's copy holds the checkout's build, not this commit's.
        # A host that runs no heavy checks builds nothing, so every package may share the checkout's node_modules.
        directories = [p.directory for p in plan.script_packages if not p.builds or not heavy] + list(plan.eslint_files)
        if args.pre_push and heavy:
            # Decided before any lint tree is written: the checkout's node_modules, or those a lint tree links in.
            if in_place_cache(repo, head):
                plan = without_missing_modules(plan, lambda d: (repo / d / "node_modules").is_dir(), mode)
            else:
                shared = {d for d in directories if shares_deps(repo, head, d)}
                plan = without_missing_modules(plan, lambda d: d in shared, mode)
            if not (plan.script_packages or plan.script_pieces or plan.trusted_pieces or plan.eslint_files):
                continue
            directories = [d for d in directories if d in plan.eslint_files
                           or any(p.directory == d for p in plan.script_packages)]
        if args.dry_run:
            # The run's own plan_steps(), for the tree it would run in: the checkout as it is, or the fresh lint tree
            # tree_of() makes (no build output, node_modules only where it links the checkout's): setup, fix passes,
            # then checks, one command per line.
            in_place = in_place_cache(repo, head)
            state = in_place_state(repo) if in_place else lint_tree_state(
                exists, {d for d in directories if shares_deps(repo, head, d)})
            _, setup, fixes, jobs = plan_steps(repo, plan, args.fix, in_place, heavy, mode, read, state)
            for job in setup + fixes + jobs:
                print(shown(job))
            continue
        only = piece_tree_paths(repo, head, plan, read)
        if is_sparse(repo):
            # 2026-11-11: a sparse checkout passed is_checked_out() before is_sparse() was part of it, and the checks
            # ran in it: FileNotFoundError without webviews/, "no Packages/macOS/CmuxNext/Sources" without the sources.
            # A commit (every push) is linted in a tree written from git's objects, never from this checkout, so
            # what the cone leaves out is no reason to lint nothing. 2026-11-23: a sparse worktree's pushes printed
            # "refused; nothing was linted" 17 times in 7 hours and none of their web/ changes was checked. Only
            # the working tree itself (--fix, or no --head) is the checkout, and that one cannot be linted whole.
            if head is None:
                print(sparse_refusal(plan, mode), file=sys.stderr)
                return 1
            if only is None:
                print(f"{mode}: this worktree is a sparse checkout: the checks run on a full lint tree of "
                      f"{head[:12]} written from git's objects.", file=sys.stderr)
            else:
                print(f"{mode}: this worktree is a sparse checkout: the checks run on a lint tree of the {len(only)} "
                      f"files of {head[:12]} they read.", file=sys.stderr)
        if args.pre_push and head is not None and only is None and not is_checked_out(repo, head):
            missing = missing_objects(repo, head)
            if missing:
                # A full lint tree here first downloads every file this partial clone lacks: 19-54 minutes on a loaded
                # 2-core VM, until someone stopped the push (cmuxterm-hq#16030).
                print(f"{mode}: not linted here: this clone lacks {missing} files of {head[:12]} (a partial clone), and "
                      "the lint tree would download them first. CI's `web lint` job checks it; `scripts/web-lint.sh` "
                      "on a full checkout runs it by hand.", file=sys.stderr)
                continue
        scoped = files if args.new_only and not args.all else None
        with tree_of(repo, head, directories, only) as tree, changed_files_env(scoped):
            if args.pre_push and not refuse_escapes(tree, plan, mode, read):
                continue
            found = run_plan(tree, plan, args.fix, cache=tree == repo, heavy=heavy, mode=mode)
            if args.new_only:
                charge_new_only(repo, args.base, plan, tree, found, heavy)
            results += found
    if not results:
        return 0
    return report(results, time.monotonic() - started, mode, args.timings)

if __name__ == "__main__":
    sys.exit(main())
