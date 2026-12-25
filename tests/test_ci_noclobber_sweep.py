#!/usr/bin/env python3
"""Noclobber is not exclusive creation: no `set -C`, and no guessable name in a shared temp folder, in scripts/ and
.github/ (shell, Python, TypeScript, Go and workflow `run:` blocks).

`set -C` (noclobber) makes `>` refuse an existing regular file only. An existing FIFO, device, or a link to one opens
as it is. So a temp file made with noclobber, or with nothing, at a name another account can guess can be a FIFO or
link that account made first: it reads what is written there, answers as the socket a client then trusts, or swaps
a script that runs next. Exclusive creation is `mkdir` (any existing entry, FIFO and link included, fails it),
mktemp / tempfile.mkdtemp, or O_CREAT|O_EXCL. A name a variable fills (`/tmp/x.$$`, f"/tmp/x-{os.getpid()}",
`${TMPDIR:-/tmp}/x.$(id -u)`, a remote "/tmp/$NAME.sh") in a shared temp folder is guessable, so it is made
exclusively or not at all: in a mktemp folder of the run's own, or in the user's own folder (~/.cache, the remote
home). scripts/check-test-determinism.py's predictable-tmp-path covers fixed names in tests and git hooks; this
covers the rest of scripts/ and .github/.

The detector, ported from the upstream sweep's tests (the same two greps):

    git grep -nE 'set -[a-zA-Z]*C\\b|set -o noclobber' -- scripts .github
    git grep -nE '((/private)?/tmp|\\$\\{?TMPDIR(:-/tmp)?\\}?)/[A-Za-z0-9._-]*(\\$\\$|\\$\\{?[A-Za-z_]|\\$\\(|\\{[A-Za-z_])' -- scripts .github

Tests, comment lines and a mktemp call's template word (the word with XXXXXX in it) do not count; the rest of a line
with a template is still read. A name the app, its daemons or acpmux pick (APP_NAMES) is theirs to move: a script
here only names it to them or reads it. A hit that is safe for a reason the grep cannot see goes in ALLOWED with that
reason, keyed by path, a piece of its line holding what the hit found, and which occurrence (1 when left out): it
approves that one hit, never another on its line or another line with the same piece; an entry nothing matches fails,
so the list only shrinks.

On a pull request (CMUX_GUARDS_BASE_SHA set) the sweep reads only what the change can move (tests/guard_delta.py):
the files under scripts/ and .github/ it touched, and every shell file that may source one of them, near or far (a
git grep for a `source` or `.` line naming a touched file, repeated until it finds no more: a source shell_tree
follows names its file by a literal path on that line). A sourcing file is looked for under scripts/ and .github/,
and elsewhere among the files a shell suffix or no suffix marks (sourcers()): a #! shell script elsewhere named
like x.py, or a source split over lines, is not followed there; the branch's own run, which reads everything,
still finds what they do. ALLOWED entries and APP_NAMES are checked against those files' hits,
plus a git grep for an app name none of them hit. A change to RULES scans everything, as does a branch's own run.
"""
from __future__ import annotations

import contextlib
import hashlib
import os
import re
import shlex
import shutil
import signal
import subprocess
import sys
import tempfile
import time
import unittest
import multiprocessing
import threading
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from unittest import mock
import importlib.util as _git_fixture_importlib  # noqa: E402
from os import path as _git_fixture_path  # noqa: E402
# The scratch repositories below are git writes: the helper drops an inherited GIT_DIR and turns maintenance off.
_git_fixture_spec = _git_fixture_importlib.spec_from_file_location(
    "git_fixture_env", _git_fixture_path.join(_git_fixture_path.dirname(_git_fixture_path.abspath(__file__)), "git_fixture_env.py"))
git_fixture_env = _git_fixture_importlib.module_from_spec(_git_fixture_spec)
_git_fixture_spec.loader.exec_module(git_fixture_env)

ROOT = Path(__file__).resolve().parents[1]
DIRS = ("scripts", ".github")
# A change to one of these scans everything: the sweep, its parser, and the ALLOWED list in this file
# (guard_delta.py adds itself).
RULES = ["tests/test_ci_noclobber_sweep.py", "tests/shell_tree.py", "tests/git_fixture_env.py"]
# Past this many files to read, the changed-files run is no cheaper: scan everything.
DELTA_CAP = 1500
NOCLOBBER = re.compile(r"(?<![\w-])(?:set\s+-[a-zA-Z]*C\b|set\s+-o\s+noclobber)")
SHARED_TMP = re.compile(r"(?:(?<![\w.])(?:/private)?/tmp|\$\{?TMPDIR(?::-/tmp)?\}?)/[A-Za-z0-9._-]*"
                        r"(?:\$\$|\$\{?[A-Za-z_]\w*\}?|\$\(|\{[A-Za-z_][^}]*\})")
SKIP_SUFFIXES = (".md", ".json", ".jsonl", ".csv", ".tsv", ".txt", ".html", ".toml", "_test.py", "_test.go", "_test.sh",
                 ".test.ts", ".test.mjs", ".test.js", ".spec.ts")

# Name prefixes the app, its daemons or acpmux choose. The app makes these sockets, logs and records; a script here
# passes the name to the app or connects to, reads or removes it. Moving one is the app's change.
APP_NAMES = {
    "/tmp/cmux-debug-": "a tagged DEV build's socket and debug log (ControlSocketPath.swift, BuildIdentity+AppNames.swift)",
    "/tmp/cmux-nightly-": "the NIGHTLY app's socket and last-socket-path record (the app's naming)",
    "/tmp/cmux-staging-": "the STAGING app's socket and last-socket-path record (the app's naming)",
    "/tmp/cmux-dev-": "a DEV app's last-socket-path record (the app's naming)",
    "/tmp/cmux-rc-": "an RC app's last-socket-path record (the app's naming, reload.sh's marker table)",
    "/tmp/cmux-tui-": "cmux-tui's per-user socket folder (its own naming)",
    "/tmp/cmux-hd-": "the holder daemon's per-user socket folder (holder_runtime/service.rs)",
    "/tmp/acpmux-": "acpmux's per-user socket folder: acpmux makes it 700 and refuses one it does not own",
    "/tmp/cmux-reload-": "reload.sh's xcodebuild log, which other tools read by this name after a build",
    "/tmp/cmux-next-irx-journal-": "the app's irx journal (MobileIrxHost.swift); scripts read or remove it",
}

# (path, a piece of the line[, which occurrence]): why the grep's hit is safe. The occurrence counts, in file order,
# the hits of PATH this piece holds (approves()); left out, it is 1. An entry approves that one hit only.
ALLOWED = {
    ("scripts/measure/screen-stream-eval/stage-table.sh", 'rig_root="/tmp/cmux-stage-table-$('):
        "named by a hash of the run's secret token file, so no other account can guess it first; it must be the "
        "same absolute path on both Macs (the two halves run in different homes), so a home folder cannot hold it",
    ("scripts/measure/screen-stream-eval/targets/iphone-sim.sh", 'set="/tmp/iphsim.$('):
        "made with mkdir -m 700, and an existing one is used only if this account owns it and it is not a symlink "
        "(the next line); CoreSimulator's sockets need a short path, so it stays in /tmp",
    ("scripts/cmux-next/austins-day/austins-day.sh", '"${TMPDIR:-/tmp}/austins-day-$(date -u +%Y%m%dT%H%M%SZ).XXXXXX"'):
        "a mktemp -d template; shell_tree exempts nothing in this file because it sources $repo/scripts/cmux-next/"
        "capture-host-env.sh through a variable it cannot follow (it may redefine mktemp); that file defines no "
        "mktemp, and its one eval runs the capture host's route helper, whose output sets the ssh routes to the "
        "capture hosts (that file's own header)",
    ("scripts/cmux-next/restore-journey-slot.sh", '"/tmp/restore-journey-$job-$(date +%H%M%S).XXXXXX"'):
        "a mktemp -d template; shell_tree follows the source of capture-host-env.sh but exempts nothing, since that "
        "file evals the capture host's route helper's output (it may redefine mktemp); that output sets the ssh "
        "routes to the capture hosts (that file's own header)",
    ("scripts/reload.sh", '"${TMPDIR:-/tmp}/cmux-launch-${TAG_SLUG}.XXXXXX"'):
        "a mktemp -d template; shell_tree exempts nothing in this file because it sources "
        "$PWD/scripts/lib/dev-backend-origin.sh, a path it cannot follow (it may redefine mktemp), and that file "
        "defines none",
    ("scripts/server-release/install.sh.in", "#!/bin/sh"):
        "a template, not shell until scripts/server-release/render.py fills it: its @@UNIX_CASES@@ line sits where "
        "a case pattern must, so the whole file is unparsed; its one temp name is a mktemp -d template",
    ("scripts/cmux-next/push-from-host.sh", '"mktemp -d /tmp/$NAME-XXXXXX"'):
        "a mktemp template in the command string ssh runs on HOST: mktemp makes it there, and the line after checks it",
    ("scripts/check-test-determinism.py", "lib/git-fixture.sh took ${TMPDIR:-/tmp}/cmux-git-fixture-$UID"):
        "a docstring naming the bad shape predictable-tmp-path catches",
    ("scripts/check-test-determinism.py", "'_global=\"${TMPDIR:-/tmp}/cmux-git-fixture-$(id -u)-v1.gitconfig\""):
        "the detector's own fixture of the bad shape",
    ("scripts/ci/owned_catch_up.sh", 'root="/private/tmp/cmux-ci-$root_number"'):
        "the canonical build root: the compile cache keys on this exact path (canonical-build-root.sh), and on an "
        "owned Mac glaeda-canonical-root holds it for the job",
    ("scripts/dev-build-dedup.py", 'Path(f"/tmp/cmux-{tag}"),'):
        "a name housekeep() only removes: reload.sh's DerivedData compatibility link of a tag whose build is reaped "
        "(reload.sh makes it; #41021 kept it)",
    ("scripts/dev-build-dedup.py", 'Path(f"/tmp/cmux-{tag}.tar"),'):
        "a name housekeep() only removes: the tar left beside a reaped tag's compatibility link",
    ("scripts/reload.sh", 'local own="" link="/tmp/cmux-${tag}"'):
        "the tag's DerivedData compatibility link, a name other tools follow (#41021 kept it); read with readlink",
    ("scripts/reload.sh", 'local own="" link="/tmp/cmux-${tag}" root=""'):
        "the tag's DerivedData compatibility link, read with readlink to print cleanup commands",
    ("scripts/reload.sh", '"/tmp/cmux-${tag}" "/tmp/cmux-debug-${tag}.sock"'):
        "a printed cleanup command for the tag's own compatibility link (the socket beside it is an app name), never "
        "run here",
    ("scripts/reload.sh", 'TMP_COMPAT_DERIVED_LINK="/tmp/cmux-${TAG_SLUG}"'):
        "the tag's DerivedData compatibility link other tools follow (#41021 kept it and tests reload.sh with /tmp "
        "moved)",
    ("scripts/cleanup-dev-builds.sh", '"/tmp/cmux-${tag}" \\'):
        "removal of the tag's compatibility link: bytes_in_path and rm read the entry, never write through it",
    ("scripts/cleanup-dev-builds.sh", '"/tmp/cmux-${tag}.tar" \\'):
        "removal of a tag's old build archive by name; nothing is written there",
    ("scripts/dev-build-dedup.py", 'Path(f"/tmp/cmux-{tag}"),'):
        "housekeeping removal of the tag's compatibility link or folder by name (the same removal cleanup-dev-builds.sh "
        "does); the entry is unlinked or rmtree'd, never written through",
    ("scripts/dev-build-dedup.py", 'Path(f"/tmp/cmux-{tag}.tar"),'):
        "housekeeping removal of a tag's old build archive by name; nothing is written there",
    ("scripts/ci/cmux-next-ios-sim.sh", 'if [[ -L "/tmp/cmux-$mac_tag" ]]; then rm -f "/tmp/cmux-$mac_tag"', 1):
        "the -L test of the run's own tag link: it reads the entry, never writes through it",
    ("scripts/ci/cmux-next-ios-sim.sh", 'if [[ -L "/tmp/cmux-$mac_tag" ]]; then rm -f "/tmp/cmux-$mac_tag"', 2):
        "removes the run's own tag link only when it is a link; nothing is written through it",
    ("scripts/cmux-next/classic-to-next-live.py", 'return f"/tmp/cmux-{channel}.sock"'):
        "the app's control socket by channel (ControlSocketPath.swift), connected to, not made",
    ("scripts/cmux-next/classic-to-next-live.py", 'return f"/tmp/cmux-{channel}-{slug('):
        "the app's control socket by channel and bundle (ControlSocketPath.swift), connected to, not made",
    ("scripts/cmux-next/home-image-drop-proof.py", 'SRC = f"/tmp/hidp-{TAG}"'):
        "made by os.makedirs after the rmtree: mkdir fails on any entry another account left there",
    ("scripts/cmux-next/rust-live.py", 'path = f"/tmp/rust-live-{os.getuid()}"'):
        "control_dir refuses it unless it is a real 700 folder this user owns",
    ("scripts/irx-soak.py", "/tmp/cmux-irx-journal-mac-{args.tag}.jsonl"):
        "read only: the journal of the tagged app the runner launched; nothing is written there",
    ("scripts/cmux-next/own-machine-parity.ts", 'mktemp -d "\\${TMPDIR:-/tmp}/owp-${run}-XXXXXX"'):
        "a mktemp -d template in the command string bsh runs on machine B: mktemp makes it there, and the line after "
        "checks it printed a path",
    ("scripts/cmux-next/vm-hassle.ts", "const stage = `/tmp/vm-hassle-${ctx.tag}-${id}`;"):
        "a path in the Cloud machine the run made, a single-account VM of its own, written through its fs/write API; "
        "the name also carries a randomUUID request id",
    ("scripts/measure/cu-driver-eval/cueval-guest.sh", 'sock="${TMPDIR:-/tmp}/cmux-tui-$(id -u)/cmux-app-nightly.sock"'):
        "the Nightly daemon's own per-user socket (cmux-tui names and makes that folder), only waited on with -S, "
        "never made, inside the guest VM the run boots",
    ("scripts/cmux-next/cloud-chaos.ts", "`/tmp/cmux-chaos-seq-${tag}.txt`"):
        "a path in the Cloud machine's terminal the run made, a single-account VM of its own",
    ("scripts/gallery-matrix/runner.ts", "const remoteRoot = `/tmp/${runId}`;"):
        "a path in the Freestyle VMs this run created, where its account is the only one",
    ("scripts/fuzz/macos-matrix/fuzz.py", 'exit_file = f"/tmp/cmux-fuzz-exit-{os.getpid()}"'):
        "a path in the fuzz guest VM the run boots, where its account is the only one",
    ("scripts/fuzz/macos-matrix/fuzz.py", 'live_sample = f"/tmp/fuzz-live-sample-{run_id}-{i}.txt"'):
        "a path in the fuzz guest VM the run boots, where its account is the only one",
    ("scripts/fuzz/macos-matrix/fuzz.py", 'g.sh(f"sudo -n /usr/bin/sample {pid} 2 -file /tmp/fuzz-unresp-{i}.txt'):
        "a path in the fuzz guest VM the run boots, where its account is the only one",
    ("scripts/fuzz/macos-matrix/fuzz.py", 'f"/usr/bin/sample {pid} 2 -file /tmp/fuzz-unresp-{i}.txt'):
        "a path in the fuzz guest VM the run boots, where its account is the only one",
    ("scripts/fuzz/macos-matrix/fuzz.py", 'g.sh(f"cat /tmp/fuzz-unresp-{i}.txt")'):
        "a path in the fuzz guest VM the run boots, where its account is the only one",
    ('scripts/ci/cmux-next-ios-sim.sh', '"${TMPDIR:-/tmp}/cmux-sim-display.$$."*'):
        "removal of this run's own sim_display answer files at exit; nothing is written there",
    ('scripts/ci/cmux-next-ios-sim.sh', 'cache="${TMPDIR:-/tmp}/cmux-sim-display.$$.$1"'):
        "sim_display's answer, kept once known after its mktemp probe; under macOS's per-user TMPDIR (/var/folders, 0700), so no other account can claim the name",
    ('scripts/cmux-next/bench_memory.py', 'f"/tmp/cmux-next-bm-{os.getpid()}-{uuid.uuid4().hex[:8]}.sock"'):
        "a Unix socket path, kept short (104 bytes); its uuid4 part makes it unguessable, and the app binds it fresh",
    ('scripts/cmux-next/cloud-journey.ts', '`/tmp/cmux-exec-conformance-${process.pid}`'):
        "a path on the throwaway cloud machine this run created (exec runs it there as its one account), never on the runner",
    ('scripts/cmux-next/cloud-scenarios.ts', '/tmp/${name}', 1):
        "a path on the throwaway cloud machine this run created (exec runs it there as its one account), never on the runner",
    ('scripts/cmux-next/cloud-scenarios.ts', '/tmp/${name}', 2):
        "a path on the throwaway cloud machine this run created (exec runs it there as its one account), never on the runner",
    ('scripts/cmux-next/cloud-scenarios.ts', '/tmp/${name}', 3):
        "a path on the throwaway cloud machine this run created (exec runs it there as its one account), never on the runner",
    ('scripts/cmux-next/cloud-scenarios.ts', '/tmp/${name}', 4):
        "a path on the throwaway cloud machine this run created (exec runs it there as its one account), never on the runner",
    ('scripts/cmux-next/cloud-scenarios.ts', '/tmp/${name}', 5):
        "a path on the throwaway cloud machine this run created (exec runs it there as its one account), never on the runner",
    ('scripts/cmux-next/cloud-scenarios.ts', '/tmp/${name}', 6):
        "a path on the throwaway cloud machine this run created (exec runs it there as its one account), never on the runner",
    ('scripts/cmux-next/restart-to-update-migration.py', 'f"/tmp/cmux-{channel}.sock"'):
        "the channel app's own socket name (the app's naming), which this check compares against; it is never written here",
    ('scripts/cmux-next/restart-to-update-migration.py', 'f"/tmp/cmux-{channel}-{sanitize(bundle_id[len(channel_id) + 1:])}.sock"'):
        "a tagged channel app's own socket name (the app's naming), which this check compares against; it is never written here",
    ('scripts/measure/screen-share-vs-pair.sh', '"/tmp/ssvp-rd-$(printf \'%s\' "$peer_token" | shasum -a 256 | cut -c1-12)"'):
        "the rig root both Macs must agree on, named from this run's secret peer token, so no other account can guess it first",
}


def code(line: str) -> str:
    """LINE without its comments, taken from the shell parser: a quoted # is not one (shell_tree.code)."""
    return shell_tree.code(line)


# A mktemp template word is found in the line's parse tree (shell_tree.py beside this file, vendored byte for byte
# from a pinned upstream blob: SHELL_TREE_SHA256 below). Shell read by
# regex, then by token masking, let a guessable name through three times, and a comment cut at any # once more
# (shell_tree.MISSES): a line with XXXXXX was exempt whole; a redirection's target was taken for mktemp's argument;
# overlapping template spans shifted each other, and a template word exempted the substitutions inside it. Now only the
# literal text of a mktemp argument with XXXXXX in that literal text is left out. Each command substitution inside the
# word is still scanned, and so is every redirection. A line the parser cannot read exempts nothing and keeps its #s.
# shell_tree.corpus() is the detector's own check: every unsafe write in it is flagged and no safe template is.
sys.path.insert(0, str(Path(__file__).resolve().parent))
import guard_delta  # noqa: E402
import shell_tree  # noqa: E402
# tests/process_gone.py by path, as each other test file loads it: `import process_gone` here made a second module
# object of that file beside theirs (tests/test_script_module_loads.py names it).
_process_gone_spec = _git_fixture_importlib.spec_from_file_location("process_gone", ROOT / "tests" / "process_gone.py")
process_gone = _git_fixture_importlib.module_from_spec(_process_gone_spec)
_process_gone_spec.loader.exec_module(process_gone)

SHELL_TREE_SHA256 = "561a2d03c354ef6a4fd4b77766b9adab81355326860174a8527ae5e301ed7b0c"


def without_templates(line: str) -> str:
    """LINE with the literal text of each mktemp template word blanked (shell_tree.scan_text)."""
    return shell_tree.scan_text(line)


def shared_tmp(line: str) -> list[str]:
    """The guessable shared-temp names in LINE, a mktemp template word left out."""
    return [m.group(0) for m in SHARED_TMP.finditer(without_templates(line))]


def flagged(line: str) -> bool:
    return bool(NOCLOBBER.search(line) or shared_tmp(line))


def app_named(line: str) -> bool:
    found = shared_tmp(line)
    return bool(found) and all(any(m.startswith(p) for p in APP_NAMES) for m in found)


def skipped(path: str) -> bool:
    name = path.rsplit("/", 1)[-1]
    return (name.startswith(("test_", "test-")) or "/tests/" in path or "/test/" in path or "/fixtures/" in path
            or path.endswith(SKIP_SUFFIXES))


def grep_names(root: Path, needles: set[str], where: tuple[str, ...] = (), sourced: bool = False) -> set[str]:
    """The tracked files (under WHERE, or anywhere) whose text holds one of NEEDLES; SOURCED: on a line that runs
    `source` or `.`."""
    if not needles:
        return set()
    argv = ["git", "-C", str(root), "grep", "-l", "-z", "-I"]
    if sourced:
        argv.append("-E")
        for n in sorted(needles):
            name = re.sub(r"([][.*+?(){}|^$\\])", r"\\\1", n)  # ERE-quoted
            argv += ["-e", r"(^|[;&|({[:space:]])(source|\.)[[:space:]].*" + name]
    else:
        argv.append("-F")
        for n in sorted(needles):
            argv += ["-e", n]
    p = subprocess.run([*argv, "--", *where], capture_output=True)
    if p.returncode not in (0, 1):
        raise RuntimeError(p.stderr.decode(errors="replace"))
    return {r for r in p.stdout.decode(errors="surrogateescape").split("\0") if r}


SHELL_SUFFIXES_WHOLE = shell_tree.SHELL_SUFFIXES


def in_dirs(path: str) -> bool:
    return any(path == d or path.startswith(d + "/") for d in DIRS)


def sources_files(root: Path, path: str) -> bool:
    """Whether scan_file follows PATH's sources: a whole shell file (by suffix or #!), never a YAML run: block."""
    if path.endswith(SHELL_SUFFIXES_WHOLE):
        return True
    try:
        with open(root / path, "rb") as f:
            head = f.read(512).decode(errors="replace")
    except OSError:
        return False
    return head.startswith("#!") and shell_tree.shebang(head) in ("shell", "unresolved")


def sourcers(root: Path) -> tuple[str, ...]:
    """Pathspecs for the files that may source another: under DIRS, by a shell suffix, or with no suffix."""
    p = subprocess.run(["git", "-C", str(root), "ls-files", "-z"], capture_output=True, check=True)
    bare = [rel for rel in p.stdout.decode(errors="surrogateescape").split("\0")
            if rel and not in_dirs(rel) and "." not in rel.rsplit("/", 1)[-1].lstrip(".")]
    return (*DIRS, *(f"*{s}" for s in SHELL_SUFFIXES_WHOLE), *(f":(literal){r}" for r in bare))


def reach(root: Path, paths: list[str]) -> set[str] | None:
    """The files under DIRS whose hits a change to PATHS can move: the paths, and every shell file that may source
    one of them, at any depth. None past DELTA_CAP."""
    seen, todo, where = set(paths), set(paths), None
    while todo:
        where = where or sourcers(root)
        names = {p.rsplit("/", 1)[-1] for p in todo}
        todo = {p for p in grep_names(root, names, where, sourced=True) - seen if sources_files(root, p)}
        seen |= todo
        if len(seen) > DELTA_CAP:
            return None
    return {p for p in seen if in_dirs(p)}


def scope(root: Path = ROOT) -> tuple[set[str] | None, str | None]:
    """(the files a pull request's sweep reads, its base), or (None, None) to read them all."""
    base = guard_delta.base_commit(root)
    paths = guard_delta.changed(RULES, root, base) if base else None
    if paths is None:
        return None, None
    only = reach(root, paths)
    return (only, base) if only is not None else (None, None)


def with_app_names(root: Path, only: set[str], found: list) -> list:
    """FOUND, plus the hits of the files a git grep names for each app name FOUND does not hit (so a stale one
    fails only when no file hits it). Only their app-name hits: their other hits are the base's."""
    missing = {p for p in APP_NAMES if not any(h[3].startswith(p) for h in found)}
    more = grep_names(root, missing, DIRS) - only
    return found + ([h for h in hits(root, more) if app_name(h)] if more else [])


_HITS_POOL_ROOT: Path | None = None


def _scan_one_file(root: Path, path: str) -> list[tuple[str, int, str, str, int]]:
    try:
        text = (root / path).read_text(encoding="utf-8")
    except (OSError, UnicodeDecodeError):
        return []
    out: list[tuple[str, int, str, str, int]] = []
    # A #! line shell_tree cannot resolve is a hit of its own: what reads the file is unknown.
    if shell_tree.shebang(text) == "unresolved":
        first = text.split("\n", 1)[0]
        out.append((path, 1, first, first, 0))
    # Parse each shell block once (combining shell_tree.unparsed and shell_tree.scan_file):
    # scan_block() returns None iff parse() raises Unparsed (independent of Sources), so a single pass
    # records every unparsed block and keeps its raw lines while following repo sources for whole shell files.
    text_lines = text.split("\n")
    is_yaml = path.endswith((".yml", ".yaml"))
    scans: list[str | None] = [None] * len(text_lines)
    for a, b in shell_tree.shell_blocks(path, text):
        whole = (a, b) == (0, len(text_lines)) and not is_yaml
        got = shell_tree.scan_block(text_lines[a:b], shell_tree.Sources.of(str(root), path) if whole else None)
        if got is None:
            n = a + 1 + next((k for k, line in enumerate(text_lines[a:b]) if line.strip()), 0)
            first = text_lines[n - 1]
            out.append((path, n, first, first.strip(), len(first) - len(first.lstrip())))
            scans[a:b] = text_lines[a:b]
        else:
            scans[a:b] = got
    # Sound prefilter: scan_text(code(line)) only blanks characters with spaces, never inserts them,
    # and NOCLOBBER requires "set" while SHARED_TMP requires "/tmp" or "TMPDIR".
    for n, (line, scan) in enumerate(zip(text_lines, scans), 1):
        if scan is None:
            if "/tmp" not in line and "TMPDIR" not in line and "set" not in line:
                continue
            scan = shell_tree.scan_text(shell_tree.code(line))
        if "/tmp" not in scan and "TMPDIR" not in scan and "set" not in scan:
            continue
        for m in [*NOCLOBBER.finditer(scan), *SHARED_TMP.finditer(scan)]:
            out.append((path, n, line, m.group(0), m.start()))
    return out


def _scan_file_worker(path: str) -> list[tuple[str, int, str, str, int]]:
    root = _HITS_POOL_ROOT
    if root is None:
        return []
    return _scan_one_file(root, path)


def hits(root: Path = ROOT, only: set[str] | None = None) -> list[tuple[str, int, str, str, int]]:
    """(path, line number, the line, what was found, its offset in the line): one hit per set -C or guessable name,
    each with its own text and place, so an allowance approves that hit and no other on its line. ONLY: just these
    files (a pull request's, scope())."""
    files = subprocess.run(["git", "-C", str(root), "ls-files", "--", *DIRS], capture_output=True, text=True,
                           check=True).stdout.splitlines()
    if only is not None:
        files = [f for f in files if f in only]
    scan_files = [f for f in files if not skipped(f)]
    workers = min(8, _available_cpus(), len(scan_files) // 16)
    if (
        workers >= 2
        and os.environ.get("TEST_CI_NOCLOBBER_SWEEP_SERIAL") != "1"
        and sys.modules.get(__name__) is not None
        and threading.active_count() == 1
        and not multiprocessing.current_process().daemon
        and "fork" in multiprocessing.get_all_start_methods()
    ):
        global _HITS_POOL_ROOT
        _HITS_POOL_ROOT = root
        try:
            ctx = multiprocessing.get_context("fork")
            pool = ctx.Pool(processes=workers)
            try:
                per_file = pool.map(_scan_file_worker, scan_files, chunksize=8)
            except BaseException:
                pool.terminate()
                pool.join()  # bounded: fork workers scan finite tracked files
                raise
            else:
                pool.close()
                pool.join()  # bounded: fork workers scan finite tracked files
        finally:
            _HITS_POOL_ROOT = None
        out: list[tuple[str, int, str, str, int]] = []
        for chunk in per_file:
            out.extend(chunk)
        return out
    out = []
    for path in scan_files:
        out.extend(_scan_one_file(root, path))
    return out


def holds(entry: tuple, hit: tuple[str, int, str, str, int]) -> bool:
    """Whether the allowance ENTRY's piece is on HIT's line in its path at a place that covers the hit's span, never
    only beside it (review of manaflow-ai/cmux#41336 at c1c62c86, F1)."""
    (path, piece), (p, _, line, found, at) = entry[:2], hit
    starts = [i for i in range(len(line)) if line.startswith(piece, i)]
    return p == path and any(i <= at and at + len(found) <= i + len(piece) for i in starts)


def approves(entry: tuple, found) -> tuple[str, int, str, str, int] | None:
    """The one hit of FOUND that the allowance ENTRY ((path, piece[, occurrence])) approves: the occurrence-th, in
    file order, of the hits it holds (manaflow-ai/cmux#41336 review at 911fed64, F2: matched by text alone, one entry
    approved every line and every name with the same piece). None when there is no such hit: the entry is stale."""
    n = entry[2] if len(entry) > 2 else 1
    held = [h for h in found if holds(entry, h)]
    return held[n - 1] if 0 < n <= len(held) else None


def app_name(hit: tuple[str, int, str, str, int]) -> bool:
    """What HIT found is a name the app picks (APP_NAMES), never a set -C."""
    return not NOCLOBBER.match(hit[3]) and any(hit[3].startswith(p) for p in APP_NAMES)


def unapproved(found, allowlist=ALLOWED) -> list[str]:
    """The hits in FOUND that no entry of ALLOWLIST (each approving one hit) or an app name approves."""
    ok = {id(h) for h in (approves(e, found) for e in allowlist) if h is not None}
    return [f"{h[0]}:{h[1]}: {h[3]} in {h[2].strip()[:160]}" for h in found if id(h) not in ok and not app_name(h)]


def scratch_found(files) -> list[tuple[str, int, str, str, int]]:
    """hits() in a scratch repository holding FILES ((path, text, is unsafe))."""
    env = dict(os.environ, GIT_CONFIG_GLOBAL=os.devnull, GIT_CONFIG_NOSYSTEM="1")
    with tempfile.TemporaryDirectory() as tmp:
        subprocess.run(["git", "init", "-q", tmp], check=True, env=env)
        for path, text, _ in files:
            (Path(tmp) / path).parent.mkdir(parents=True, exist_ok=True)
            (Path(tmp) / path).write_text(text)
        subprocess.run(["git", "-C", tmp, "add", "-A"], check=True, env=env)
        return hits(Path(tmp))


# The FILES rows hits() reports as unresolved on purpose, each with the lines of those hits: a #! line shell_tree
# cannot resolve (line 1), or a shell block it cannot parse (its first line). Any other unresolved hit is a
# regression, never a flag (a Codex review of manaflow-ai/cmux#41371 at 3a40c2ee, P2: counted file-wide, an
# unresolved hit at line 1 passed a file whose body was never read).
UNRESOLVED_ROWS = {"scripts/shebang-unresolved": [1], "scripts/env-split-open-quote": [1],
                   "scripts/env-split-expands": [1], "scripts/extglob-heredoc.sh": [1],
                   "scripts/extglob-only.sh": [1], "scripts/extglob.yml": [5]}


def unresolved(files, hit) -> bool:
    """Whether HIT is an unresolved hit of hits() (the #! line or an unparsed block's first line, the whole line as
    what was found), never a write the scan found."""
    path, n, line, what, _ = hit
    text = next(t for p, t, _ in files if p == path)
    marks = ([1] if shell_tree.shebang(text) == "unresolved" else []) + shell_tree.unparsed(path, text)
    return n in marks and what == line.strip()


def classify_scratch_found(files, found) -> tuple[dict[str, list[int]], set[str]]:
    """Report unresolved lines and flagged paths from one completed scratch scan.

    An unresolved hit flags a path only when UNRESOLVED_ROWS names exactly those
    lines; a real write always flags its path. Preserve each hit's order and
    multiplicity in the unresolved report.
    """
    marks: dict[str, list[int]] = {}
    flagged_paths: set[str] = set()
    for hit in found:
        if unresolved(files, hit):
            marks.setdefault(hit[0], []).append(hit[1])
        else:
            flagged_paths.add(hit[0])
    flagged_paths.update(p for p, lines in marks.items() if lines == UNRESOLVED_ROWS.get(p))
    return marks, flagged_paths


def unresolved_lines(files, found) -> dict[str, list[int]]:
    return classify_scratch_found(files, found)[0]


def scratch_hits(files) -> set[str]:
    """The paths flagged by a real scratch scan, with unresolved rows checked exactly."""
    return classify_scratch_found(files, scratch_found(files))[1]


# Where the bash oracle's mktemp makes its names, told by the oracle's own fake mktemp, never by watching the shared
# temp folder: under CI, every other check of the job runs mktemp in /tmp as the same user at the same time, and their
# names were blamed on a fixture (a change that touched no shell failed with ['/tmp/tmp.DziOiw2KWX',
# '/tmp/tmp.Mg3VNVQFaL'], then ['/tmp/tmp.r9whvVDZZc']). Inside oracle_names(), every bash_writes() scratch folder is
# made in a private folder of the test's own, and the fake mktemp each run puts first on its PATH (and in place of
# each mktemp word, env -i's and /usr/bin/mktemp's included) logs, besides its own log, every name it made, as an
# absolute path, to the private folder's log. OUTSIDE holds each one not inside the private folder: a fixture's mktemp
# that reached the real temp folder, or any folder but its run's own. A fixture that runs the real mktemp itself, by a
# name only bash builds (env -i "mk"temp), is not in the log; test_a_fixture_mktemp_outside_its_scratch_folder_is_caught
# pins that each spelling of mktemp in a fixture's text (env -i, command -p, a path) runs the fake.
ORACLE_MKTEMP_ANCHOR = 'out=$(TMPDIR=%s %s "$@") || exit $?\n'


class OracleNames:
    def __init__(self):
        self.made: list[str] = []
        self.outside: list[str] = []


@contextlib.contextmanager
def oracle_names():
    """Yields an OracleNames, filled when the block ends with every name the oracle's fake mktemp made inside it."""
    if ORACLE_MKTEMP_ANCHOR not in shell_tree.MKTEMP:
        raise AssertionError("shell_tree.MKTEMP no longer runs the real mktemp as oracle_names() expects: "
                             + shell_tree.MKTEMP)
    private = tempfile.mkdtemp(prefix="noclobber-oracle-")
    log = os.path.join(private, "made")
    record = ('case $out in /*) at=$out ;; *) at=$PWD/$out ;; esac\n'
              f"if [ -e \"$at\" ]; then printf '%%s\\n' \"$at\" >> {shlex.quote(log).replace('%', '%%')}; fi\n")
    names = OracleNames()
    try:
        with mock.patch.object(shell_tree, "MKTEMP",
                               shell_tree.MKTEMP.replace(ORACLE_MKTEMP_ANCHOR, ORACLE_MKTEMP_ANCHOR + record, 1)), \
                mock.patch.object(tempfile, "tempdir", private):
            yield names
        inside = os.path.realpath(private) + os.sep
        if os.path.exists(log):
            with open(log) as f:
                names.made = f.read().splitlines()
        names.outside = sorted(n for n in names.made if not os.path.realpath(n).startswith(inside))
    finally:
        shutil.rmtree(private, ignore_errors=True)


class ScratchClassificationTests(unittest.TestCase):
    def test_each_hit_is_classified_once_without_weakening_unresolved_rows(self):
        files = []
        hits = [("scripts/shebang-unresolved", 1, "unresolved", "unresolved", 1),
                ("scripts/extglob-only.sh", 2, "unresolved", "unresolved", 1),
                ("scripts/env-split-expands", 1, "unresolved", "unresolved", 1),
                ("scripts/env-split-expands", 1, "unresolved", "unresolved", 2),
                ("scripts/mixed.sh", 1, "unresolved", "unresolved", 1),
                ("scripts/mixed.sh", 2, "write", "write", 1)]
        with mock.patch.object(sys.modules[__name__], "unresolved",
                               side_effect=lambda _, hit: hit[2] == "unresolved") as classify:
            marks, paths = classify_scratch_found(files, hits)
        self.assertEqual(classify.call_args_list, [mock.call(files, hit) for hit in hits])
        self.assertEqual(marks, {"scripts/shebang-unresolved": [1], "scripts/extglob-only.sh": [2],
                                 "scripts/env-split-expands": [1, 1], "scripts/mixed.sh": [1]})
        self.assertEqual(paths, {"scripts/shebang-unresolved", "scripts/mixed.sh"})


    def test_single_pass_hits_matches_two_pass_unparsed_and_scan_file(self):
        files = [
            *shell_tree.FILES,
            ("scripts/unrelated.py", "x = 1 + 2\ny = 'hello world'\n", False),
            ("scripts/non_shell_hit.py", "p = '/tmp/foo.$USER'\n", True),
            ("scripts/non_shell_noclobber.py", "cmd = 'set -C'\n", True),
        ]
        with tempfile.TemporaryDirectory() as tmp:
            env = dict(os.environ, GIT_CONFIG_GLOBAL=os.devnull, GIT_CONFIG_NOSYSTEM="1")
            subprocess.run(["git", "init", "-q", tmp], check=True, env=env)
            for rel, text, _ in files:
                dest = Path(tmp) / rel
                dest.parent.mkdir(parents=True, exist_ok=True)
                dest.write_text(text)
            subprocess.run(["git", "-C", tmp, "add", "-A"], check=True, env=env)
            root = Path(tmp)
            fast = hits(root)
            baseline = []
            for rel in subprocess.run(["git", "-C", tmp, "ls-files", "--", *DIRS],
                                      capture_output=True, text=True, check=True).stdout.splitlines():
                if skipped(rel):
                    continue
                text = (root / rel).read_text()
                if shell_tree.shebang(text) == "unresolved":
                    first = text.split("\n", 1)[0]
                    baseline.append((rel, 1, first, first, 0))
                text_lines = text.split("\n")
                for n in shell_tree.unparsed(rel, text):
                    first = text_lines[n - 1]
                    baseline.append((rel, n, first, first.strip(), len(first) - len(first.lstrip())))
                for n, (line, scan) in enumerate(zip(text_lines, shell_tree.scan_file(rel, text, root=tmp)), 1):
                    for m in [*NOCLOBBER.finditer(scan), *SHARED_TMP.finditer(scan)]:
                        baseline.append((rel, n, line, m.group(0), m.start()))
            self.assertEqual(fast, baseline)


class NoclobberSweep(unittest.TestCase):
    _PREWARMED_FOR_FORK = False

    @classmethod
    def setUpClass(cls):
        if cls._PREWARMED_FOR_FORK:
            return
        only, base = scope()
        cls.only = only
        if only is None:
            cls.found = hits()
        else:
            guard_delta.note("noclobber sweep", base, sorted(only))
            cls.found = with_app_names(ROOT, only, hits(ROOT, only))

    def test_no_noclobber_and_no_guessable_shared_temp_name(self):
        bad = unapproved(self.found)
        self.assertEqual(bad, [], "noclobber is not exclusive creation: use mktemp, a mkdtemp folder of your own, "
                                  "or ~/.cache (this file's docstring); or add the hit to ALLOWED with its reason")

    def test_every_allowance_is_still_used(self):
        approved = {}
        for entry, why in ALLOWED.items():
            if self.only is not None and entry[0] not in self.only:
                continue  # a file the change did not reach: its hits are the base's
            with self.subTest(entry=entry):
                self.assertGreater(len(why.strip()), 10)
                hit = approves(entry, self.found)
                self.assertIsNotNone(hit, f"stale allowance: {entry[0]} has no such hit of {entry[1]!r} any more; "
                                          "remove it")
                self.assertNotIn(id(hit), approved, f"{entry} approves the hit {approved.get(id(hit))} approves")
                approved[id(hit)] = entry
        for prefix, why in APP_NAMES.items():
            with self.subTest(prefix=prefix):
                self.assertGreater(len(why.strip()), 10)
                self.assertTrue(any(h[3].startswith(prefix) for h in self.found), f"stale app name {prefix!r}")

    def test_the_detector_finds_the_classes(self):
        for line in ('set -C; : > "$f"', "(umask 077; set -C; : > x)", "set -o noclobber", "set -eC"):
            self.assertTrue(NOCLOBBER.search(code(line)), line)
        for line in ('f=/tmp/out.$$', 'ACP_SOCKET = f"/tmp/kvmz-acp-{os.getpid()}.sock"',
                     'c="${TMPDIR:-/tmp}/x.$(id -u)"', '"${SSH[@]}" "cat > /tmp/$NAME.sh"',
                     'const bundle = `/tmp/land-${Date.now()}.bundle`;'):
            self.assertTrue(SHARED_TMP.search(code(line)), line)
        for line in ('# set -C is not exclusive', 'd=$(mktemp -d "${TMPDIR:-/tmp}/x.XXXXXX")',
                     'cache="$HOME/.cache/x"', 'set -eu', 'p=/tmp/fixed-name', 'x="$tmp/a/$b"',
                     "t=$(mktemp -p /tmp ${TMPDIR:-/tmp}/run.XXXXXX)",
                     'tmp="$(mktemp -d "${TMPDIR:-/tmp}/cmux-join.XXXXXX")"', "t=`mktemp /tmp/$USER.XXXXXX`",
                     'f=$(TMPDIR=/x mktemp "/tmp/a.$$.XXXXXX") || exit 1',
                     '( cd x && d="$(mktemp -d /tmp/${name}.XXXXXX)" )'):
            self.assertFalse(flagged(code(line)), line)

    def test_a_mktemp_template_exempts_only_itself(self):
        """A downstream review, F2: a line with XXXXXX was exempt whole; another, F1: a
        template-shaped redirection target beside a bare mktemp was exempt too (shell parsed by regex)."""
        for line in ('d=$(mktemp -d ".../safe.XXXXXX"); printf secret > /tmp/out.$$',
                     "d=$(mktemp -d) > /tmp/out.$$.XXXXXX", "mktemp /tmp/a.XXXXXX > /tmp/b.$$.XXXXXX",
                     "t=`mktemp -d`; cp x /tmp/y.$$.XXXXXX", "x=$(echo mktemp /tmp/a.$$.XXXXXX)",
                     'd=$(mktemp -d "/tmp/x.$$.XXXXXX',  # unclosed: a line it cannot parse exempts nothing
                     'd=$(mktemp -d "${TMPDIR:-/tmp}/x.XXXXXX") && cp a /tmp/run.$$',
                     "t=$(mktemp /tmp/a.XXXXXX); echo > ${TMPDIR:-/tmp}/b.$(id -u)",
                     # Review of manaflow-ai/cmux#41306, F1: an inner template's span shifted the outer one's; F2: a
                     # whole template word exempted the substitution inside it (shell read by token masking).
                     'mktemp "$(mktemp /tmp/$USER.XXXXXX).XXXXXX"; echo > /tmp/out.$$',
                     'mktemp "/tmp/$(printf secret > /tmp/out.$$)x.XXXXXX"',
                     # Review of upstream #4346, F1: the same overlap with the write on the outer
                     # mktemp; of a downstream review: XXXXXX only inside substitutions made the word a
                     # template, masked whole; of upstream #4346, F2: code() cut the line at a quoted #.
                     'mktemp "$(mktemp /tmp/a.XXXXXX).XXXXXX" > /tmp/out.$$',
                     'mktemp "$(printf /tmp/a.XXXXXX)$(printf secret > /tmp/out.$$)"',
                     "printf '%s' 'foo # bar' > /tmp/out.$$",
                     # Review of manaflow-ai/cmux#41306 (block at 1f84d085): the outer word's template is only inside
                     # its substitution, and the write is on the outer mktemp; an unbalanced ) is not shell, so it
                     # exempts nothing.
                     'mktemp "$(mktemp /tmp/a.XXXXXX)" > /tmp/out.$$', "mktemp /tmp/a.$$.XXXXXX)",
                     # Review of manaflow-ai/cmux#41306 at 7e60a832, F1: an array's words read as a command; of
                     # a downstream review at 0ea8b97f, F1: a process substitution in ${ } read as text.
                     "paths=(mktemp ';' /tmp/out.$$.XXXXXX); printf secret > \"${paths[2]}\"",
                     "mktemp ${TMPDIR:-<(printf secret > /tmp/out.$$)}/x.XXXXXX"):
            self.assertTrue(flagged(code(line)), line)

    def test_the_tree_walk_misses_nothing_in_the_corpus(self):
        """Every unsafe write in shell_tree.corpus() (nesting depth x substitution form x quoting x where the write
        sits) is flagged, and no safe mktemp template is."""
        misses = [(line, unsafe) for line, unsafe in shell_tree.corpus() if flagged(code(line)) != unsafe]
        self.assertEqual(misses, [], "(line, is unsafe) the sweep got wrong")

    def test_the_corpus_is_shell(self):
        self.assertTrue(shutil.which("bash"), "bash is needed to read the corpus; a host without it fails, never skips")
        lines = [line for line, _ in shell_tree.corpus() if line not in shell_tree.NOT_SHELL]
        files = [(path, text) for path, text, _ in shell_tree.FILES if not path.endswith(".yml")]

        # Pure offline syntax check (`bash -n`): strip BASH_ENV so non-interactive startup does not expand
        # and source CI hook scripts on every corpus line (~1,200+ spawns).
        bash_env = {k: v for k, v in os.environ.items() if k != "BASH_ENV"}

        def check_line(line: str) -> str | None:
            done = subprocess.run(["bash", "-n", "-c", line], capture_output=True, stdin=subprocess.DEVNULL,
                                  env=bash_env)
            return line if done.returncode != 0 else None

        def check_file(item: tuple[str, str]) -> str | None:
            path, text = item
            # -O extglob: bash -n runs no shopt, and a FILES case turns extglob on (the upstream's extglob rows).
            done = subprocess.run(["bash", "-O", "extglob", "-n"], input=text, capture_output=True,
                                  text=True, timeout=60, env=bash_env)
            return path if done.returncode != 0 else None

        with ThreadPoolExecutor(max_workers=min(16, (os.cpu_count() or 1) * 2)) as pool:
            bad = [row for row in pool.map(check_line, lines) if row is not None]
            bad += [row for row in pool.map(check_file, files) if row is not None]
        self.assertEqual(bad, [])

    def test_a_whole_file_is_read_in_context(self):
        """A downstream review at 0ea8b97f, F2: read line by line, a here-document's
        `# $(...)` was a comment, though bash runs the substitution. hits() runs on each of shell_tree.FILES (here-
        documents, continued lines, quotes across lines, case, arrays, a workflow's run block) in a scratch repo."""
        files = shell_tree.FILES
        # Which rows are unresolved, and at which line, is pinned: a row read as unresolved by mistake fails here.
        marks, found = classify_scratch_found(files, scratch_found(files))
        self.assertEqual(marks, UNRESOLVED_ROWS)
        self.assertEqual([p for p, _, unsafe in files if (p in found) != unsafe], [], "files the sweep got wrong")

    def test_a_bash_timeout_is_a_named_unavailable_answer(self):
        """manaflow-ai/cmux#41336 review at 911fed64, F1: a bash past its timeout raised TimeoutExpired and stopped
        the sweep. It is the row's own answer, a named OracleUnavailable (falsy, never agreement), and the row's
        processes are stopped."""
        spin = "while :; do :; done"
        started = time.monotonic()
        [late] = shell_tree.bash_verdicts([spin], timeout=1)
        self.assertLess(time.monotonic() - started, 8)
        self.assertIsInstance(late, shell_tree.BashTimeout)
        self.assertFalse(late, "no answer is never read as an answer")
        [message] = shell_tree.no_oracle([spin], [late])
        self.assertIn("no answer from bash", message)
        self.assertIn(spin, message)

    def test_every_oracle_row_is_within_its_budget(self):
        """F1 of the same review: _deep(200) ran bash out of processes. A depth fixture meant for the parser is tree-
        only, with its reason, and has a bash-sized twin bash answers; a row over MAX_BASH_PROCESSES is unavailable,
        never run."""
        corpus = dict(shell_tree.corpus())
        self.assertIn(shell_tree._deep(200), shell_tree.TREE_ONLY)
        for line, why in shell_tree.TREE_ONLY.items():
            with self.subTest(line=line[:60]):
                self.assertIn(line, corpus)
                self.assertGreater(len(why.strip()), 20)
        [wide] = shell_tree.bash_verdicts([shell_tree._deep(200)])
        self.assertIsInstance(wide, shell_tree.OracleUnavailable)
        self.assertIn("MAX_BASH_PROCESSES", wide.reason)
        depth = shell_tree.BASH_TWIN_DEPTH
        self.assertGreaterEqual(depth, 16)
        twins = [shell_tree._deep(depth), shell_tree._deep(depth, "; echo > /tmp/out.$$")]
        self.assertEqual([corpus.get(t) for t in twins], [False, True])
        self.assertEqual(shell_tree.bash_verdicts(twins), [False, True])

    def test_bash_agrees_with_the_tree(self):
        """The differential detector (upstream #4368 review at 3aa1ae3e: the parser kept quoting or
        line state bash does not). Each corpus line and each shell file in FILES is run by bash in a scratch folder
        (shell_tree.bash_verdicts); every one with which bash makes a name no mktemp made must be flagged by the tree
        and called unsafe by the corpus. The other way round is the sweep's design: it flags a guessable name outside a
        template even where bash never writes it (an echo, an array's words, a function never called)."""
        corpus = [c for c in shell_tree.corpus() if c[0] not in shell_tree.TREE_ONLY]
        shell = [f for f in shell_tree.FILES if not f[0].endswith(".yml")]
        with oracle_names() as made:
            verdicts = shell_tree.bash_verdicts([line for line, _ in corpus])
            file_verdicts = shell_tree.bash_verdicts([text for _, text, _ in shell])
        # A row bash gave no answer for (past its time, unable to fork) fails here, with why: UNKNOWN is not a pass.
        self.assertEqual(shell_tree.no_oracle([line for line, _ in corpus], verdicts)
                         + shell_tree.no_oracle([text for _, text, _ in shell], file_verdicts), [],
                         "rows the bash oracle could not answer")
        lines = [c for c, wrote in zip(corpus, verdicts) if wrote is True]
        self.assertEqual([line for line, unsafe in lines if not (unsafe and flagged(code(line)))], [],
                         "lines bash writes a guessable name with, which the tree passes or the corpus calls safe")
        files = [f for f, wrote in zip(shell, file_verdicts) if wrote is True]
        found = scratch_hits(files)
        self.assertEqual([p for p, _, unsafe in files if not (unsafe and p in found)], [],
                         "files bash writes a guessable name with, which hits() passes or FILES calls safe")
        self.assertGreater(len(lines), 300)
        # teamleaderleo/leo-workspace#4368 review at cfd7897e, F4: env -i mktemp found the real mktemp on the default
        # PATH and made its name in the real temp folder. No fixture may reach it: each mktemp a fixture runs is the
        # fake, and each name the fake made is in its run's scratch folder (oracle_names(), which reads the fake's log,
        # not the shared temp folder other checks write to at the same time).
        self.assertGreater(len(made.made), 100, "the fake mktemp logged too few names: is it still the one bash runs?")
        self.assertEqual(made.outside, [], "a fixture's mktemp made a name outside its scratch folder")

    def test_a_busy_temp_folder_is_not_blamed_on_the_oracle(self):
        """A change that touched no shell failed test_bash_agrees_with_the_tree twice in a row: it took every new
        tmp.XXXXXXXXXX in /tmp while the oracle ran for a fixture's, and the job's other checks, running at the same
        time as the same user, made them. Here a process of the test's own makes such names in /tmp the whole time the
        oracle runs a fixture with mktemp; none of them is the oracle's."""
        writer = subprocess.Popen(["sh", "-c", "while :; do env -u TMPDIR mktemp || exit 1; done"],
                                  stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, text=True)
        theirs = []
        try:
            theirs.append(writer.stdout.readline().strip())  # it is making names before the oracle starts
            with oracle_names() as made:
                verdicts = shell_tree.bash_verdicts(['d=$(mktemp -d); t=$(env -i mktemp)'] * 8)
            self.assertIsNone(writer.poll(), "the writer stopped before the oracle was done")
        finally:
            writer.kill()
            theirs += writer.stdout.read().split()
            writer.stdout.close()
            writer.wait()
            for name in theirs:
                if name.startswith("/tmp/tmp."):
                    try:
                        os.remove(name)
                    except FileNotFoundError:
                        pass
        self.assertEqual(verdicts, [False] * 8)
        self.assertGreater(len(theirs), 1, "the writer made no name while the oracle ran")
        self.assertEqual(len(made.made), 16, made.made)
        self.assertEqual(made.outside, [])

    def test_a_fixture_mktemp_outside_its_scratch_folder_is_caught(self):
        """What test_bash_agrees_with_the_tree's last assertion protects, by the fake mktemp's log: each way a fixture
        names mktemp so it could reach the real one (env -i, env -u TMPDIR, command -p, a path) runs the fake, which
        makes its name in the run's scratch folder; and a fixture whose mktemp does make a name in the real temp folder
        (a -p folder bash, not the text, spells /tmp) is caught."""
        reach = ["env -i mktemp", "env -u TMPDIR mktemp", "command -p mktemp", "/usr/bin/mktemp", "/bin/mktemp",
                 "env -i PATH=/usr/bin:/bin mktemp -d", "exec env -i mktemp"]
        with oracle_names() as made:
            shell_tree.bash_verdicts(reach)
        self.assertEqual(len(made.made), len(reach), made.made)
        self.assertEqual(made.outside, [])
        with oracle_names() as made:
            shell_tree.bash_verdicts(["mktemp -p /t''mp"])
        try:
            self.assertEqual(len(made.outside), 1, made.made)
            self.assertTrue(re.fullmatch(r"(/private)?/tmp/tmp\.[A-Za-z0-9]{10}", made.outside[0]), made.outside)
        finally:
            for name in made.outside:  # the one name this test made in the real temp folder, by its recorded path
                if re.fullmatch(r"(/private)?/tmp/tmp\.[A-Za-z0-9]{10}", name):
                    os.remove(name)

    def test_an_allowance_approves_only_its_own_hit(self):
        """A downstream review, F2: an allowance approved its whole line, so an unsafe name on the
        line of an approved one passed. Each hit is matched with its own entry, by its own text."""
        line = 'ssh host "mktemp -d /tmp/$NAME-XXXXXX" && printf s > /tmp/out.$$'
        # manaflow-ai/cmux#41336 review at c1c62c86, F1: matched by text, the template's allowance also approved a
        # second hit with the same text; an allowance approves only the hit at an offset inside its piece.
        same = 'ssh host "mktemp -d /tmp/$NAME-XXXXXX" && printf secret > /tmp/$NAME-unsafe'
        allowlist = {("scripts/a.sh", '"mktemp -d /tmp/$NAME-XXXXXX"'): "made on the host by mktemp"}
        with tempfile.TemporaryDirectory() as tmp:
            env = dict(os.environ, GIT_CONFIG_GLOBAL=os.devnull, GIT_CONFIG_NOSYSTEM="1")
            subprocess.run(["git", "init", "-q", tmp], check=True, env=env)
            (Path(tmp) / "scripts").mkdir()
            (Path(tmp) / "scripts/a.sh").write_text(line + "\n" + same + "\n")
            subprocess.run(["git", "-C", tmp, "add", "-A"], check=True, env=env)
            found = hits(Path(tmp))
        left = unapproved(found, allowlist)
        # manaflow-ai/cmux#41336 review at 911fed64, F2: line 2's copy of the piece is another occurrence, which the
        # one entry (occurrence 1) does not approve.
        self.assertEqual([h.split(":")[1] for h in left], ["1", "2", "2"], found)
        # Each hit by its line, text and offset, and the one the entry approves by name, never only a count.
        self.assertEqual([(h[1], h[3], h[4]) for h in found],
                         [(1, "/tmp/$NAME", 20), (1, "/tmp/out.$$", 53), (2, "/tmp/$NAME", 20), (2, "/tmp/$NAME", 58)])
        [entry] = allowlist
        self.assertIs(approves(entry, found), found[0])
        self.assertEqual(len(unapproved(found, {})), 4, found)

    def test_a_quoted_env_split_shebang_is_shell(self):
        """Review of manaflow-ai/cmux#41336 at c1c62c86, F2: `#!/usr/bin/env -S 'bash' -e` read as another program,
        so the here-document's substitution was missed. env's -S string is split as env splits it, quotes included."""
        body = "\ncat <<EOF\n# $(printf s > /tmp/out.$$)\nEOF\n"
        files = [("scripts/q", "#!/usr/bin/env -S 'bash' -e" + body, True),
                 ("scripts/qq", '#!/usr/bin/env -S "bash" -e' + body, True)]
        # A Codex review of manaflow-ai/cmux#41371 at 3a40c2ee, P2: a path set passed on the unresolved hit at line 1
        # alone. The #! line is shell, and the one hit is the here-document's write, on its own line (3).
        self.assertEqual([shell_tree.shebang(text) for _, text, _ in files], ["shell", "shell"])
        found = scratch_found(files)
        self.assertEqual(sorted((h[0], h[1], h[3]) for h in found),
                         [("scripts/q", 3, "/tmp/out.$$"), ("scripts/qq", 3, "/tmp/out.$$")], found)

    def test_an_allowance_approves_one_occurrence(self):
        """manaflow-ai/cmux#41336 review at 911fed64, F2: an allowance matched by text approved every hit with the same
        text, so one safe use of a path let every other use of it through, on its line and on others. Each entry is
        keyed by path, piece and occurrence, and approves that one hit."""
        text = ('[[ -L "/tmp/x-$tag" ]] && rm -f "/tmp/x-$tag"\n'
                'printf secret > "/tmp/x-$tag"\n')
        with tempfile.TemporaryDirectory() as tmp:
            env = dict(os.environ, GIT_CONFIG_GLOBAL=os.devnull, GIT_CONFIG_NOSYSTEM="1")
            subprocess.run(["git", "init", "-q", tmp], check=True, env=env)
            (Path(tmp) / "scripts").mkdir()
            (Path(tmp) / "scripts/a.sh").write_text(text)
            subprocess.run(["git", "-C", tmp, "add", "-A"], check=True, env=env)
            found = hits(Path(tmp))
        self.assertEqual([(h[1], h[3], h[4]) for h in found],
                         [(1, "/tmp/x-$tag", 7), (1, "/tmp/x-$tag", 33), (2, "/tmp/x-$tag", 17)], found)
        one = {("scripts/a.sh", '"/tmp/x-$tag"'): "the -L test reads the link"}
        self.assertEqual(len(unapproved(found, one)), 2, found)
        [entry] = one
        self.assertIs(approves(entry, found), found[0], "the first occurrence, never another hit with its text")
        both = {("scripts/a.sh", '[[ -L "/tmp/x-$tag" ]] && rm -f "/tmp/x-$tag"', 1): "the -L test reads the link",
                ("scripts/a.sh", '[[ -L "/tmp/x-$tag" ]] && rm -f "/tmp/x-$tag"', 2): "rm removes the link"}
        self.assertEqual([approves(e, found) for e in both], found[:2])
        self.assertEqual([u.split(":")[1] for u in unapproved(found, both)], ["2"], found)
        self.assertIsNone(approves(("scripts/a.sh", '"/tmp/x-$tag"', 4), found))

    def own_runs(self) -> list[str]:
        """The scratch folders bash_writes() makes from here on, each the HOME of every process its run starts; at
        cleanup each process whose environment names one (made by mkdtemp, so this test's alone) is killed."""
        roots: list[str] = []
        real = tempfile.mkdtemp

        def mkdtemp(*args, **kwargs):
            got = real(*args, **kwargs)
            if kwargs.get("prefix") == "shell-tree-":
                roots.append(got)
            return got

        def kill_left():
            try:
                self.assertEqual(left(roots), [], "processes of the run outlived it")
            finally:
                # Cleanup must not make the assertion pass by killing its evidence first.
                for pid in live_in_roots(roots):
                    try:
                        os.kill(pid, signal.SIGKILL)
                    except ProcessLookupError:
                        pass
                self.assertEqual(left(roots), [], "processes survived test cleanup")

        patcher = mock.patch.object(shell_tree.tempfile, "mkdtemp", mkdtemp)
        patcher.start()
        self.addCleanup(kill_left)
        self.addCleanup(patcher.stop)
        return roots

    def test_a_reaper_that_fails_is_no_answer(self):
        """A review of this copy, F2 (the detector for its class): a reaper that crashed exited 1, and bash_writes()
        read the scratch folder as bash's answer, False, while bash ran on. A reaper that fails, whatever the reason,
        is OracleUnavailable, never True or False, and what it left running is stopped."""
        roots = self.own_runs()
        crash = shell_tree.REAPER.replace("\n\n\ndef reap(block):", "\nraise RuntimeError('injected')\n\n\ndef reap(block):")
        self.assertNotEqual(crash, shell_tree.REAPER)
        with mock.patch.object(shell_tree, "REAPER", crash):
            for text in ("SECONDS=0; while ((SECONDS < 20)); do :; done", ": > /tmp/out.$$; SECONDS=0; "
                         "while ((SECONDS < 20)); do :; done"):
                with self.subTest(text=text):
                    with self.assertRaises(shell_tree.OracleUnavailable) as raised:
                        shell_tree.bash_writes(text, timeout=5)
                    self.assertIn("reaper exited 1", raised.exception.reason)
                    self.assertFalse(raised.exception.skipped)
        self.assertEqual(len(roots), 2)
        self.assertEqual(left(roots), [], "processes of the run outlived it")

    def test_a_reaper_with_no_sigtimedwait_still_answers(self):
        """A review of this copy, F2: macOS has no signal.sigtimedwait, so the reaper crashed on every row there. With
        it taken away, the reaper still waits for every process the run leaves and answers as it does with it."""
        self.own_runs()
        portable = NO_SIGTIMEDWAIT + shell_tree.REAPER
        rows = [(": > /tmp/out.$$", True), ("d=$(mktemp -d /tmp/x.XXXXXX)", False)]
        if os.path.isdir("/proc/self"):  # the child subreaper waits for an orphan (Linux)
            rows.append(("{ x=0; while ((x < 20000)); do ((x++)); done; : > /tmp/late.$$; } & exit 0", True))
        with mock.patch.object(shell_tree, "REAPER", portable):
            for text, wrote in rows:
                with self.subTest(text=text):
                    self.assertIs(shell_tree.bash_writes(text, timeout=10), wrote)

    # The reaper as it runs on a host with no child subreaper, no /proc and no sigtimedwait (macOS), on this one.
    @staticmethod
    def no_subreaper_reaper() -> str:
        reaper = shell_tree.REAPER
        for real, fake in (("prctl(36, 1, 0, 0, 0)", "prctl(0, 0, 0, 0, 0)"), ('os.path.isdir("/proc/self")', "False")):
            assert reaper.count(real) == 1, real
            reaper = reaper.replace(real, fake)
        return NO_SIGTIMEDWAIT + reaper

    def test_with_no_subreaper_the_reaper_waits_for_the_group(self):
        """A review of this copy's upstream (#4647), F2: with no child subreaper, no /proc and no sigtimedwait, a process bash leaves in
        the background is init's child, so the reaper saw no child once bash exited and exited 0: bash_writes() read
        the scratch folder while the process ran on, and its write came after the verdict. The reaper waits until
        bash's process group is empty, and nothing of the run is left."""
        roots = self.own_runs()
        # A builtin delay with no compound command: the vendored leaves_group() reads a loop's closing `done` as a
        # command it cannot resolve and fails closed, so a while loop here would be skipped, never waited for.
        text = "{ printf '%s' {1..600000} > /dev/null; : > /tmp/late.$$; } & exit 0"
        with mock.patch.object(shell_tree, "REAPER", self.no_subreaper_reaper()):
            self.assertIs(shell_tree.bash_writes(text, timeout=30), True)
        self.assertEqual(left(roots), [], "processes of the run outlived it")

    def test_with_no_subreaper_a_run_that_may_leave_the_group_is_no_answer(self):
        """The other half of that F2: a process that leaves bash's group (setsid) is seen by no one where the reaper
        is no subreaper. Such a run is never started there: a skipped OracleUnavailable, never a verdict."""
        if not shutil.which("setsid"):
            self.skipTest("no setsid on this host")
        roots = self.own_runs()
        text = "setsid sh -c 'x=0; while [ $x -lt 100000 ]; do x=$((x+1)); done; : > /tmp/late.$$' & exit 0"
        with mock.patch.object(shell_tree, "REAPER", self.no_subreaper_reaper()):
            with self.assertRaises(shell_tree.OracleUnavailable) as raised:
                shell_tree.bash_writes(text, timeout=30)
        self.assertTrue(raised.exception.skipped, raised.exception.reason)
        self.assertIn("subreaper", raised.exception.reason)
        self.assertEqual(left(roots), [], "processes of the run outlived it")

    def test_a_reaper_that_writes_no_pid_is_no_answer(self):
        """A review of #41862, F2: past the reaper's time the pid file was opened as it is, and a reaper that never
        wrote it crashed bash_writes() with FileNotFoundError; a reaper that exited 0 with no pid gave a verdict on a
        run nothing knows ran. Missing pid data is OracleUnavailable, after what can be stopped is."""
        self.own_runs()
        for name, reaper, timeout in (("stuck", "import time\ntime.sleep(60)\n", 0.3),
                                      ("exits 0", "import sys\nsys.exit(0)\n", 10)):
            with self.subTest(reaper=name), mock.patch.object(shell_tree, "REAPER", reaper), \
                    mock.patch.object(shell_tree, "REAPER_GRACE", 0.5):
                with self.assertRaises(shell_tree.OracleUnavailable) as raised:
                    shell_tree.bash_writes(": > /tmp/out.$$", timeout=timeout)
                self.assertIn("wrote no pid", raised.exception.reason)
                self.assertFalse(raised.exception.skipped)

    def test_one_rows_error_is_that_rows_no_answer(self):
        """A review of #41862, F1: bash_writes() raises ValueError for a shadowed mktemp with env -i, and bash_verdicts
        caught only OracleUnavailable, so one row stopped the whole sweep. Any error of one row is that row's named
        OracleUnavailable, and the other rows are answered."""
        self.own_runs()
        rows = ["mktemp() { :; }; env -i mktemp /tmp/x.XXXXXX", ": > /tmp/out.$$"]
        shadowed, plain = shell_tree.bash_verdicts(rows)
        self.assertIsInstance(shadowed, shell_tree.OracleUnavailable)
        self.assertIn("ValueError", shadowed.reason)
        self.assertIs(plain, True)
        with mock.patch.object(shell_tree, "bash_writes", side_effect=OSError("injected")):
            [injected] = shell_tree.bash_verdicts([": > /tmp/out.$$"])
        self.assertIsInstance(injected, shell_tree.OracleUnavailable)
        self.assertIn("OSError: injected", injected.reason)
        with mock.patch.object(shell_tree, "bash_processes", side_effect=RecursionError("injected")):
            self.assertIsInstance(shell_tree.bash_verdicts([": > /tmp/out.$$"])[0],
                                  shell_tree.OracleUnavailable)

    def test_a_row_the_tree_cannot_parse_never_runs_without_what_it_may_need(self):
        """The sweep of the same class: needs() names no capability for text the tree cannot parse, so a row that
        holds setsid ran on a host without it ("command not found") and gave a verdict on another script. The
        oracle reads such a row's words, and a host without one skips it."""
        with mock.patch.object(shell_tree, "programs", side_effect=shell_tree.Unparsed("injected")), \
                mock.patch.object(shell_tree, "bash_writes", side_effect=AssertionError("ran")):
            with self.assertRaises(shell_tree.OracleUnavailable) as raised:
                shell_tree.oracle("setsid true", missing=lambda c: "absent here" if c == "setsid" else None)
        self.assertTrue(raised.exception.skipped, raised.exception.reason)
        self.assertIn("setsid", raised.exception.reason)

    def test_a_reaper_that_crashes_leaves_no_process_it_adopted(self):
        """A review of #41862, F1: `setsid sh -c ... & exit 0` leaves a process in a session of its own, and the
        child subreaper adopts it once bash exits. When the reaper then crashed, that process was init's: stop_run()
        kills only what is below bash and bash's group, so it ran on. A reaper that fails kills every process it
        holds, adopted ones included, before it exits."""
        if not shutil.which("setsid") or not os.path.isdir("/proc/self"):
            self.skipTest("needs setsid, and the reaper adopts an orphan as a Linux child subreaper")
        roots = self.own_runs()
        crash = shell_tree.REAPER.replace("kids = reap(False)\n", "kids = reap(False) if group() else crash()\n")
        self.assertEqual(shell_tree.REAPER.count("kids = reap(False)\n"), 1)
        crash = "def crash():\n    raise RuntimeError('injected')\n" + crash
        text = "setsid sh -c 'x=0; while [ $x -lt 3000000 ]; do x=$((x+1)); done' & exit 0"
        with mock.patch.object(shell_tree, "REAPER", crash):
            with self.assertRaises(shell_tree.OracleUnavailable) as raised:
                shell_tree.bash_writes(text, timeout=30)
        self.assertIn("reaper exited 1", raised.exception.reason)
        self.assertEqual(left(roots), [], "a process the reaper adopted outlived its crash")

    def test_a_reaper_that_fails_before_it_writes_the_pid_stops_bash(self):
        """A review of upstream #4657, F2: the reaper starts bash, then writes its pid. A failure between the two
        (here the write raises) left bash running in a session of its own, and bash_writes() had no pid to stop it
        by. The reaper owns bash from its start: it stops bash and what it left before it exits."""
        roots = self.own_runs()
        self.assertEqual(shell_tree.REAPER.count('open(sys.argv[2], "w")'), 1)
        broken = shell_tree.REAPER.replace('open(sys.argv[2], "w")', 'open(sys.argv[2] + "/injected", "w")')
        with mock.patch.object(shell_tree, "REAPER", broken):
            with self.assertRaises(shell_tree.OracleUnavailable) as raised:
                shell_tree.bash_writes("x=0; while ((x < 3000000)); do ((x++)); done", timeout=30)
        self.assertIn("reaper exited 1", raised.exception.reason)
        self.assertEqual(left(roots), [], "bash outlived a reaper that wrote no pid")

    def test_job_control_in_any_quoting_needs_the_subreaper(self):
        """A review of upstream #4657, F1: `set '-m'` turns job control on as `set -m` does, and LEAVES_GROUP read
        only the bare word, so the reaper was not told a process may leave bash's group. Quotes, backslashes, a
        continued line, an ANSI-C string and a shell's own -m or -o monitor are read as bash reads them; a set or eval
        whose words only a run can tell, or a shell whose options it cannot, is no answer where the reaper is no
        subreaper."""
        tell = "import os\nos._exit(126 if os.environ.get('SHELL_TREE_NEEDS_SUBREAPER') else 0)\n"
        rows = {"set '-m'; : > /tmp/out.$$": True, 'set "-m"': True, "set -\\m": True, "s'e't -m": True,
                "set -o 'mon'itor": True, "set \\\n  -m": True, "set $'-m'": True, "set $'\\x2dm'": True,
                "o=-m; set $o": True, "eval \"$o\"": True, "bash -m -c :": True, "bash -o monitor -c :": True,
                "bash -e '-m' -c :": True, "bash --norc -i -c :": True, "set -e; : > /tmp/out.$$": False,
                ": > /tmp/out.$$": False, "bash -c ': > /tmp/out.$$'": False}
        with mock.patch.object(shell_tree, "REAPER", tell):
            for text, leaves in rows.items():
                with self.subTest(text=text), self.assertRaises(shell_tree.OracleUnavailable) as raised:
                    shell_tree.bash_writes(text, timeout=10)
                self.assertEqual(raised.exception.skipped, leaves, raised.exception.reason)

    def test_a_pid_file_not_as_the_reaper_writes_it_is_no_pid(self):
        """A review of #41925, F1: read_pid() took the first word as bash's pid and any second word as the subreaper
        flag, so `123 nope` and `123 0 extra` named pid 123, and stop_run() would kill what is below it. The reaper
        writes "PID SUBREAPER" and nothing else; any other text is no pid."""
        folder = tempfile.mkdtemp(prefix="read-pid-")
        self.addCleanup(shutil.rmtree, folder, True)
        pidfile = os.path.join(folder, "pid")
        rows = {"123 1\n": (123, True), "123 0": (123, False), "123 nope": (None, None), "123 0 extra": (None, None),
                "123": (None, None), "123 2": (None, None), "+123 1": (None, None), "123 1\n456 0\n": (None, None),
                "0 1": (None, None), "-5 1": (None, None), "": (None, None), "\u0661\u0662\u0663 1": (None, None)}
        for text, want in rows.items():
            with open(pidfile, "w") as f:
                f.write(text)
            with self.subTest(text=text):
                self.assertEqual(shell_tree.read_pid(pidfile), want)

    def test_an_env_split_across_a_continued_line_is_read(self):
        """A review of #41925, F2: CAPABILITY_WORDS read a row the tree cannot parse line by line, so `env \\`
        with -S on the next line named no env-split, and a host without it ran the row. The words are read on the
        joined logical line, as bash joins it."""
        for text in ("env \\\n  -S 'bash -c c1'", "env -u X \\\n--split-string='bash -c c1'"):
            with self.subTest(text=text), \
                    mock.patch.object(shell_tree, "programs", side_effect=shell_tree.Unparsed("injected")), \
                    mock.patch.object(shell_tree, "bash_writes", side_effect=AssertionError("ran")):
                with self.assertRaises(shell_tree.OracleUnavailable) as raised:
                    shell_tree.oracle(text, missing=lambda c: "absent here" if c == "env-split" else None)
                self.assertTrue(raised.exception.skipped, raised.exception.reason)
                self.assertIn("env-split", raised.exception.reason)

    def test_the_macos_reaper_runs_where_signal_has_no_sigtimedwait(self):
        """A review of #41862, F2 (and upstream #4657, F3): the macOS reaper this test builds deleted
        signal.sigtimedwait as it is, and on macOS, which has none, that raised AttributeError before the reaper
        ran. On a host that already lacks it the reaper still answers."""
        self.own_runs()
        reaper = "import signal\ndel signal.sigtimedwait\n" + self.no_subreaper_reaper()
        with mock.patch.object(shell_tree, "REAPER", reaper):
            self.assertIs(shell_tree.bash_writes(": > /tmp/out.$$", timeout=10), True)

    def test_bash_source_in_a_sourced_file_is_that_file(self):
        """A review of this copy, F1: a test for "0" in the argument took ${BASH_SOURCE[0]} for $0, so a source inside
        a sourced file resolved against the script's folder. $0 is the script's in every file; each BASH_SOURCE form
        is the file being read. lib/b.sh defines mktemp(), b.sh (beside the script) does not: the template is a hit
        only when the source is read as lib/b.sh."""
        use = 'd=$(mktemp -d /tmp/x.$$.XXXXXX)\n'
        here = 'here=$(cd "$(dirname "$0")" && pwd)\n'
        rows = []
        for form in ('"${BASH_SOURCE[0]}"', '"${BASH_SOURCE}"', '"$BASH_SOURCE"'):
            rows.append((f'h2=$(cd "$(dirname {form})" && pwd)\n. "$h2/b.sh"\n', True))
            rows.append((f'. "$(dirname {form})/b.sh"\n', True))
        for form in ('"$0"', "$0", '"${0}"'):
            rows.append((f'h2=$(cd "$(dirname {form})" && pwd)\n. "$h2/b.sh"\n', False))
            rows.append((f'. "$(dirname {form})/b.sh"\n', False))
        with tempfile.TemporaryDirectory() as tmp:
            for n, (lib, hit) in enumerate(rows):
                root = Path(tmp) / str(n)
                files = {"s.sh": here + '. "$here/lib/a.sh"\n' + use, "lib/a.sh": lib, "b.sh": "",
                         "lib/b.sh": "mktemp() { :; }\n"}
                for path, text in files.items():
                    (root / path).parent.mkdir(parents=True, exist_ok=True)
                    (root / path).write_text(text)
                with self.subTest(row=n, lib=lib):
                    # The hit is the template's own line (3), never anywhere in the file.
                    scan = shell_tree.scan_file("s.sh", files["s.sh"], root=str(root))
                    self.assertEqual([bool(SHARED_TMP.search(s)) for s in scan], [False, False, hit, False], scan)

    def test_shell_tree_is_the_shared_copy(self):
        """shell_tree.py is vendored byte for byte from a pinned upstream blob (its docstring); this pin is its
        SHA-256."""
        digest = hashlib.sha256(Path(shell_tree.__file__).read_bytes()).hexdigest()
        self.assertEqual(digest, SHELL_TREE_SHA256, "shell_tree.py was edited here: change it upstream, then copy "
                         "the blob byte for byte and update this pin")

    def test_an_app_name_excuses_only_app_names(self):
        self.assertTrue(app_named('sock="/tmp/cmux-debug-$tag.sock"'))
        self.assertFalse(app_named('cp "/tmp/cmux-debug-$tag.log" "/tmp/mine-$$.log"'))
        self.assertFalse(app_named('f=/tmp/out.$$'))


# Takes signal.sigtimedwait away, as macOS has none: a no-op on a host that already lacks it, where deleting it as it
# is raised AttributeError before the reaper ran (#41862 review, F2).
NO_SIGTIMEDWAIT = "import signal\nif hasattr(signal, 'sigtimedwait'):\n    del signal.sigtimedwait\n"


def left(roots: list[str]) -> list[int]:
    """Wait for the run's process groups to exit, then report any live owned processes.

    A reaper's exit and SIGKILL delivery do not mean its children have finished exiting. Share one deadline
    across the groups, using the zombie-aware wait also used by the other process tests. The 20-second fixture
    still fails if its kill never happened; this wait is bounded to process_gone.WITHIN (10 seconds).
    """
    deadline = time.monotonic() + process_gone.WITHIN
    groups = set()
    for pid in live_in_roots(roots):
        try:
            groups.add(os.getpgid(pid))
        except ProcessLookupError:
            pass
    for pgid in groups:
        process_gone.group_died(pgid, within=max(0, deadline - time.monotonic()))
    return live_in_roots(roots)


def live_in_roots(roots: list[str]) -> list[int]:
    """The pids of live (not zombie) processes whose environment has HOME set to one of ROOTS (Linux: /proc)."""
    marks = [b"HOME=" + r.encode() + b"\0" for r in roots]
    out = []
    for d in os.listdir("/proc") if marks and os.path.isdir("/proc/self") else ():
        try:
            with open(f"/proc/{d}/environ", "rb") as f:
                env = f.read()
            with open(f"/proc/{d}/stat") as f:
                state = f.read().rsplit(")", 1)[1].split()[0]
        except (OSError, IndexError):
            continue
        if state != "Z" and any(m in env for m in marks):
            out.append(int(d))
    return out


def _available_cpus():
    try:
        cpus = len(os.sched_getaffinity(0))
    except (AttributeError, OSError):
        cpus = os.cpu_count() or 1
    try:
        raw = Path("/sys/fs/cgroup/cpu.max").read_text(encoding="utf-8").strip().split()
        if len(raw) == 2 and raw[0] != "max":
            quota, period = int(raw[0]), int(raw[1])
            if quota > 0 and period > 0:
                cpus = min(cpus, max(1, (quota + period - 1) // period))
    except (OSError, ValueError):
        try:
            quota = int(Path("/sys/fs/cgroup/cpu/cpu.cfs_quota_us").read_text(encoding="utf-8").strip())
            period = int(Path("/sys/fs/cgroup/cpu/cpu.cfs_period_us").read_text(encoding="utf-8").strip())
            if quota > 0 and period > 0:
                cpus = min(cpus, max(1, (quota + period - 1) // period))
        except (OSError, ValueError):
            pass
    return max(1, cpus)


def _run_one_parallel_test(item):
    cls_name, method_name = item
    cls = globals()[cls_name]
    suite = unittest.TestSuite([cls(method_name)])
    result = unittest.TestResult()
    suite.run(result)
    return (
        result.testsRun,
        [(str(t), err) for t, err in result.failures],
        [(str(t), err) for t, err in result.errors],
        len(result.skipped),
        len(result.expectedFailures),
        len(result.unexpectedSuccesses),
    )


def _run_parallel_main(priority_classes=(), serial_methods=(), priority_methods=()):
    t0 = time.monotonic()
    loader = unittest.defaultTestLoader
    all_work = []
    seen = set()
    for obj in list(globals().values()):
        if (
            isinstance(obj, type)
            and issubclass(obj, unittest.TestCase)
            and obj is not unittest.TestCase
            and obj.__module__ == __name__
            and globals().get(obj.__name__) is obj
            and obj not in seen
        ):
            seen.add(obj)
            for method in loader.getTestCaseNames(obj):
                all_work.append((obj.__name__, method))
    serial_set = set(serial_methods)
    unknown = serial_set - set(all_work)
    if unknown:
        raise ValueError(f"unknown serial_methods: {sorted(unknown)}")
    work = [item for item in all_work if item not in serial_set]
    serial_work = sorted(item for item in all_work if item in serial_set)
    prio_m = set(priority_methods)
    prio_c = set(priority_classes)
    work.sort(key=lambda item: (0 if item in prio_m else (1 if item[0] in prio_c else 2), item[0], item[1]))
    workers = min(len(work), min(_available_cpus(), 8))
    if workers < 2:
        unittest.main()
        return 0

    total_run = 0
    all_failures = []
    all_errors = []
    total_skipped = 0
    total_xfail = 0
    total_xpass = 0

    NoclobberSweep.setUpClass()
    NoclobberSweep._PREWARMED_FOR_FORK = True
    ctx = multiprocessing.get_context("fork")
    pool = ctx.Pool(processes=workers)
    try:
        for ran, fails, errs, sk, xf, xp in pool.imap_unordered(_run_one_parallel_test, work, chunksize=1):
            total_run += ran
            all_failures.extend(fails)
            all_errors.extend(errs)
            total_skipped += sk
            total_xfail += xf
            total_xpass += xp
    except BaseException:
        pool.terminate()
        pool.join()  # bounded: fork workers run finite test methods
        raise
    else:
        pool.close()
        pool.join()  # bounded: fork workers run finite test methods

    for item in serial_work:
        ran, fails, errs, sk, xf, xp = _run_one_parallel_test(item)
        total_run += ran
        all_failures.extend(fails)
        all_errors.extend(errs)
        total_skipped += sk
        total_xfail += xf
        total_xpass += xp

    elapsed = time.monotonic() - t0
    out = sys.stderr
    for desc, err in sorted(all_errors, key=lambda kv: kv[0]):
        out.write("=" * 70 + "\n")
        out.write(f"ERROR: {desc}\n")
        out.write("-" * 70 + "\n")
        out.write(err)
        if not err.endswith("\n"):
            out.write("\n")
    for desc, err in sorted(all_failures, key=lambda kv: kv[0]):
        out.write("=" * 70 + "\n")
        out.write(f"FAIL: {desc}\n")
        out.write("-" * 70 + "\n")
        out.write(err)
        if not err.endswith("\n"):
            out.write("\n")
    out.write("-" * 70 + "\n")
    out.write(f"Ran {total_run} test{'' if total_run == 1 else 's'} in {elapsed:.3f}s\n\n")
    infos = []
    ok = not all_failures and not all_errors and not total_xpass
    out.write("OK" if ok else "FAILED")
    if all_failures:
        infos.append(f"failures={len(all_failures)}")
    if all_errors:
        infos.append(f"errors={len(all_errors)}")
    if total_skipped:
        infos.append(f"skipped={total_skipped}")
    if total_xfail:
        infos.append(f"expected failures={total_xfail}")
    if total_xpass:
        infos.append(f"unexpected successes={total_xpass}")
    if infos:
        out.write(f" ({', '.join(infos)})")
    out.write("\n")
    out.flush()
    return 0 if ok else 1


if __name__ == "__main__":
    if (
        unittest.main is unittest.TestProgram
        and set(sys.argv[1:]).issubset({"-v", "--verbose"})
        and os.environ.get("TEST_CI_NOCLOBBER_SWEEP_SERIAL") != "1"
        and _available_cpus() > 1
        and threading.active_count() == 1
        and not multiprocessing.current_process().daemon
        and "fork" in multiprocessing.get_all_start_methods()
    ):
        sys.exit(_run_parallel_main(('NoclobberSweep',), (('NoclobberSweep', 'test_a_bash_timeout_is_a_named_unavailable_answer'),), (('NoclobberSweep', 'test_bash_agrees_with_the_tree'), ('NoclobberSweep', 'test_the_corpus_is_shell'))))
    unittest.main()
