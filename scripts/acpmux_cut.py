#!/usr/bin/env python3
"""Cut one layer of acpmux into its own crate (RFD 0280): a mechanical move with `pub use` shims.

    scripts/acpmux_cut.py LAYER CRATE [--dry-run]
    scripts/acpmux_cut.py base acpmux-base

What it does, for every top-level module of `cmux-tui/crates/acpmux/src` whose layer
(cmux-tui/crates/acpmux/layers.toml) is LAYER:

1. `git mv` its files (`m.rs`, `m/`, and the files its `#[path]` attributes name) to
   `cmux-tui/crates/CRATE/src/`, at the same relative path. A module `lib.rs` declares with
   `#[path = "cli/x.rs"]` lands at `src/x.rs` and loses the attribute.
2. In the moved files: `pub(crate)` and `pub(in crate::...)` become `pub` (the layers above use
   them now), and every relative `include_str!`/`include_bytes!`/`#[path]` that leaves the
   module's folder is rewritten so it names the same file from the new place.
3. Writes CRATE's `lib.rs`: acpmux's crate attributes, then each moved module's declaration
   (doc comments and `cfg` kept, visibility `pub`), the inline modules and `pub use` lines of
   lib.rs that belong to moved modules, and a `pub use` of every module of the crates below.
4. In acpmux's `lib.rs` each moved declaration becomes `pub use CRATE::m;` under the same `cfg`,
   so `crate::m::...` and `acpmux::m::...` resolve as before.
5. Writes CRATE's `Cargo.toml` (acpmux's dependencies, target dependencies and dev-dependencies,
   its features forwarded) and a `build.rs` with acpmux's test-shard cfgs; adds CRATE to the
   workspace and to acpmux's dependencies, with acpmux's features forwarded to it.

What it leaves to the compiler, printed at the end: `env!("CARGO_MANIFEST_DIR")` uses in moved
files, and macros used across the cut.
"""
from __future__ import annotations

import argparse
import os
import re
import subprocess
import sys
import tomllib
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
WS = ROOT / "cmux-tui"
ACPMUX = WS / "crates/acpmux"
SRC = ACPMUX / "src"
ORDER = ["base", "hub", "cli", "top"]

sys.path.insert(0, str(ROOT / "cmux-tui/crates/acpmux/scripts"))
import acpmux_layers  # noqa: E402

DECL_RE = re.compile(
    r"(?P<attrs>(?:[ \t]*(?:///[^\n]*|//[^\n]*|#\[[^\n]*\])\n)*)"
    r"(?P<indent>[ \t]*)(?P<vis>pub(?:\([^)]*\))?\s+)?mod\s+(?P<name>\w+)\s*(?P<end>;|\{)",
)
INCLUDE_RE = re.compile(r'(include_str!|include_bytes!)\(\s*"([^"]+)"\s*\)|#\[path\s*=\s*"([^"]+)"\]')
PUB_CRATE_RE = re.compile(r"\bpub\((?:crate|in\s+crate(?:::\w+)*)\)")


def run(*cmd: str, dry: bool) -> None:
    print("+", " ".join(cmd))
    if not dry:
        subprocess.run(cmd, check=True, cwd=ROOT)


def block_end(text: str, start: int) -> int:
    """Index just past the `}` that closes the `{` at `start`."""
    depth = 0
    for i in range(start, len(text)):
        if text[i] == "{":
            depth += 1
        elif text[i] == "}":
            depth -= 1
            if depth == 0:
                return i + 1
    raise ValueError("unbalanced braces")


def lib_decls(text: str) -> list[dict]:
    """Top-level `mod` declarations of lib.rs, with their attribute lines."""
    out = []
    for m in DECL_RE.finditer(text):
        if m.group("indent"):
            continue
        start = m.start("attrs")
        end = m.end() if m.group("end") == ";" else block_end(text, m.end() - 1)
        attrs = m.group("attrs")
        path = re.search(r'#\[path\s*=\s*"([^"]+)"\]', attrs)
        out.append({"name": m.group("name"), "start": start, "end": end, "attrs": attrs,
                    "inline": m.group("end") == "{", "path": path.group(1) if path else None,
                    "text": text[start:end]})
    return out


def module_files(name: str, path_attr: str | None) -> list[Path]:
    """The files of top-level module `name`, and every file their `#[path]`s name, transitively."""
    roots = []
    if path_attr:
        roots.append(SRC / path_attr)
        folder = (SRC / path_attr).with_suffix("")
        if folder.is_dir():
            roots.append(folder)
    else:
        for cand in (SRC / f"{name}.rs", SRC / name):
            if cand.exists():
                roots.append(cand)
    files: set[Path] = set()
    todo = []
    for r in roots:
        if r.is_file():
            todo.append(r)
        elif r.is_dir():
            stack = [os.fspath(r)]
            while stack:
                cur = stack.pop()
                try:
                    with os.scandir(cur) as it:
                        for entry in it:
                            try:
                                if entry.is_dir(follow_symlinks=False):
                                    stack.append(entry.path)
                                elif entry.is_file(follow_symlinks=True):
                                    todo.append(Path(entry.path))
                            except OSError:
                                pass
                except OSError:
                    pass
    while todo:
        f = todo.pop()
        if f in files:
            continue
        files.add(f)
        if f.suffix != ".rs":
            continue
        for m in re.finditer(r'#\[path\s*=\s*"([^"]+)"\]', f.read_text(errors="replace")):
            target = (f.parent / m.group(1)).resolve()
            # A `#[path]` inside `x/mod.rs` or a `x.rs` with a `x/` folder resolves from that folder;
            # `#[path]` on a module declared in a non-mod file resolves from the file's own folder.
            if not target.exists() and f.name != "mod.rs":
                target = (f.with_suffix("") / m.group(1)).resolve()
            if target.exists() and SRC.resolve() in target.parents and target not in files:
                todo.append(target)
    return sorted(files)


def new_place(old: Path, crate_src: Path, path_attr: str | None, name: str) -> Path:
    rel = old.resolve().relative_to(SRC.resolve())
    if path_attr:
        base = Path(path_attr)
        if rel == base:
            return crate_src / f"{name}.rs"
        if base.with_suffix("") in rel.parents:
            return crate_src / name / rel.relative_to(base.with_suffix(""))
    return crate_src / rel


def rewrite(text: str, old: Path, new: Path, moved: dict[Path, Path]) -> str:
    def fix(m: re.Match) -> str:
        literal = m.group(2) or m.group(3)
        if literal.startswith("/") or "{" in literal:
            return m.group(0)
        is_path = m.group(3) is not None
        base_old = old.parent
        if is_path and not (old.parent / literal).resolve().exists() and old.name != "mod.rs":
            base_old = old.with_suffix("")
        target = (base_old / literal).resolve()
        target = moved.get(target, target)
        base_new = new.parent if base_old == old.parent else new.with_suffix("")
        rel = os.path.relpath(target, base_new)
        return m.group(0).replace(f'"{literal}"', f'"{rel}"')

    text = INCLUDE_RE.sub(fix, text)
    return PUB_CRATE_RE.sub("pub", text)


def plan_moves(decls: list[dict], mine: list[dict], crate_src: Path) -> dict[Path, Path]:
    """Validate the complete ownership and destination map before the first git mv."""
    moves: dict[Path, Path] = {}
    destinations: dict[Path, Path] = {}
    retained: dict[Path, str] = {}
    for d in decls:
        if d["inline"]:
            continue
        for f in acpmux_layers.module_files(d["name"], d["path"]):
            old = f.resolve()
            if d not in mine:
                retained.setdefault(old, d["name"])
                continue
            new = new_place(f, crate_src, d["path"], d["name"]).resolve()
            if old in moves and moves[old] != new:
                raise ValueError(f"source {old} has conflicting destinations: {moves[old]} and {new}")
            if new in destinations and destinations[new] != old:
                raise ValueError(f"destination {new} has conflicting sources: {destinations[new]} and {old}")
            moves[old] = new
            destinations[new] = old
    for old in moves:
        if old in retained:
            raise ValueError(f"source {old} is also owned by retained module {retained[old]}")
    return moves


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("layer", choices=ORDER[:-1])
    ap.add_argument("crate")
    ap.add_argument("--dry-run", action="store_true")
    ap.add_argument("--below", default="", help="comma-separated crates already cut below this one")
    args = ap.parse_args()
    dry = args.dry_run

    layer_of = acpmux_layers.load()
    lib_path = SRC / "lib.rs"
    lib = lib_path.read_text()
    decls = lib_decls(lib)
    mine = [d for d in decls if layer_of.get(d["name"], "base") == args.layer and d["name"] != "main"]
    crate_dir = WS / "crates" / args.crate
    crate_src = crate_dir / "src"
    crate_ident = args.crate.replace("-", "_")

    # 1. Plan the moves. Reject ambiguity and an existing destination before
    # even a dry run reports a viable cut; never leave a partially moved tree
    # on these predictable errors.
    if not re.fullmatch(r"[A-Za-z][A-Za-z0-9_-]*", args.crate):
        ap.error("crate must be a package name, not a path")
    if crate_dir.exists() or crate_dir.is_symlink():
        ap.error(f"destination crate already exists: {crate_dir}")
    try:
        moves = plan_moves(decls, mine, crate_src)
    except ValueError as error:
        ap.error(str(error))
    print(f"{len(mine)} modules, {len(moves)} files -> {crate_src.relative_to(ROOT)}")
    if dry:
        for d in mine[:20]:
            print("  ", d["name"], "(inline)" if d["inline"] else "")
        return 0

    # 2. Move and rewrite.
    for old, new in moves.items():
        new.parent.mkdir(parents=True, exist_ok=True)
        subprocess.run(["git", "mv", str(old), str(new)], check=True, cwd=ROOT)
    manifest_uses = []
    for old, new in moves.items():
        if new.suffix != ".rs":
            continue
        text = new.read_text(errors="replace")
        out = rewrite(text, old, new, moves)
        if "CARGO_MANIFEST_DIR" in out:
            manifest_uses.append(new.relative_to(ROOT))
        if out != text:
            new.write_text(out)

    # 3. The new crate's lib.rs.
    # acpmux's crate attributes (`#![...]`) with the `//` comments just above each.
    attrs, pending = [], []
    for line in lib.splitlines():
        if line.startswith("#!["):
            attrs += pending + [line]
            pending = []
        elif line.startswith("//") and not line.startswith("//!"):
            pending.append(line)
        else:
            pending = []
    header = "\n".join(attrs) + "\n"
    body = []
    for d in mine:
        text = d["text"]
        text = re.sub(r'[ \t]*#\[path\s*=\s*"[^"]+"\]\n', "", text)
        text = re.sub(r"(^|\n)(pub(\([^)]*\))?\s+)?mod\s+", r"\1pub mod ", text, count=1)
        body.append(PUB_CRATE_RE.sub("pub", text))
    below = [b.strip().replace("-", "_") for b in args.below.split(",") if b.strip()]
    reexports = "".join(f"pub use {b}::*;\n" for b in below)
    names = {d["name"] for d in mine}
    all_local = {d["name"] for d in decls}
    use_re = r"(?m)^(?:#\[[^\n]*\]\n)*pub(?:\([^)]*\))? use (\w+)::[^\n]*;"
    lib_uses = [m.group(0) for m in re.finditer(use_re, lib) if m.group(1) in names]
    # Re-exports of other crates (`pub use acpmux_sandbox::accept_errors;`): both crates keep one,
    # so `crate::accept_errors` resolves on either side of the cut.
    extern_uses = [m.group(0) for m in re.finditer(use_re, lib)
                   if m.group(1) not in all_local and m.group(1) not in ("self", "super", "crate")]
    (crate_src / "lib.rs").write_text(
        f"//! acpmux's {args.layer} layer (RFD 0280): the modules `cmux-tui/crates/acpmux/layers.toml`\n"
        f"//! places in `{args.layer}`. acpmux re-exports each one at its old path.\n\n"
        + header
        + ("\n" + reexports if reexports else "")
        + "\n" + "\n".join(PUB_CRATE_RE.sub("pub", u) for u in extern_uses) + "\n"
        + "\n" + "\n".join(body) + "\n" + "\n".join(PUB_CRATE_RE.sub("pub", u) for u in lib_uses) + "\n"
    )

    # 4. acpmux's lib.rs: shims.
    out, last = [], 0
    for d in decls:
        out.append(lib[last:d["start"]])
        if d in mine:
            cfgs = "".join(l + "\n" for l in d["attrs"].splitlines() if l.strip().startswith("#[cfg"))
            out.append(f"{cfgs}pub use {crate_ident}::{d['name']};\n")
        else:
            out.append(d["text"])
        last = d["end"]
    out.append(lib[last:])
    new_lib = "".join(out)
    for u in lib_uses:
        new_lib = new_lib.replace(u + "\n", "", 1)
    lib_path.write_text(new_lib)

    # 5. Cargo.toml, build.rs, workspace.
    cargo = (ACPMUX / "Cargo.toml").read_text()
    keep = []
    for section in re.split(r"(?m)^(?=\[)", cargo):
        head = section.split("\n", 1)[0]
        if head.startswith("[package]"):
            section = re.sub(r'(?m)^name = "acpmux"', f'name = "{args.crate}"', section)
            section = re.sub(r'(?m)^description = .*$', f'description = "acpmux\'s {args.layer} layer (RFD 0280)"', section)
            section = re.sub(r"(?m)^(readme|homepage|keywords|categories) = .*\n", "", section)
        elif head.startswith(("[[bin]]", "[[bench]]", "[[test]]", "[[example]]")):
            continue
        keep.append(section)
    feats = tomllib.loads(cargo).get("features", {})
    (crate_dir / "Cargo.toml").write_text("".join(keep))
    build = (ACPMUX / "build.rs").read_text()
    shards = re.search(r"(?s)(///[^\n]*\n)*fn test_shards\(\) \{.*?\n\}\n", build)
    (crate_dir / "build.rs").write_text(
        "//! The test-shard cfgs acpmux's lib tests use (see acpmux's build.rs).\n\n"
        + (shards.group(0) if shards else "fn test_shards() {}\n")
        + "\nfn main() {\n    println!(\"cargo:rerun-if-changed=build.rs\");\n    test_shards();\n}\n"
    )
    ws = (WS / "Cargo.toml").read_text()
    for table in ("members", "default-members"):
        ws = re.sub(rf'({table} = \[\n)', rf'\1    "crates/{args.crate}",\n', ws, count=1)
    (WS / "Cargo.toml").write_text(ws)
    acp = (ACPMUX / "Cargo.toml").read_text()
    acp = acp.replace("[dependencies]\n", f'[dependencies]\n{args.crate} = {{ path = "../{args.crate}" }}\n', 1)
    for feat in feats:
        if feat == "default":
            continue
        acp = re.sub(rf'(?m)^{re.escape(feat)} = \[', f'{feat} = ["{args.crate}/{feat}", ', acp, count=1)
    (ACPMUX / "Cargo.toml").write_text(acp)

    print(f"done: {len(mine)} modules, {len(moves)} files")
    if manifest_uses:
        print("CARGO_MANIFEST_DIR now names the new crate in:")
        for p in manifest_uses:
            print("  ", p)
    return 0


if __name__ == "__main__":
    sys.exit(main())
