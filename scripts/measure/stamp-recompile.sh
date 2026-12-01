#!/usr/bin/env bash
# What a new commit's build stamps alone recompile in cmux-tui: the machine channel's thin leg sets
# CMUX_TUI_BUILD_COMMIT, CMUX_TUI_GHOSTTY_COMMIT and CMUX_TUI_DISTRIBUTION_VERSION per commit, and Cargo
# recompiles every crate whose option_env! reads one, even when no source changed. For each ref it checks
# cmux-tui and acpmux-standalone once with stamp aaaa (warm), then again with stamp bbbb, and prints the crates
# the second check re-checked and its wall time. Before PR 71314 cmux-tui-lib (the whole program) was among them.
#
# usage: stamp-recompile.sh [refs=REF[,REF...]] (default: the merge-base with origin/feat-cmux-next, then HEAD)
# Prints STAMP-RECOMPILE ref=SHA wall_s=N crates=a,b,... per ref.
# Run: cmux-ci run --class isolated --script scripts/measure/stamp-recompile.sh --ref SHA
set -euo pipefail
root="$(git rev-parse --show-toplevel)"; cd "$root"
refs=""
for arg in "$@"; do case "$arg" in refs=*) refs="${arg#refs=}" ;; *) echo "unknown argument: $arg" >&2; exit 2 ;; esac; done
if [ -z "$refs" ]; then
  git fetch -q origin feat-cmux-next 2>/dev/null || true
  base="$(git merge-base HEAD origin/feat-cmux-next 2>/dev/null || git rev-parse HEAD~1)"
  refs="$base,$(git rev-parse HEAD)"
fi
command -v cargo >/dev/null || ./scripts/install-rust-ci.sh
export PATH="$HOME/.cargo/bin:$PATH"
work="$(mktemp -d /tmp/stamp-recompile.XXXXXX)"
check() { # DIR STAMP
  (cd "$1/cmux-tui" && CMUX_TUI_BUILD_COMMIT="$2" CMUX_TUI_GHOSTTY_COMMIT="$2" \
    CMUX_TUI_DISTRIBUTION_VERSION="0.0.0-r2.sha-$2" CARGO_TARGET_DIR="$work/target" \
    cargo check --locked --release -p cmux-tui -p acpmux-standalone 2>&1)
}
IFS=, read -ra list <<<"$refs"
for ref in "${list[@]}"; do
  sha="$(git rev-parse "$ref^{commit}")"
  # ghostty-vt-sys builds from the ghostty-next submodule, which a fresh worktree and a fleet source upload
  # leave empty; HEAD is measured in place.
  if [ "$sha" = "$(git rev-parse HEAD)" ]; then dir="$root"; else
    dir="$work/tree-${sha:0:12}"
    git worktree add -q --detach "$dir" "$sha"
  fi
  [ -f "$dir/ghostty-next/build.zig" ] || (cd "$dir" && bash scripts/ci/init-submodule.sh ghostty-next >&2)
  if ! warm="$(check "$dir" aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa)"; then echo "$warm" | tail -n 60 >&2; exit 1; fi
  echo "$warm" | tail -n 1
  start="$(date +%s%N)"
  out="$(check "$dir" bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb || true)"
  wall_ms=$(( ($(date +%s%N) - start) / 1000000 ))
  if echo "$out" | grep -qE '^error'; then echo "$out" | tail -n 60 >&2; exit 1; fi
  crates="$(echo "$out" | sed -nE 's/^ *(Checking|Compiling) ([^ ]+) .*/\2/p' | paste -sd, -)"
  printf 'STAMP-RECOMPILE ref=%s wall_s=%d.%03d crates=%s\n' "$sha" $((wall_ms/1000)) $((wall_ms%1000)) "${crates:-none}"
  [ "$dir" = "$root" ] || git worktree remove --force "$dir"
done
