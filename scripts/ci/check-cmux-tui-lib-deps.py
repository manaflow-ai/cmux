#!/usr/bin/env python3
"""cmux-tui-lib compiles cmux-tui's src/ (its [lib] path is ../cmux-tui/src/main.rs, #60340),
so every crate that src/ may name has to be a dependency of cmux-tui-lib. A dependency added
only to cmux-tui's manifest still builds `cargo check -p cmux-tui`'s tiny entry point but breaks
the program: `cannot find module or crate` in cmux-tui-lib (CMUX-570's cmux-cloud and
cmux-agent-screen-detection did this on feat-cmux-next, 11-28).

Fails when a dependency table of crates/cmux-tui/Cargo.toml names a crate the same table of
crates/cmux-tui-lib/Cargo.toml lacks, or turns on a feature of it that cmux-tui-lib's entry does not
(reqwest `form` on feat-cmux-next, 11-29: `no method named form` in cmux-tui-lib only).
Exit 0 clean, 1 drift, 2 broken check.
"""
import sys
from pathlib import Path

try:
    import tomllib
except ModuleNotFoundError:  # Python < 3.11: nothing to read the manifests with.
    print("check-cmux-tui-lib-deps: skipped, needs Python 3.11+ (tomllib)")
    sys.exit(0)

ROOT = Path(__file__).resolve().parents[2] / "cmux-tui" / "crates"
# cmux-tui itself depends on the lib; its integration tests (tests/it) stay in cmux-tui. The build
# identity is the binaries' alone (#60340: an edit must not recompile the library); the library takes
# it optional under cfg(unix) and as a dev-dependency, tables this key set does not match.
ONLY_IN_BIN = {
    ("dependencies", "", "cmux-tui-lib"),
    ("dev-dependencies", "", "cmux-tui-test-modules"),
    ("dependencies", "", "cmux-build-identity"),
    # The musl allocator is the binary's (#[global_allocator] in src/bin/cmux-tui.rs, #67625); the lib
    # compiles cmux-tui/src but not src/bin, so it has no use for it.
    ("dependencies", 'cfg(all(target_os = "linux", target_env = "musl"))', "mimalloc"),
}
TABLES = ("dependencies", "dev-dependencies", "build-dependencies")


def deps(path: Path) -> dict[tuple[str, str, str], set[str]]:
    """Each dependency, keyed (table, target, name), with the features its entry turns on."""
    doc = tomllib.loads(path.read_text())
    tables = [("", doc)] + list(doc.get("target", {}).items())
    out = {}
    for target, body in tables:
        for t in TABLES:
            for n, spec in body.get(t, {}).items():
                out[(t, target, n)] = set(spec.get("features", [])) if isinstance(spec, dict) else set()
    return out


def main() -> int:
    try:
        bin_deps = deps(ROOT / "cmux-tui" / "Cargo.toml")
        lib_deps = deps(ROOT / "cmux-tui-lib" / "Cargo.toml")
    except (OSError, tomllib.TOMLDecodeError) as err:
        print(f"check-cmux-tui-lib-deps: cannot read the manifests: {err}", file=sys.stderr)
        return 2
    # A lib entry with no target covers the binary's entry of the same table under any target: the lib
    # builds it everywhere the binary does (cmux-live-sync: cfg(unix) in cmux-tui, plain in the lib, #63887).
    covered = {(t, target, n) for (t, target, n) in bin_deps if target and (t, "", n) in lib_deps}
    missing = sorted(set(bin_deps) - set(lib_deps) - ONLY_IN_BIN - covered)
    for table, target, name in missing:
        where = f"[target.{target!r}.{table}]" if target else f"[{table}]"
        print(f"::error file=cmux-tui/crates/cmux-tui-lib/Cargo.toml::{name} is in cmux-tui's {where} "
              f"but not cmux-tui-lib's; cmux-tui-lib compiles cmux-tui/src, add it there too")
    def lib_of(key):
        return lib_deps.get(key, lib_deps.get((key[0], "", key[2])))
    short = sorted((key, bin_deps[key] - lib_of(key)) for key in (set(bin_deps) & set(lib_deps)) | covered
                   if bin_deps[key] - lib_of(key))
    for (table, target, name), features in short:
        where = f"[target.{target!r}.{table}]" if target else f"[{table}]"
        print(f"::error file=cmux-tui/crates/cmux-tui-lib/Cargo.toml::{name} in cmux-tui's {where} turns on "
              f"{', '.join(sorted(features))}, cmux-tui-lib's does not; cmux-tui-lib compiles cmux-tui/src, "
              f"add the feature there too")
    return 1 if missing or short else 0


if __name__ == "__main__":
    sys.exit(main())
