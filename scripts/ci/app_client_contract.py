#!/usr/bin/env python3
"""The app-to-client contract: every `cmux` subcommand the Mac app spawns, and whether a client serves them.

Why: NIGHTLY 4633054079301 bundled a cmux-tui client older than its app. The client passed the daemon
capability check and predated `cmux carrier supervise-hub`, so the app's child exited 64 and no Cloud machine
connected. The capability list names wire features; nothing named the CLI words the app spawns.

cmux-tui/spec/app-client-contract.json is that list:
  contract_version  bumped when a listed command changes its arguments or its output in a way an older
                    client cannot serve; a client below the app's version is refused.
  commands          the leading words of every argv literal in the app's Swift that runs the bundled client.
  commands_built    commands whose argv is built from parts (no literal to scan), kept by hand; the carrier
                    children of cmux-tui/spec/fixtures/carrier-child-argv.json are held here by a Rust test.
  not_client        argv-shaped literals the scan finds that are not the bundled client (gh, claude, key
                    names). Listed so a new literal has to be put on one side.
The client compiles the file in and prints it: `cmux --contract` (cmux-tui client_contract.rs).

  app_client_contract.py scan [--repo DIR]            print the leads the scan finds, one per line
  app_client_contract.py check [--repo DIR]           exit 1 when a lead is in neither list, or a listed one is gone
  app_client_contract.py serves --binary CMUX [--repo DIR]
        exit 0 when `CMUX --contract` has every command of DIR's list at DIR's contract_version or newer;
        1 with `missing=<comma list>` when it does not (a client with no --contract lacks all of it); 2 on a
        list that cannot be read.
  app_client_contract.py covers --client-commit SHA [--repo DIR]
        the same answer from git alone, before a download: the list at SHA (the client's source commit)
        against DIR's. 1 when SHA's list lacks a command or has no list; 2 when SHA's objects are not here.
  app_client_contract.py digest [--rev REV] [--repo DIR]
        sha256 of the list file in DIR, or at REV. The bundle step writes it to cmux-tui.version
        (contract_serves=) once `serves` passed; require-app-cmux-tui-tree.sh compares it to the app commit's.
"""
from __future__ import annotations

import argparse
import hashlib
import json
import re
import subprocess
import sys
from pathlib import Path
import os  # noqa: E402
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))  # this script's siblings, under `python3 -I` too
from ci_process_tree import run_bounded  # noqa: E402

SPEC = "cmux-tui/spec/app-client-contract.json"
SOURCES = "Packages/macOS/CmuxNext/Sources"
ARGV_LINE = re.compile(r"(?i)arg(ument)?s|argv|command")
LITERAL = re.compile(r'\[\s*((?:"[^"\\\n]*"\s*,\s*)*"[^"\\\n]*")')
WORD = re.compile(r"^[a-z_][a-z0-9_-]*$")
LEAD_WORDS = 3


def leads_of(text: str, roots: set[str]) -> set[str]:
    """The argv leads in one Swift source: the first literal words (at most LEAD_WORDS, after a leading
    "--json") of each string array on a line that names arguments. A lead counts when it has two or more
    words, starts with `__` (a private mode of the client), or is one word that is already a client root."""
    found: set[str] = set()
    for line in text.splitlines():
        if line.lstrip().startswith("//") or not ARGV_LINE.search(line):
            continue
        for match in LITERAL.finditer(line):
            if line[match.end():].lstrip().startswith(":"):
                continue  # a dictionary literal
            tokens = re.findall(r'"([^"]*)"', match.group(1))
            while tokens and tokens[0] == "--json":
                tokens = tokens[1:]
            lead: list[str] = []
            for token in tokens:
                if not WORD.match(token) or len(lead) == LEAD_WORDS:
                    break
                lead.append(token)
            if not lead:
                continue
            if len(lead) >= 2 or lead[0].startswith("__") or lead[0] in roots:
                found.add(" ".join(lead))
    return found


def load(repo: Path) -> dict:
    spec = json.loads((repo / SPEC).read_text())
    for key in ("commands", "commands_built", "not_client"):
        if not isinstance(spec.get(key), list) or not all(isinstance(item, str) for item in spec[key]):
            raise ValueError(f"{SPEC}: {key} must be a list of strings")
    if not isinstance(spec.get("contract_version"), int) or spec["contract_version"] < 1:
        raise ValueError(f"{SPEC}: contract_version must be a whole number, 1 or more")
    return spec


def scan(repo: Path, roots: set[str]) -> dict[str, str]:
    """lead -> the first file that has it."""
    listed = subprocess.run(["git", "-C", str(repo), "ls-files", "-z", "--", SOURCES],
                            capture_output=True, check=True).stdout.decode().split("\0")
    where: dict[str, str] = {}
    for name in sorted(n for n in listed if n.endswith(".swift")):
        try:
            text = (repo / name).read_text(errors="replace")
        except OSError:
            continue
        for lead in leads_of(text, roots):
            where.setdefault(lead, name)
    return where


def roots_of(spec: dict) -> set[str]:
    return {command.split()[0] for command in spec["commands"] + spec["commands_built"]}


def problems_of(repo: Path) -> tuple[dict, list[str]]:
    spec = load(repo)
    commands, built, other = set(spec["commands"]), set(spec["commands_built"]), set(spec["not_client"])
    problems: list[str] = []
    for key in ("commands", "commands_built", "not_client"):
        if spec[key] != sorted(set(spec[key])):
            problems.append(f"{key} must be sorted, each entry once")
    for both in sorted((commands | built) & other):
        problems.append(f"`{both}` is in not_client and in the commands")
    where = scan(repo, roots_of(spec))
    for lead in sorted(set(where) - commands - built - other):
        problems.append(
            f"`{lead}` ({where[lead]}) is in neither list: add it to commands when the app runs the bundled "
            f"cmux client with it (a build then refuses to bundle an older client that lacks it), else to "
            f"not_client")
    for gone in sorted((commands | other) - set(where)):
        problems.append(f"`{gone}` is listed and no app source has it any more: remove it "
                        f"(or move it to commands_built when its argv is now built from parts)")
    return spec, problems


def check(repo: Path) -> int:
    spec, problems = problems_of(repo)
    for problem in problems:
        print(f"app-client-contract: {problem}", file=sys.stderr)
    if problems:
        print(f"app-client-contract: edit {SPEC}; `python3 scripts/ci/app_client_contract.py scan` prints "
              f"what the scan finds", file=sys.stderr)
        return 1
    count = len(set(spec["commands"]) | set(spec["commands_built"]))
    print(f"app-client-contract: {count} commands, version {spec['contract_version']}; "
          f"every argv literal in {SOURCES} is listed")
    return 0


def serves(repo: Path, binary: Path) -> int:
    try:
        spec = load(repo)
    except (OSError, ValueError) as error:
        print(f"app-client-contract: {error}", file=sys.stderr)
        return 2
    wanted = sorted(set(spec["commands"]) | set(spec["commands_built"]))
    try:
        result = run_bounded([str(binary), "--contract"], capture_output=True, text=True, timeout=30,
                                stdin=subprocess.DEVNULL)
        lines = [line for line in result.stdout.splitlines() if line.startswith("{")]
        answer = json.loads(lines[-1]) if result.returncode == 0 and lines else None
    except (OSError, subprocess.TimeoutExpired, ValueError):
        answer = None
    if not isinstance(answer, dict) or not isinstance(answer.get("commands"), list):
        print("missing=--contract")
        print(f"app-client-contract: {binary} has no --contract (a client from before the contract); "
              f"it cannot be shown to serve the app's {len(wanted)} commands", file=sys.stderr)
        return 1
    has = {item for item in answer["commands"] if isinstance(item, str)}
    version = answer.get("contract_version") if isinstance(answer.get("contract_version"), int) else 0
    missing = [command for command in wanted if command not in has]
    if version < spec["contract_version"]:
        missing.insert(0, f"contract_version {spec['contract_version']} (the client speaks {version})")
    print("missing=" + ",".join(missing))
    if missing:
        print(f"app-client-contract: {binary} lacks {len(missing)} of what this app spawns: "
              + ", ".join(missing), file=sys.stderr)
        return 1
    print(f"app-client-contract: {binary} serves all {len(wanted)} commands this app spawns "
          f"(contract_version {version}, app {spec['contract_version']})", file=sys.stderr)
    return 0


def at_rev(repo: Path, rev: str) -> bytes | None:
    """The list file at REV; None when REV has none. Raises CalledProcessError when REV is not here."""
    cmd = ["git", "-C", str(repo), "cat-file", "--batch"]
    proc = subprocess.run(cmd, input=f"{rev}^{{commit}}\n{rev}:{SPEC}\n".encode("utf-8"), capture_output=True)
    if proc.returncode != 0:
        raise subprocess.CalledProcessError(proc.returncode, cmd, proc.stdout, proc.stderr)
    buf = proc.stdout
    nl1 = buf.find(b"\n")
    if nl1 < 0:
        raise subprocess.CalledProcessError(1, cmd, proc.stdout, proc.stderr)
    p1 = buf[:nl1].split(b" ")
    if len(p1) != 3 or p1[1] != b"commit" or not p1[2].isdigit():
        raise subprocess.CalledProcessError(1, cmd, proc.stdout, proc.stderr)
    pos = nl1 + 1 + int(p1[2]) + 1
    nl2 = buf.find(b"\n", pos)
    if nl2 < 0:
        return None
    p2 = buf[pos:nl2].split(b" ")
    if len(p2) == 3 and p2[1] == b"blob" and p2[2].isdigit():
        sz = int(p2[2])
        start = nl2 + 1
        return buf[start : start + sz]
    return None


def covers(repo: Path, commit: str) -> int:
    try:
        spec = load(repo)
        blob = at_rev(repo, commit)
    except subprocess.CalledProcessError:
        print(f"app-client-contract: {commit} is not in this checkout; cannot tell", file=sys.stderr)
        return 2
    except (OSError, ValueError) as error:
        print(f"app-client-contract: {error}", file=sys.stderr)
        return 2
    wanted = sorted(set(spec["commands"]) | set(spec["commands_built"]))
    try:
        theirs = json.loads(blob) if blob is not None else None
    except ValueError:
        theirs = None
    if not isinstance(theirs, dict):
        print("missing=--contract")
        print(f"app-client-contract: the client of {commit[:12]} is from before the contract", file=sys.stderr)
        return 1
    has = set(theirs.get("commands") or []) | set(theirs.get("commands_built") or [])
    version = theirs.get("contract_version") if isinstance(theirs.get("contract_version"), int) else 0
    missing = [command for command in wanted if command not in has]
    if version < spec["contract_version"]:
        missing.insert(0, f"contract_version {spec['contract_version']} (the client speaks {version})")
    print("missing=" + ",".join(missing))
    if missing:
        print(f"app-client-contract: the client of {commit[:12]} lacks " + ", ".join(missing), file=sys.stderr)
    return 1 if missing else 0


def digest(repo: Path, rev: str | None) -> int:
    try:
        blob = (repo / SPEC).read_bytes() if rev is None else at_rev(repo, rev)
    except (OSError, subprocess.CalledProcessError) as error:
        print(f"app-client-contract: {error}", file=sys.stderr)
        return 2
    if blob is None:
        print(f"app-client-contract: {rev} has no {SPEC}", file=sys.stderr)
        return 1
    print(hashlib.sha256(blob).hexdigest())
    return 0


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("action", choices=["scan", "check", "serves", "covers", "digest"])
    parser.add_argument("--repo", type=Path, default=Path(__file__).resolve().parents[2])
    parser.add_argument("--binary", type=Path)
    parser.add_argument("--client-commit")
    parser.add_argument("--rev")
    args = parser.parse_args()
    if args.action == "covers":
        if not args.client_commit:
            parser.error("covers needs --client-commit")
        return covers(args.repo, args.client_commit)
    if args.action == "digest":
        return digest(args.repo, args.rev)
    if args.action == "serves":
        if args.binary is None:
            parser.error("serves needs --binary")
        return serves(args.repo, args.binary)
    if args.action == "scan":
        spec = load(args.repo)
        for lead, name in sorted(scan(args.repo, roots_of(spec)).items()):
            print(f"{lead}\t{name}")
        return 0
    return check(args.repo)


if __name__ == "__main__":
    sys.exit(main())
