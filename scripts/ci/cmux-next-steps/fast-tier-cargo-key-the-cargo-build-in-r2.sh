#!/usr/bin/env bash
# cmux-next.yml fast-tier-cargo: "Key the cargo build in R2".
# Moved out of the workflow to keep cmux-next.yml under its size budget (tests/test_ci_workflow_file_size.py);
# the step's env: still sets every input, and the step runs it with `bash -e` as GitHub's default `bash -e {0}`
# ran the inline block.
set -euo pipefail
repo="${GITHUB_WORKSPACE:-$PWD}"
cd "$repo"

# The target entry is deliberately shared by commits. Workspace outputs are stripped before save and the
# per-commit delta is checked against blacksmith-testbox-source-mtimes.py on restore. Everything that can change
# the dependency build or the cache recipe belongs here. Keep workspace source files out of this list because their
# byte identity is the source-mtime manifest's independent binding for the delta.
key_paths=(
  'cmux-tui/Cargo.lock' 'cmux-tui/**/Cargo.lock'
  'cmux-tui/Cargo.toml' 'cmux-tui/**/Cargo.toml'
  'cmux-tui/rust-toolchain.toml' '.cargo/config.toml'
  '.github/workflows/cmux-next.yml' '.github/actions/setup-cmux-tui-rust/**' '.gitmodules'
  'scripts/cmux-next/fast-tier.py' 'scripts/cmux-next/fast-tier.json'
  'scripts/ci/fast_tier_cargo_route.py' 'scripts/ci/cargo_target_strip.py'
  'scripts/ci/cargo-target-delta.sh' 'scripts/blacksmith-testbox-source-mtimes.py'
  'scripts/ci/cmux-next-steps/fast-tier-cargo-*.sh'
)

tool_version() {
  if command -v "$1" >/dev/null 2>&1; then
    "$@" 2>&1 || true
  else
    printf '%s: missing\n' "$1"
  fi
}

# Parallelism (CARGO_BUILD_JOBS) does not affect Cargo outputs or fingerprints; keeping it out
# lets runners with different core/memory caps (GCP pool, owned elastic, Blacksmith) share one key.
env_inputs=(
  CARGO_BUILD_TARGET CARGO_INCREMENTAL CARGO_PROFILE_DEV_DEBUG CARGO_PROFILE_DEV_LTO
  CARGO_PROFILE_DEV_OPT_LEVEL CARGO_PROFILE_DEV_PANIC CARGO_PROFILE_DEV_RPATH
  CARGO_ENCODED_RUSTFLAGS RUSTFLAGS RUSTC_WRAPPER CARGO_BUILD_RUSTC_WRAPPER
  CC CXX AR CFLAGS CXXFLAGS CPPFLAGS LDFLAGS
  GHOSTTY_ZIG_SOURCE CMUX_GHOSTTY_SRC CMUX_GHOSTTY_VT_ZIG_CPU
)

inputs="$({
  printf 'key-version=3\n'
  git ls-files -z -- "${key_paths[@]}" | sort -z | xargs -0 -r sha256sum
  printf 'ghostty-next=%s\n' "$(git -C ghostty-next rev-parse HEAD 2>/dev/null || printf 'uninitialized')"
  printf 'runner-os=%s\n' "${RUNNER_OS:-}"
  printf 'runner-arch=%s\n' "${RUNNER_ARCH:-}"
  printf 'runner-image=%s-%s\n' "${ImageOS:-}" "${ImageVersion:-}"
  # Omit kernel release (-r): Cargo fingerprints do not track it, and different runner pools boot different kernels.
  uname -sm 2>/dev/null || true
  tool_version rustc -Vv
  tool_version cargo -V
  tool_version "${CMUX_ZIG:-zig}" version
  tool_version clang --version | head -1
  for name in "${env_inputs[@]}"; do
    printf '%s=%s\n' "$name" "${!name-}"
  done
} | sha256sum | cut -c1-16)"
# Both checkout path and CARGO_HOME enter Cargo's fingerprints (registry crates mark dirty: PathToSourceChanged
# if restored under a different CARGO_HOME). Keying both matches cargo-build-r2 and cmux-tui-spec.yml.
workspace="$(printf '%s\n%s' "${GITHUB_WORKSPACE:-$PWD}" "${CARGO_HOME:-$HOME/.cargo}" | sha256sum | cut -c1-8)"
prefix="cmux-next-fast-tier-cargo-v3-$workspace-"
{
  echo "target-prefix=$prefix"
  echo "target-key=$prefix$inputs"
  echo "registry-prefix=cmux-next-fast-tier-cargo-registry-v1-"
  echo "registry-key=cmux-next-fast-tier-cargo-registry-v1-$inputs"
  echo "registry=${CARGO_HOME:-$HOME/.cargo}/registry"
  # The workspace delta on top of that entry, one per feat-cmux-next commit (scripts/ci/cargo-target-delta.sh).
  echo "ws-base=cmux-next-fast-tier-cargo-ws-v1-$workspace-"
  echo "ws-prefix=cmux-next-fast-tier-cargo-ws-v1-$workspace-$inputs-"
  echo "ws-key=cmux-next-fast-tier-cargo-ws-v1-$workspace-$inputs-$GITHUB_SHA"
} >> "$GITHUB_OUTPUT"
