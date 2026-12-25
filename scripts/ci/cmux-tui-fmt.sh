#!/usr/bin/env bash
# cargo fmt for the cmux-tui workspace: run from cmux-tui/, extra args (--check) go to cargo fmt.
#
# A crate whose tests/ files are modules of one `it` binary (tests/it/main.rs, #56677) reaches them
# through a generated list cargo fmt cannot follow, so they are named to rustfmt. They are named on
# a run for that crate alone (-p): `cargo fmt --all -- FILES` appends FILES to every edition's
# rustfmt run, so the 2021 crates' run parsed these 2024 files and failed on let chains, which
# stopped the base autofix before it pushed any repair (#56928).
set -euo pipefail
cargo fmt --all "$@"
# The workspace's own packages, as cargo names them. A crate can sit in crates/ and belong elsewhere: a [workspace] of its
# own (cmux-app-ffi) or `workspace = "../cmux-app-ffi"` (cmux-layout-reducer-ffi). `cargo fmt -p` on such a crate exits
# 1, which stopped the base autofix before it pushed any repair, once for each of these two (2026-12-21, 2026-12-25).
members="$(cargo metadata --no-deps --format-version 1 |
  python3 -c 'import json, sys; print("\n".join(p["name"] for p in json.load(sys.stdin)["packages"]))')"
for it_main in crates/*/tests/it/main.rs; do
  [[ -f "$it_main" ]] || continue
  crate="${it_main%/tests/it/main.rs}"
  pkg="$(awk '/^\[/{p=($0=="[package]")} p&&/^name *=/{gsub(/^name *= *"|".*$/,"");print;exit}' "$crate/Cargo.toml")"
  [[ -n "$pkg" ]] || { echo "cmux-tui-fmt: no [package] name in $crate/Cargo.toml" >&2; exit 1; }
  case $'\n'"$members"$'\n' in *$'\n'"$pkg"$'\n'*) ;; *) continue ;; esac
  cargo fmt -p "$pkg" "$@" -- "$crate"/tests/*.rs
done
