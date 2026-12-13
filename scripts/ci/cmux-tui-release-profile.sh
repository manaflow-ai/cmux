#!/usr/bin/env bash
# source scripts/ci/cmux-tui-release-profile.sh NAME: what a cmux-tui `cargo build --release` adds for the
# build profile NAME (cmux-tui-build-package.yml's release_profile input, from
# scripts/cmux-next/cmux-tui-build-profiles.json):
#
#   release  nothing: cmux-tui/Cargo.toml's [profile.release] as written (16
#            units by default; the heavy-package overrides remain one unit).
#   nightly  16 codegen units for the four giant crates (acpmux, cmux-tui-core, cmux-tui-lib, cmux-tui).
#            Thin LTO, the opt-levels, the features and the code stay; only how rustc splits the giants.
#
# Why (Leo, 2026-12-01: "cant we get builds faster too?", "12 min compiles"): at one codegen unit a giant crate
# builds on one thread, so cores do not help. Cold, 32 jobs on a 128-thread x86_64 Linux host, at f0fd1fc785cb:
#   cargo build --release -p acpmux --bin acpmux: 867 s. The acpmux lib's rustc is 572 s (front end 127 s,
#     then codegen of its ONE unit 445 s) and the bin's thin-LTO pass over that one module 252 s: 824 of
#     867 s on one thread. With 16 units: 288 s (front end 125 s, codegen 57 s, thin LTO 63 s).
#   the musl legs' group 1 (cmux-tui's three bins and acpmux-standalone) with 16 units: 368 s.
# Cost: stripped x86_64 acpmux 79.0 -> 99.3 MB (xz 21.2 -> 26.7 MB). acpmux's turn overhead bench
# (benches/turn_overhead.rs, 300 turns, 3 rounds): turn p50 4.32 -> 4.45 ms, inside its round-to-round
# spread (3.9-4.5). LTO off as well built no faster on that host (380 s) and cost more: 109.0 MB and
# turn p50 4.84 ms (+12%), so thin LTO stays. Every lever measured: cmuxterm-hq
# docs/handbook/release-build-is-one-thread.md.
#
# Sets (in the sourcing shell):
#   CMUX_TUI_RELEASE_PROFILE_ARGS  exported: the arguments as one shell-quoted string, for a command line that
#                                  bash evaluates (scripts/ci/cargo-groups.sh group commands); empty for release.
#   CMUX_TUI_RELEASE_PROFILE_ARGV  a bash array of the same arguments, for a direct `cargo build ... "${ARGV[@]}"`.
# Arguments, not CARGO_PROFILE_RELEASE_CODEGEN_UNITS: cargo reads no environment variable for a
# [profile.release.package.NAME] entry, so use --config to guarantee the settings for those packages.
#
# CMUX_TUI_GIANT_PACKAGES covers the largest crates, including cmux-tui-lib:
# the `cmux_tui` library (crates/cmux-tui/src/main.rs, 576k lines, nearly all of cmux-tui's code) is that
# package, not cmux-tui, so the cmux-tui entry never reached it. Under the old one-unit default it was
# 222 s of codegen on one thread at the end of the leg (565 s against 380 s with LTO off, same host); the
# release default now splits it at 16 units.
# tests/test_cmux_tui_release_profile.py checks the list against Cargo.toml.
CMUX_TUI_GIANT_PACKAGES="cmux-tui cmux-tui-lib cmux-tui-core acpmux"
CMUX_TUI_RELEASE_PROFILE_ARGV=()
case "${1:-release}" in
  release) ;;
  nightly)
    for __pkg in $CMUX_TUI_GIANT_PACKAGES; do
      CMUX_TUI_RELEASE_PROFILE_ARGV+=(--config "profile.release.package.$__pkg.codegen-units=16")
    done
    unset __pkg
    ;;
  *)
    echo "::error::cmux-tui-release-profile.sh: unknown release profile '${1:-}' (release or nightly)" >&2
    return 2 2>/dev/null || exit 2
    ;;
esac
CMUX_TUI_RELEASE_PROFILE_ARGS=""
for __arg in ${CMUX_TUI_RELEASE_PROFILE_ARGV[@]+"${CMUX_TUI_RELEASE_PROFILE_ARGV[@]}"}; do
  CMUX_TUI_RELEASE_PROFILE_ARGS+=" $(printf %q "$__arg")"
done
unset __arg
export CMUX_TUI_RELEASE_PROFILE_ARGS
echo "cmux-tui release profile: ${1:-release}${CMUX_TUI_RELEASE_PROFILE_ARGS:+ ($CMUX_TUI_RELEASE_PROFILE_ARGS )}"
