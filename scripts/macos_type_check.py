#!/usr/bin/env python3
"""Type-check cmux-tui's macOS code on Linux: the crates a change reaches, for aarch64-apple-darwin.

    scripts/macos_type_check.py plan [--base REV]     the crates with macOS code that REV..HEAD reaches, one line
    scripts/macos_type_check.py check [CRATE...]      `cargo check` them (none named: every one); 1 on an error
    ... --without CRATE                               leaves out CRATE and what is built from it, and names them

Code behind cfg(target_os = "macos") is not compiled by the Linux jobs, so a compile error in it reached the base and
stayed until something built that crate on a Mac (cmux-app-surface: ten days, #84485 to #89083).

`cargo check` compiles Rust only as far as its types and links nothing, so no Apple SDK is needed. The C parts of the
dependencies are not built: a stand-in C compiler, archiver and zig write empty files. Those files must not reach a
real build, so the check has its own target folder (CMUX_MACOS_CHECK_TARGET, default cmux-tui/target/macos-type-check)
and Ghostty's per-host cache is off.

A crate whose dependencies need more than that is in NOT_REACHED, with the reason, and every run prints the names. A
crate that cannot be reached and is not in the list is an error, so the list cannot grow unseen.
"""
from __future__ import annotations

import argparse
import json
import os
import pathlib
import re
import stat
import subprocess
import sys
import tomllib

ROOT = pathlib.Path(os.environ.get("CMUX_MACOS_CHECK_ROOT") or pathlib.Path.cwd())
WORKSPACE = "cmux-tui"
TARGET = "aarch64-apple-darwin"
MACOS = re.compile(r'target_os\s*=\s*"macos"|target_vendor\s*=\s*"apple"')
# A change to one of these can change how every crate compiles.
EVERY_CRATE = ("cmux-tui/rust-toolchain.toml", "cmux-tui/Cargo.toml", ".cargo/config.toml", "cmux-tui/.cargo/config.toml",
               "scripts/macos_type_check.py")
# crate -> why this check cannot compile it.
NOT_REACHED: dict[str, str] = {}
ERROR = re.compile(r"^(?P<path>[^\s:]+):\d+:\d+: (?P<error>error(?:\[E\d+\])?: .*)$")
BUILD_SCRIPT = re.compile(r"failed to run custom build command for `(?P<name>[^\s`]+)")

CC = """#!/usr/bin/env bash
# Stands in for the C compiler: answers the cc crate's questions, and writes an empty file for each output.
out="" src="" preprocess="" last=""
for arg in "$@"; do
  [ "$last" = -o ] && out="$arg"
  case "$arg" in -E) preprocess=1 ;; *.c) src="$arg" ;; --version) echo "clang version 21.0.0"; exit 0 ;; esac
  last="$arg"
done
[ -z "$preprocess" ] || exec clang -E ${src:+"$src"}
[ -z "$out" ] || : > "$out"
"""
AR = """#!/usr/bin/env bash
for arg in "$@"; do case "$arg" in *.a) : > "$arg" ;; esac; done
"""
ZIG = """#!/usr/bin/env bash
# Stands in for zig: the version the build asks for, and an empty libghostty-vt.a in the folder it installs to.
if [ "$1" = version ]; then echo "$CMUX_MACOS_CHECK_ZIG_VERSION"; exit 0; fi
last=""
for arg in "$@"; do [ "$last" = --prefix ] && { mkdir -p "$arg/lib"; : > "$arg/lib/libghostty-vt.a"; }; last="$arg"; done
"""


def closure(name: str, needs: dict[str, set[str]]) -> set[str]:
    """NAME and everything it is built from."""
    seen, todo = {name}, [name]
    while todo:
        for need in needs.get(todo.pop(), ()):
            if need not in seen:
                seen.add(need)
                todo.append(need)
    return seen


def lock_changes(before: str, after: str) -> set[str]:
    """The packages whose locked version, source or checksum differs."""
    def entries(text: str) -> dict[str, set[tuple[str, str, str]]]:
        found: dict[str, set[tuple[str, str, str]]] = {}
        for p in tomllib.loads(text).get("package", ()):
            found.setdefault(p["name"], set()).add((p["version"], p.get("source", ""), p.get("checksum", "")))
        return found
    old, new = entries(before), entries(after)
    return {name for name in old.keys() | new.keys() if old.get(name) != new.get(name)}


def reached(macos: set[str], folders: dict[str, str], needs: dict[str, set[str]], paths: list[str],
            packages: set[str]) -> list[str]:
    """The MACOS crates a change to PATHS or to the locked PACKAGES reaches, themselves or through what they use."""
    if any(p in EVERY_CRATE for p in paths):
        return sorted(macos)
    changed = set(packages)
    for path in paths:
        owners = [(folder, name) for name, folder in folders.items() if path.startswith(folder + "/")]
        if owners:
            changed.add(max(owners)[1])  # the innermost folder
    return sorted(name for name in macos if closure(name, needs) & changed)


def built_from(crate: str | None, macos: set[str], needs: dict[str, set[str]]) -> set[str]:
    """The MACOS crates that `--without CRATE` leaves out: CRATE itself and every one that uses it."""
    return {name for name in macos if crate in closure(name, needs)} if crate else set()


def git(*args: str) -> str:
    return subprocess.run(["git", "-C", str(ROOT), *args], capture_output=True, text=True, check=True).stdout


def workspace() -> tuple[set[str], dict[str, str], dict[str, set[str]]]:
    """(members with macOS code, member -> folder, package -> what it is built from for the macOS target)."""
    out = subprocess.run(["cargo", "metadata", "--locked", "--format-version", "1", "--filter-platform", TARGET],
                         cwd=ROOT / WORKSPACE, stdout=subprocess.PIPE, text=True, check=True).stdout
    meta = json.loads(out)
    names = {p["id"]: p["name"] for p in meta["packages"]}
    needs: dict[str, set[str]] = {}
    for node in meta["resolve"]["nodes"]:
        needs.setdefault(names[node["id"]], set()).update(
            names[d["pkg"]] for d in node["deps"] if any(k["kind"] in (None, "build") for k in d["dep_kinds"]))
    members = set(meta["workspace_members"])
    folders = {p["name"]: str(pathlib.Path(p["manifest_path"]).parent.relative_to(ROOT.resolve()))
               for p in meta["packages"] if p["id"] in members}
    macos = {name for name, folder in folders.items()
             if any(MACOS.search(f.read_text(encoding="utf-8", errors="replace"))
                    for f in (ROOT / folder).rglob("*.rs") if "tests" not in f.relative_to(ROOT / folder).parts[:1])}
    return macos, folders, needs


def plan(base: str, without: str | None = None) -> list[str]:
    paths = git("diff", "--no-renames", "--name-only", base, "HEAD").splitlines()
    lock = f"{WORKSPACE}/Cargo.lock"
    packages = lock_changes(git("show", f"{base}:{lock}"), (ROOT / lock).read_text()) if lock in paths else set()
    macos, folders, needs = workspace()
    out = built_from(without, macos, needs) | set(NOT_REACHED)
    return [name for name in reached(macos, folders, needs, paths, packages) if name not in out]


def environment(target: pathlib.Path) -> dict[str, str]:
    tools = target / "stand-in"
    (tools / "sdk").mkdir(parents=True, exist_ok=True)
    for name, text in (("cc", CC), ("ar", AR), ("zig", ZIG)):
        (tools / name).write_text(text)
        (tools / name).chmod(0o755 | stat.S_IXUSR)
    (tools / "libtailscale.a").touch()
    # The base's run in a worktree has no submodules: the step names the checkout's.
    zon = pathlib.Path(os.environ.get("CMUX_GHOSTTY_SRC") or ROOT / "ghostty-next") / "build.zig.zon"
    version = re.search(r'\.minimum_zig_version\s*=\s*"([^"]+)"', zon.read_text()) if zon.is_file() else None
    key = TARGET.replace("-", "_")
    return {**os.environ, "CARGO_TARGET_DIR": str(target), "CARGO_TERM_COLOR": "never", "CARGO_INCREMENTAL": "0",
            f"CC_{key}": str(tools / "cc"), f"CXX_{key}": str(tools / "cc"), f"AR_{key}": str(tools / "ar"),
            f"RANLIB_{key}": "true", "SDKROOT": str(tools / "sdk"), "LIBTAILSCALE_A": str(tools / "libtailscale.a"),
            "ZIG": str(tools / "zig"), "CMUX_ZIG": "", "CMUX_MACOS_CHECK_ZIG_VERSION": version.group(1) if version else "",
            "CMUX_GHOSTTY_VT_CACHE": "off", "CMUX_GHOSTTY_VT_SHARED": "",
            f"BINDGEN_EXTRA_CLANG_ARGS_{key}": "-ffreestanding"}


def reds(output: str) -> tuple[list[str], list[str]]:
    """(the compile errors, the build scripts that failed) of a `cargo check --message-format short`."""
    errors, scripts = [], []
    for line in output.splitlines():
        if found := ERROR.match(line.strip()):
            errors.append(f"{found['path']}: {found['error']}")
        elif found := BUILD_SCRIPT.search(line):
            scripts.append(found["name"])
    return list(dict.fromkeys(errors)), sorted(set(scripts))


def check(named: list[str], without: str | None = None) -> int:
    macos, _, needs = workspace()
    left_out = built_from(without, macos, needs)
    todo = sorted((set(named) & macos if named else macos) - set(NOT_REACHED) - left_out)
    gone = sorted(set(NOT_REACHED) - macos)
    for name in gone:
        print(f"red: NOT_REACHED: {name} has no macOS code any more; remove it from scripts/macos_type_check.py")
    status = 1 if gone else 0
    if todo:
        target = pathlib.Path(os.environ.get("CMUX_MACOS_CHECK_TARGET") or ROOT / WORKSPACE / "target/macos-type-check")
        run = subprocess.run(["cargo", "check", "--locked", "--keep-going", "--message-format", "short", "--target", TARGET,
                              *(a for name in todo for a in ("-p", name))], cwd=ROOT / WORKSPACE,
                             env=environment(target.resolve()), stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
        errors, scripts = reds(run.stdout)
        for error in errors:
            print(f"red: {error}")
        for script in scripts:
            for name in (n for n in todo if script in closure(n, needs)):
                print(f"red: {name}: not checked, the build script of {script} fails here; if that cannot be helped, add "
                      f"the crate to NOT_REACHED in scripts/macos_type_check.py with the reason")
        if run.returncode and not errors and not scripts:
            print(run.stdout[-6000:])
        elif run.returncode:
            print("\n".join(line for line in run.stdout.splitlines() if "error" in line)[-6000:])
        status = status or int(run.returncode != 0)
    print(f"checked for macOS: {len(todo)} of the {len(macos)} crates with macOS code: {' '.join(todo) or 'none'}")
    if left_out:
        print(f"NOT checked here for macOS: {' '.join(sorted(left_out))} (--without {without})")
    for name in sorted(set(NOT_REACHED) & macos):
        print(f"NOT checked for macOS: {name} ({NOT_REACHED[name]})")
    return status


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    commands = parser.add_subparsers(dest="command", required=True)
    planner, checker = commands.add_parser("plan"), commands.add_parser("check")
    planner.add_argument("--base", default="HEAD^1")
    checker.add_argument("crates", nargs="*")
    for command in (planner, checker):
        command.add_argument("--without", metavar="CRATE")
    args = parser.parse_args()
    if args.command == "plan":
        print(" ".join(plan(args.base, args.without)))
        return 0
    return check(args.crates, args.without)


if __name__ == "__main__":
    sys.exit(main())
